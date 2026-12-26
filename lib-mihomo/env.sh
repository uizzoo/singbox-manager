#!/usr/bin/env bash
# 运行期共享全局（路径/模块加载/颜色/锁）由 lib/*.sh 各模块消费，
# 跨文件引用 shellcheck 不可见，文件级豁免 SC2034。
# shellcheck disable=SC2034
set -Eeuo pipefail

umask 077

# 内核身份显式声明：不要读取其它管理器的环境命名空间。
MANAGER_ENV_PREFIX="MMB"
MANAGER_SLUG="mihomo-manager"
PROJECT_NAME="${PROJECT_NAME:-Mihomo Manager}"

BASE_DIR="${BASE_DIR:-/usr/local/etc/mihomo-manager}"
LIB_DIR="${LIB_DIR:-/usr/local/lib/mihomo-manager}"
CONFIG_FILE="${CONFIG_FILE:-${BASE_DIR}/config.yaml}"
NODES_FILE="${NODES_FILE:-${BASE_DIR}/nodes.json}"
SECRETS_FILE="${SECRETS_FILE:-${BASE_DIR}/secrets.json}"
SETTING_FILE="${SETTING_FILE:-${BASE_DIR}/settings.json}"
CERT_DIR="${CERT_DIR:-${BASE_DIR}/certs}"
LOG_DIR="${LOG_DIR:-${BASE_DIR}/logs}"
RUNTIME_DIR="${RUNTIME_DIR:-${BASE_DIR}/runtime}"
SUB_DIR="${SUB_DIR:-${BASE_DIR}/sub}"
LOCK_FILE="${LOCK_FILE:-${BASE_DIR}/.lock}"
LOCK_TIMEOUT="${LOCK_TIMEOUT:-30}"
LOG_ROTATE_SIZE_MB="${LOG_ROTATE_SIZE_MB:-50}"

MIHOMO_BIN="${MIHOMO_BIN:-/usr/local/bin/mihomo}"
CLOUDFLARED_BIN="${CLOUDFLARED_BIN:-/usr/local/bin/cloudflared}"
SERVICE_NAME="${SERVICE_NAME:-mihomo-manager}"
ARGO_SERVICE_NAME="${ARGO_SERVICE_NAME:-mihomo-manager-argo}"
SYSTEMD_SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
SYSTEMD_ARGO_SERVICE_FILE="${SYSTEMD_ARGO_SERVICE_FILE:-/etc/systemd/system/${ARGO_SERVICE_NAME}.service}"
OPENRC_SERVICE_FILE="/etc/init.d/${SERVICE_NAME}"
PID_FILE="${RUNTIME_DIR}/mihomo.pid"
LOG_FILE="${LOG_DIR}/mihomo.log"

DEFAULT_REALITY_SERVER="www.apple.com"
DEFAULT_TLS_SERVER="www.apple.com"
DEFAULT_DOWN_MBPS="200"

COLOR_GREEN="\033[1;32m"
COLOR_YELLOW="\033[1;33m"
COLOR_RED="\033[1;31m"
COLOR_BLUE="\033[1;34m"
COLOR_DIM="\033[2m"
COLOR_RESET="\033[0m"

LOCK_HELD=false
LOCK_FD=""
LOCK_DIR_FALLBACK="${LOCK_FILE}.d"
PUBLIC_IP_CACHE=""
HAS_PUBLIC_IPV4=""

# 多协议：顺序即菜单与网页下拉的展示顺序。
# 可选协议（网页 ① 协议与端口 / 菜单里可直接选）。CDN 回源与 Argo 隧道不在此列：
# 它们由 ⑤ 回源 CDN / ④ Argo 配置段自动生成，避免与 ① 的端口设置重复。
PROTOCOL_ORDER=(vless-reality vless-xhttp-reality anytls tuic hy2 socks5 snell)
CDN_PROTOCOL="vless-ws-tls"
ARGO_PROTOCOL="vless-argo"
# 渲染 / 分享链接 / 状态遍历顺序（含自动生成的 CDN、Argo 节点）。
NODE_ORDER=(vless-reality vless-xhttp-reality vless-ws-tls vless-argo anytls tuic hy2 socks5 snell)

DEFAULT_XHTTP_PATH="/xhttp"
DEFAULT_CDN_ORIGIN_PORT="24444"

# 模块统一加载：source 顺序即依赖顺序，mm.sh / install.sh / tests 共用。
MMB_MODULES=(env io fmt storage settings network cert tune node-spec render links sub node-add node-cmd argo service install menu cli-add cli)
# 安装器用：lib-mihomo/ 下随包安装的全部模块文件（含 env，安装后即 LIB_DIR/env.sh）。
# 顺序与 MMB_MODULES 一致；MMB_MODULES 是加载顺序（跳过 env），本表是文件清单。
MH_MODULES=(env io fmt storage settings network cert tune node-spec render links sub node-add node-cmd argo service install menu cli-add cli)

