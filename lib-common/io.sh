#!/usr/bin/env bash
set -eEuo pipefail

umask 077

# Namespaced runtime switches retain their historical SBM_* / XM_* names.
# Download switches below intentionally remain SBM_* for both managers.
manager_env_value() {
  local key="${MANAGER_ENV_PREFIX}_${1}"
  printf '%s' "${!key:-${2:-}}"
}

# A function call with one scoped, exported override; no eval or cross-namespace writes.
manager_with_env() {
  local key="${MANAGER_ENV_PREFIX}_${1}"
  local -x "${key}=${2}"
  shift 2
  "$@"
}

download_file() {
  local url="$1"
  local out="$2"
  local retries="${3:-3}"
  local max_time="${4:-${SBM_DL_MAX_TIME:-300}}"
  # curl 失败自动换 wget 再试：弱网/单工具缺失时仍可交付。
  # --max-time 防止半开连接把安装/更新永久挂住（弱网下比无限等待更重要）。
  # 大文件（内核包，10-20MB）在慢出口下需要更长时间：调用方用 SBM_DL_MAX_TIME 覆盖默认 300。
  # 只允许 https 且重定向不得降级到 http（防中间人把下载劫持到明文源）。
  case "${url}" in
  https://*) ;;
  *) return 1 ;;
  esac
  if command_exists curl; then
    curl -fsSL --proto '=https' --proto-redir '=https' --retry "${retries}" --retry-delay 2 --connect-timeout 10 --max-time "${max_time}" "$url" -o "$out" && return 0
  fi
  if command_exists wget; then
    wget --https-only -qO "$out" --tries="$((retries + 1))" --timeout=60 "$url" && return 0
  fi
  if command_exists curl || command_exists wget; then
    return 1
  fi
  fatal "需要安装 curl 或 wget。"
}

# 原子替换文件：先写到目标目录内的临时文件，再 rename。
# 对正在运行的 管理器入口（sbm / xm）尤其重要——install 直接截断目标文件会让
# 当前 bash 进程后续读取到半截脚本（菜单/更新流程突然消失的典型根因）。
install_atomic() {
  local src="$1"
  local dst="$2"
  local mode="${3:-0755}"
  local tmp
  tmp="${dst}.tmp.$$"
  rm -f "${tmp}"
  if ! install -m "${mode}" "${src}" "${tmp}" 2>/dev/null; then
    rm -f "${tmp}"
    return 1
  fi
  if ! mv -f "${tmp}" "${dst}"; then
    rm -f "${tmp}"
    return 1
  fi
  return 0
}