# env.sh 自身也可能被单独 source，fatal 需要先有兜底定义。
if ! declare -F fatal >/dev/null 2>&1; then
  fatal() {
    printf '[错误] %s\n' "$*" >&2
    exit 1
  }
fi

mmb_module_path() {
  local m="$1"
  # 并入 sbm 后模块平铺在 lib-mihomo/（原 lib/ + lib-common/ 的 20 个文件合并到一层）。
  if [ -n "${SOURCE_ROOT:-}" ] && [ -f "${SOURCE_ROOT}/lib-mihomo/${m}.sh" ]; then
    printf '%s' "${SOURCE_ROOT}/lib-mihomo/${m}.sh"
  elif [ -f "${LIB_DIR}/${m}.sh" ]; then
    printf '%s' "${LIB_DIR}/${m}.sh"
  else
    return 1
  fi
}

mmb_load_all() {
  local m path
  SOURCE_ROOT="${SOURCE_ROOT:-}"
  for m in "${MMB_MODULES[@]}"; do
    [ "${m}" = "env" ] && continue
    if ! path="$(mmb_module_path "${m}")"; then
      printf '[错误] 缺少模块 %s.sh（LIB_DIR=%s）。\n' "${m}" "${LIB_DIR}" >&2
      return 1
    fi
    # shellcheck disable=SC1090
    . "${path}"
  done
}

require_bash4() {
  if [ -z "${BASH_VERSINFO[0]:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
    fatal "需要 bash 4.0 及以上版本。"
  fi
}

# ---------- 运行期依赖 ----------
# settings.json / nodes.json / secrets.json 全部用 jq 读写，reality 密钥与自签证书用
# openssl，解内核用 gzip，下载内核用 curl 或 wget。Alpine、以及 Debian/Ubuntu 的最小
# 镜像默认都没有 jq 和 openssl，缺了会表现为「写入 settings.json 失败（jq 过滤器或
# 参数有误）」这类看不出根因的报错，所以统一在入口处前置检查。
DEPS_PKGS=(jq openssl)

deps_install_hint() {
  local pkgs="$*"
  if command -v apk >/dev/null 2>&1; then
    printf 'apk add --no-cache %s\n' "${pkgs}"
  elif command -v apt-get >/dev/null 2>&1; then
    printf 'apt-get update && apt-get install -y %s\n' "${pkgs}"
  elif command -v dnf >/dev/null 2>&1; then
    printf 'dnf install -y %s\n' "${pkgs}"
  elif command -v yum >/dev/null 2>&1; then
    printf 'yum install -y %s\n' "${pkgs}"
  elif command -v pacman >/dev/null 2>&1; then
    printf 'pacman -Sy --noconfirm %s\n' "${pkgs}"
  else
    printf '用系统包管理器安装：%s\n' "${pkgs}"
  fi
}

# 输出缺失的依赖，一行一个；全部齐了则无输出。
missing_deps() {
  local c
  local -a miss=()
  for c in "${DEPS_PKGS[@]}" gzip; do
    command -v "${c}" >/dev/null 2>&1 || miss+=("${c}")
  done
  command -v curl >/dev/null 2>&1 || command -v wget >/dev/null 2>&1 || miss+=(curl)
  [ "${#miss[@]}" -gt 0 ] || return 0
  printf '%s\n' "${miss[@]}"
}

require_runtime_deps() {
  local line
  local -a miss=()
  while IFS= read -r line; do
    [ -n "${line}" ] || continue
    miss+=("${line}")
  done < <(missing_deps)
  [ "${#miss[@]}" -eq 0 ] && return 0
  {
    printf '%s[错误]%s 缺少依赖：%s\n' "${COLOR_RED}" "${COLOR_RESET}" "${miss[*]}"
    printf '       安装命令：%s\n' "$(deps_install_hint "${miss[@]}")"
    printf '       装完直接重跑本条 mmb 命令即可，已生成的配置不受影响。\n'
  } >&2
  return 1
}

setup_common_traps() {
  trap 'mmb_on_error $?' ERR
  trap 'mmb_cleanup' EXIT
  trap 'printf "\n"; exit 130' INT TERM
}

mmb_on_error() {
  local rc="${1:-1}"
  # 只在交互菜单下提示，脚本化调用交给调用方处理。
  if [ "${MMB_IN_MENU:-0}" = "1" ]; then
    printf '%s[错误]%s 上一条命令失败（rc=%s），已回到菜单。\n' "${COLOR_RED}" "${COLOR_RESET}" "${rc}" >&2
    MMB_IN_MENU=0
    return 0
  fi
  return 0
}

mmb_cleanup() {
  lock_release 2>/dev/null || true
}