# 自建下载节点域名:直连 github.com 受限(区域异常/被拦/资产不可达)时,
# 官方 Release 资产改由该节点 /gh/ 路由转发;调用方仍按锁定 SHA256 校验,
# 换源不放松完整性保证。解析顺序:环境变量 → 安装期落盘 dl-base → 默认域名。
sbm_dl_host() {
  local host="${SBM_DL_HOST:-${SBM_DL_BASE:-${DL_BASE:-}}}"
  local file
  if [ -z "${host}" ]; then
    for file in "${BASE_DIR:-}/dl-base" "${XRAY_BASE_DIR:-}/dl-base" \
      /usr/local/etc/singbox-manager/dl-base /usr/local/etc/xray-manager/dl-base; do
      [ -f "${file}" ] || continue
      host="$(head -n1 "${file}" 2>/dev/null | tr -d '[:space:]' || true)"
      if [ -n "${host}" ]; then
        break
      fi
    done
  fi
  host="${host#http://}"
  host="${host#https://}"
  host="${host%%/*}"
  host="${host%.}"
  # DL 域名来自环境变量/dl-base 文件：只接受合法主机名（可选 :端口），
  # 含空格/@/?/#/$ 等字符的一律回退默认域名，防 URL 混淆与参数注入。
  if ! [[ "${host}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]]; then
    host="dl.hand.cc.cd"
  fi
  printf '%s' "${host}"
}

# 单源下载 + 可选完整性校验，供 download_file_multi 使用。
# 「HTTP 200 但内容是拦截页/半截文件」并不罕见（运营商中间盒、上游截断）：
# 只看 curl 退出码会把它当成功，直到最后的 verify_sha256 才 fatal，用户必须手动重跑。
# 这里在换源前就按预期 SHA256 判定，坏内容直接判失败并自动落到下一个源。
# 预期值经 SBM_DL_EXPECT_SHA256 传入（不传则只做非空检查，与旧行为兼容）。
download_verify_source() {
  local out="$1"
  local url="$2"
  local retries="$3"
  local expected="$4"
  if ! download_file "${url}" "${out}" "${retries}"; then
    return 1
  fi
  if [ ! -s "${out}" ]; then
    return 1
  fi
  if [ -n "${expected}" ] && ! sha256_matches "${out}" "${expected}"; then
    if command_exists print_warn; then
      print_warn "下载内容与预期哈希不符(可能被中间盒改写或传输截断),改试其他来源。"
    fi
    return 1
  fi
  return 0
}

download_file_multi() {
  local out="$1"
  shift
  local url host proxied expected retries total i=0
  expected="${SBM_DL_EXPECT_SHA256:-}"
  total=$#
  for url in "$@"; do
    [ -n "${url}" ] || continue
    i=$((i + 1))
    # 只有末位源做多重试：前面的源一失败就快速换下一个，
    # 避免「每个源 retry 3 次 + curl 再换 wget 3 次」被放大成十几次请求（用户侧看到的一串 504）。
    retries=1
    if [ "${i}" -ge "${total}" ]; then
      retries=3
    fi
    if download_verify_source "${out}" "${url}" "${retries}" "${expected}"; then
      return 0
    fi
    # GitHub 直连失败 → 经自建下载节点代理重试(仅 github.com 资产)。
    case "${url}" in
    https://github.com/*)
      host="$(sbm_dl_host)"
      proxied="https://${host}/gh/${url#https://github.com/}"
      if download_verify_source "${out}" "${proxied}" 3 "${expected}"; then
        if command_exists print_info; then
          print_info "直连 GitHub 失败,已改经下载节点 ${host} 获取。"
        fi
        return 0
      fi
      ;;
    esac
  done
  return 1
}

sha256_file() {
  local target="$1"
  if command_exists sha256sum; then
    sha256sum "$target" | awk '{print $1}'
  elif command_exists shasum; then
    shasum -a 256 "$target" | awk '{print $1}'
  else
    openssl dgst -sha256 "$target" | awk '{print $2}'
  fi
}

sha256_matches() {
  local target="$1"
  local expected="$2"
  local actual
  [ -n "${expected}" ] || return 1
  actual="$(sha256_file "$target")"
  [ "${actual}" = "${expected}" ]
}

verify_sha256() {
  local target="$1"
  local expected="$2"
  local actual
  actual="$(sha256_file "$target")"
  if [ "$actual" != "$expected" ]; then
    fatal "SHA256 校验失败：${target}，预期 ${expected}，实际 ${actual}"
  fi
}

url_encode() {
  jq -nr --arg s "$1" '$s|@uri'
}

url_encode_many() {
  # jq 1.6 rejects `--` before the filter; put it after the filter so the
  # positional values are still treated as data, not options.
  jq -nr --args '$ARGS.positional[] | @uri' -- "$@"
}

# 节点名（fragment）专用：保留中文等非 ASCII 原样（客户端不解码 fragment 的 %XX，全量编码会把中文显示成 %E9%BE%9F...），仅编码 URL 不安全的 ASCII 字符。
url_encode_name() {
  jq -nr --arg s "$1" '
    def safe: test("^[A-Za-z0-9._~-]$");
    def nonascii: (explode[0] > 127);
    reduce ($s | explode | map([.] | implode)[]) as $c ("";
      . + ($c | if safe or nonascii then . else @uri end))
  '
}

generate_uuid() {
  if [ -r /proc/sys/kernel/random/uuid ]; then
    cat /proc/sys/kernel/random/uuid
  elif command_exists uuidgen; then
    uuidgen | tr '[:upper:]' '[:lower:]'
  else
    local hex variant
    hex="$(openssl rand -hex 16)"
    variant="$(printf '%x' "$(((0x${hex:16:1} & 0x3) | 0x8))")"
    printf '%s-%s-%s-%s-%s\n' \
      "${hex:0:8}" \
      "${hex:8:4}" \
      "4${hex:13:3}" \
      "${variant}${hex:17:3}" \
      "${hex:20:12}"
  fi
}

generate_hex() {
  local bytes="${1:-8}"
  openssl rand -hex "$bytes"
}

random_ws_path() {
  printf '/%s' "$(generate_hex 4)"
}

generate_tag() {
  local prefix="$1"
  printf '%s-%s-%s' "$prefix" "$(date +%s)" "$(generate_hex 4)"
}
