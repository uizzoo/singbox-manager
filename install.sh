#!/bin/sh
# shellcheck shell=bash
# Alpine 等最小化系统自举：若当前 shell 不是 bash（例如纯净 Alpine 的 ash / sh install.sh），
# 先补齐 bash/curl 等常用依赖，再在 bash 下重新执行本脚本，确保其余部分（仅 bash 兼容）正常解析运行。
# 已是 bash 时（如 ubuntu bash -c 或 bash <(curl ...)）直接跳过，避免对进程替换 fd 二次读取。
if [ -z "${SBM_INSTALL_BOOTSTRAPPED:-}" ] && [ -z "${BASH_VERSION:-}" ]; then
  SBM_INSTALL_BOOTSTRAPPED=1
  export SBM_INSTALL_BOOTSTRAPPED

  has_cmd() { command -v "$1" >/dev/null 2>&1; }

  # 用不到的依赖也一并安装（sudo/unzip/vim 非本脚本必需，但便于用户在纯净系统上运维），
  # 包名全部硬编码为 alpine 官方命名，非 Alpine 发行版只提示不自动装。
  MIN_PACKAGES="bash curl wget sudo unzip vim"

  if has_cmd apk; then
    # 先更新索引再安装：纯净 Alpine 首次 apk add --no-cache 会因索引未初始化而失败，
    # 必须 apk update 先行（busybox 上实测缺 curl 即因此）。
    echo "[sbm] 检测到 Alpine，apk update 并安装缺失依赖（${MIN_PACKAGES}）..."
    apk update >/dev/null 2>&1 || true
    # shellcheck disable=SC2086
    apk add --no-cache ${MIN_PACKAGES} >/dev/null 2>&1 || true
    # 逐项兜底：apk 一次性批量装失败时逐个重试
    if ! has_cmd bash || ! has_cmd curl || ! has_cmd wget; then
      for pkg in ${MIN_PACKAGES}; do
        apk add --no-cache "${pkg}" >/dev/null 2>&1 || true
      done
    fi
  fi

  if ! has_cmd bash; then
    echo "缺少 bash，请先安装：apk add bash（或其它发行版对应方式）" >&2
    exit 1
  fi

  if ! has_cmd curl && ! has_cmd wget; then
    echo "缺少 curl/wget，请先安装。Alpine: apk update && apk add curl" >&2
    exit 1
  fi

  exec bash "$0" "$@"
fi

set -eEuo pipefail

umask 077

REPO_OWNER="uizzoo"
REPO_NAME="singbox-manager"
PROJECT_VERSION="v1.13.12"
PACKAGE_NAME="singbox-manager-${PROJECT_VERSION}.tar.gz"
# 发布流程：scripts/build-release-bundle.sh 构建可复现 bundle，其 SHA256 与此处一致
PACKAGE_SHA256="0848f9bf1c86d8fbfe799df02ee5deda34591ffe3cc69530f653739102eb5e03"
# CF 分发回退地址（自部署 Worker 域名，不带协议）：仅作 GitHub Release 下载失败时的回退。
# 解析顺序与 lib/io.sh 的 sbm_dl_host() 一致：
# SBM_DL_HOST / SBM_DL_BASE / DL_BASE → 默认域名；经自建 Worker 分发时，Worker 会把这里的默认值
# 运行期改写成请求所在的 Host（见 src/sbm-dl-worker.js），因此换域名无需改脚本。
DL_BASE="$(printf '%s' "${SBM_DL_HOST:-${SBM_DL_BASE:-${DL_BASE:-}}}" | sed -E 's|^https?://||; s|/.*$||; s|\.$||')"
# DL 域名只接受合法主机名（可选 :端口）；含空格/@/?/#/$ 等字符时回退默认域名，
# 防环境变量注入造成 URL 混淆、参数拆分或把安装包来源指向非预期主机。
if ! [[ "${DL_BASE}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]]; then
  if [ -n "${DL_BASE}" ]; then
    echo "[sbm] DL 域名不合法，已回退默认域名。" >&2
  fi
  DL_BASE="dl.hand.cc.cd"
fi
PACKAGE_URL="https://${DL_BASE}/${PACKAGE_NAME}"
# 主源:GitHub 官方 Release;自建 CF 节点仅作回退(仍按 PACKAGE_SHA256 校验),
# 与内核下载"官方源优先 + /gh/ 兜底"的策略保持一致。
PACKAGE_URL_GITHUB="https://github.com/${REPO_OWNER}/${REPO_NAME}/releases/download/${PROJECT_VERSION}/${PACKAGE_NAME}"

INSTALL_BIN="/usr/local/bin/sbm"
MTP_BIN="/usr/local/bin/mtp"
LIB_DIR="/usr/local/lib/singbox-manager"
BASE_DIR="/usr/local/etc/singbox-manager"
WATCHDOG_PATH="${BASE_DIR}/watchdog.sh"
UPSTREAM_ENV="${LIB_DIR}/upstream.env"

if [ "${EUID:-$(id -u)}" -ne 0 ]; then
  echo "请使用 root 用户运行。" >&2
  exit 1
fi

# 三内核共用的运行时依赖：jq 读写 settings/nodes，openssl 生成证书与 Reality 密钥，
# tar/gzip 解包与解压内核。Alpine 最小镜像由文件开头的 apk 自举处理；Debian/Ubuntu/RHEL
# 等发行版在这里补齐，避免「安装完成」后 sbm/mmb 才因缺 jq 报错。
ensure_runtime_deps() {
  local missing=() still=()
  command -v jq >/dev/null 2>&1 || missing+=(jq)
  command -v openssl >/dev/null 2>&1 || missing+=(openssl)
  command -v tar >/dev/null 2>&1 || missing+=(tar)
  command -v gzip >/dev/null 2>&1 || missing+=(gzip)
  if [ "${#missing[@]}" -eq 0 ]; then
    return 0
  fi
  echo "[sbm] 安装运行时依赖：${missing[*]}"
  if command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get update -qq >/dev/null 2>&1 || true
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${missing[@]}" >/dev/null 2>&1 || true
  elif command -v dnf >/dev/null 2>&1; then
    dnf install -y -q "${missing[@]}" >/dev/null 2>&1 || true
  elif command -v yum >/dev/null 2>&1; then
    yum install -y -q "${missing[@]}" >/dev/null 2>&1 || true
  elif command -v apk >/dev/null 2>&1; then
    apk add --no-cache "${missing[@]}" >/dev/null 2>&1 || true
  fi
  command -v jq >/dev/null 2>&1 || still+=(jq)
  command -v openssl >/dev/null 2>&1 || still+=(openssl)
  if [ "${#still[@]}" -gt 0 ]; then
    echo "[sbm] 缺少运行时依赖：${still[*]}。请先安装（如 apt-get install -y jq openssl）后重跑本命令。" >&2
    return 1
  fi
  return 0
}

# 优先 IPv4：部分域名 AAAA 优先而目标机没有 IPv6 出口，curl 会直接 35/connection reset。
# -4 失败（极老 curl / busybox wget 不支持）时自动退回不带 -4 的写法。
download() {
  local url="$1"
  local out="$2"
  # 只允许 https 且重定向不得降级到 http。
  case "${url}" in
  https://*) ;;
  *)
    echo "拒绝非 https 下载地址：${url}" >&2
    exit 1
    ;;
  esac
  if command -v curl >/dev/null 2>&1; then
    curl -4 -fsSL --proto '=https' --proto-redir '=https' --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 300 "$url" -o "$out" \
      || curl -fsSL --proto '=https' --proto-redir '=https' --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 300 "$url" -o "$out"
  elif command -v wget >/dev/null 2>&1; then
    wget --https-only -4 -qO "$out" "$url" 2>/dev/null || wget --https-only -qO "$out" "$url"
  else
    echo "需要安装 curl 或 wget。" >&2
    exit 1
  fi
}

sha256_file() {
  local target="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$target" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$target" | awk '{print $1}'
  else
    openssl dgst -sha256 "$target" | awk '{print $2}'
  fi
}

verify_bundle() {
  local bundle="$1"
  local actual expected="${PACKAGE_SHA256}"
  # 固定版本摘要是信任锚：分发端动态摘要不能覆盖它并接受另一个版本。
  [[ "$expected" =~ ^[a-f0-9]{64}$ ]] || { echo "内嵌 SHA256 格式无效。" >&2; return 1; }
  actual="$(sha256_file "$bundle")"
  if [ "$actual" != "$expected" ]; then
    echo "安装包校验失败。" >&2
    echo "预期值: $expected" >&2
    echo "实际值: $actual" >&2
    return 1
  fi
}

# 安装器与两套 updater 保持相同的静态预检；不 source/执行候选包中的代码。
validate_release_tree() {
  local root="$1" tag="$2" version entry file dir manifest line module seen
  local -a module_arr=()
  [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "发布版本格式无效：$tag" >&2; return 1; }
  [ -f "$root/VERSION" ] || { echo "发布包缺少 VERSION。" >&2; return 1; }
  version="$(tr -d '\r\n' <"$root/VERSION")"
  [ "$version" = "$tag" ] || { echo "发布包 VERSION($version) 与请求版本($tag) 不一致。" >&2; return 1; }
  # 公共库安装时平铺；禁止符号链接和不同内容的同名覆盖；兼容历史同内容副本。
  [ -z "$(find "$root" -type l -print -quit)" ] || { echo "发布包不允许符号链接。" >&2; return 1; }
  for entry in sb.sh xm.sh mtp.sh mh.sh; do
    [ -f "$root/$entry" ] || { echo "发布包缺少 $entry。" >&2; return 1; }
    version="$(sed -n 's/^SCRIPT_VERSION="\([0-9][0-9.]*\)"$/\1/p' "$root/$entry")"
    [ "$version" = "${tag#v}" ] || { echo "$entry 版本($version) 与请求版本($tag) 不一致。" >&2; return 1; }
  done
  for file in metadata/upstream.env metadata/upstream-xray.env scripts/watchdog.sh scripts/watchdog-xray.sh; do
    [ -s "$root/$file" ] || { echo "发布包缺少 $file。" >&2; return 1; }
    bash -n "$root/$file" || return 1
  done
  for dir in lib lib-xray; do
    manifest=SBM_MODULES
    [ "$dir" != lib-xray ] || manifest=XM_MODULES
    [ -f "$root/$dir/env.sh" ] || { echo "发布包缺少 $dir/env.sh。" >&2; return 1; }
    line="$(sed -n "s/^$manifest=(\(.*\))$/\1/p" "$root/$dir/env.sh")"
    # 只接受一行纯模块名；不 eval 不可信清单。
    [[ "$line" =~ ^[a-zA-Z0-9_\ -]+$ ]] || { echo "$dir 模块清单无效。" >&2; return 1; }
    read -r -a module_arr <<<"$line"
    [ "${module_arr[0]:-}" = env ] || { echo "$dir 首个模块必须为 env。" >&2; return 1; }
    seen=" "
    for module in "${module_arr[@]}"; do
      [[ "$module" =~ ^[a-zA-Z0-9_-]+$ ]] || return 1
      [[ "$seen" != *" $module "* ]] || { echo "$dir 模块重复：$module" >&2; return 1; }
      seen+="$module "
      if [ -f "$root/$dir/$module.sh" ] && [ -f "$root/lib-common/$module.sh" ]; then
        cmp -s "$root/$dir/$module.sh" "$root/lib-common/$module.sh" || {
          echo "公共模块与 $dir 同名但内容不同：$module" >&2; return 1;
        }
      fi
      [ -f "$root/$dir/$module.sh" ] || [ -f "$root/lib-common/$module.sh" ] || {
        echo "发布包缺少 $dir 模块：$module" >&2; return 1;
      }
    done
    [[ "$seen" == *" sub-report "* ]] || { echo "$dir 清单缺少 sub-report。" >&2; return 1; }
    for file in "$root/$dir"/*.sh "$root/lib-common"/*.sh; do
      [ -f "$file" ] || continue
      module="${file##*/}"; module="${module%.sh}"
      [[ "$seen" == *" $module "* ]] || { echo "$file 未列入 $manifest。" >&2; return 1; }
      bash -n "$file" || return 1
    done
  done

  # mihomo 套件（mmb 并入）：模块清单 MMB_MODULES / 目录 lib-mihomo。
  # 它自带的 fmt/io/network/settings/storage/tune 与 lib-common 同名但内容不同，
  # 因此单独校验，不参与上面"同名必须同内容"的合并规则。
  [ -f "$root/lib-mihomo/env.sh" ] || { echo "发布包缺少 lib-mihomo/env.sh。" >&2; return 1; }
  line="$(sed -n "s/^MMB_MODULES=(\(.*\))$/\1/p" "$root/lib-mihomo/env.sh")"
  [[ "$line" =~ ^[a-zA-Z0-9_\ -]+$ ]] || { echo "lib-mihomo 模块清单无效。" >&2; return 1; }
  read -r -a module_arr <<<"$line"
  [ "${module_arr[0]:-}" = env ] || { echo "lib-mihomo 首个模块必须为 env。" >&2; return 1; }
  seen=" "
  for module in "${module_arr[@]}"; do
    [[ "$module" =~ ^[a-zA-Z0-9_-]+$ ]] || return 1
    [[ "$seen" != *" $module "* ]] || { echo "lib-mihomo 模块重复：$module" >&2; return 1; }
    seen+="$module "
    [ -f "$root/lib-mihomo/$module.sh" ] || { echo "发布包缺少 lib-mihomo 模块：$module" >&2; return 1; }
  done
  for file in "$root/lib-mihomo"/*.sh; do
    [ -f "$file" ] || continue
    module="${file##*/}"; module="${module%.sh}"
    [[ "$seen" == *" $module "* ]] || { echo "$file 未列入 MMB_MODULES。" >&2; return 1; }
    bash -n "$file" || return 1
  done
  for entry in sb.sh xm.sh mtp.sh mh.sh; do bash -n "$root/$entry" || return 1; done
}

install_bundle() {
  local bundle="$1"
  local tmpdir root_dir lib_file

  tmpdir="$(mktemp -d)"
  root_dir="${tmpdir}/singbox-manager-${PROJECT_VERSION}"
  if ! tar -xzf "$bundle" -C "$tmpdir" ||
    ! validate_release_tree "$root_dir" "$PROJECT_VERSION"; then
    rm -rf "$tmpdir"
    echo "发布包预检失败，已取消安装（原文件未改动）。" >&2
    return 1
  fi

  install -d -m 700 "$LIB_DIR" "$BASE_DIR"
  # 记录安装来源域名，供 sbm update 的 CF 回退使用（SBM_DL_BASE 可覆盖）
  printf '%s\n' "${DL_BASE}" > "${BASE_DIR}/dl-base"
  # 先装共享库与 watchdog，最后装入口 sbm
  for lib_file in "${root_dir}"/lib/*.sh; do
    install -m 0644 "$lib_file" "${LIB_DIR}/$(basename "$lib_file")"
  done
  install -m 0644 "${root_dir}/metadata/upstream.env" "${UPSTREAM_ENV}"
  # 共享库 lib-common：与 sbm update (lib/install.sh) 行为一致，平铺进 LIB_DIR
  if [ -d "${root_dir}/lib-common" ]; then
    for lib_file in "${root_dir}"/lib-common/*.sh; do
      install -m 0644 "$lib_file" "${LIB_DIR}/$(basename "$lib_file")"
    done
  fi
  install -m 0755 "${root_dir}/scripts/watchdog.sh" "${WATCHDOG_PATH}"
  install -m 0755 "${root_dir}/sb.sh" "${INSTALL_BIN}"
  install -m 0755 "${root_dir}/mtp.sh" "${MTP_BIN}"
  # Xray 内核套件：独立 LIB_DIR/BASE_DIR/入口，与 sing-box 套并存
  XRAY_LIB_DIR="/usr/local/lib/xray-manager"
  XRAY_BASE_DIR="/usr/local/etc/xray-manager"
  XRAY_INSTALL_BIN="/usr/local/bin/xm"
  XRAY_WATCHDOG_PATH="${XRAY_BASE_DIR}/watchdog.sh"
  XRAY_UPSTREAM_ENV="${XRAY_LIB_DIR}/upstream.env"
  install -d -m 700 "${XRAY_LIB_DIR}" "${XRAY_BASE_DIR}"
  printf '%s\n' "${DL_BASE}" > "${XRAY_BASE_DIR}/dl-base"
  for lib_file in "${root_dir}"/lib-xray/*.sh; do
    install -m 0644 "$lib_file" "${XRAY_LIB_DIR}/$(basename "$lib_file")"
  done
  install -m 0644 "${root_dir}/metadata/upstream-xray.env" "${XRAY_UPSTREAM_ENV}"
  if [ -d "${root_dir}/lib-common" ]; then
    for lib_file in "${root_dir}"/lib-common/*.sh; do
      install -m 0644 "$lib_file" "${XRAY_LIB_DIR}/$(basename "$lib_file")"
    done
  fi
  install -m 0755 "${root_dir}/scripts/watchdog-xray.sh" "${XRAY_WATCHDOG_PATH}"
  install -m 0755 "${root_dir}/xm.sh" "${XRAY_INSTALL_BIN}"
  chmod 0755 "${XRAY_INSTALL_BIN}" "${XRAY_WATCHDOG_PATH}"
  chmod 0644 "${XRAY_UPSTREAM_ENV}"
  for lib_file in "${XRAY_LIB_DIR}"/*.sh; do
    chmod 0644 "$lib_file"
  done


  # mihomo 内核套件：独立 LIB_DIR/BASE_DIR/入口 mmb，与 sing-box/xray 套并存
  MMB_LIB_DIR="/usr/local/lib/mihomo-manager"
  MMB_BASE_DIR="/usr/local/etc/mihomo-manager"
  MMB_INSTALL_BIN="/usr/local/bin/mmb"
  install -d -m 700 "${MMB_LIB_DIR}" "${MMB_BASE_DIR}"
  printf '%s\n' "${DL_BASE}" > "${MMB_BASE_DIR}/dl-base"
  for lib_file in "${root_dir}"/lib-mihomo/*.sh; do
    install -m 0644 "$lib_file" "${MMB_LIB_DIR}/$(basename "$lib_file")"
  done
  # 三内核共用 lib-common/sub-report.sh；mihomo 以平铺名 sub-report.sh 安装。
  if [ -f "${root_dir}/lib-common/sub-report.sh" ]; then
    install -m 0644 "${root_dir}/lib-common/sub-report.sh" "${MMB_LIB_DIR}/sub-report.sh"
  fi
  install -m 0755 "${root_dir}/mh.sh" "${MMB_INSTALL_BIN}"
  chmod 0755 "${MMB_INSTALL_BIN}"
  for lib_file in "${MMB_LIB_DIR}"/*.sh; do
    chmod 0644 "$lib_file"
  done
  chmod 0755 "${INSTALL_BIN}" "${WATCHDOG_PATH}" "${MTP_BIN}"
  chmod 0644 "${UPSTREAM_ENV}"
  for lib_file in "${LIB_DIR}"/*.sh; do
    chmod 0644 "$lib_file"
  done
  rm -rf "$tmpdir"
}

resolve_action() {
  # 显式传入动作（rep / ins）优先生效；未传参但检测到节点环境变量时，
  # 默认走非破坏性的 ins（追加），避免残留变量静默触发覆盖式重装
  local action="${1:-}"
  local var
  if [ -n "${action}" ]; then
    printf '%s' "${action}"
    return 0
  fi
  for var in vlrt vxpt wspt tupt anypt hypt socks5pt argo xrpt grpt xwpt gwpt; do
    if [ -n "${!var:-}" ]; then
      printf 'ins'
      return 0
    fi
  done
  printf ''
}

# 网页下发的 MMB_* 环境变量 → mmb add 参数（安装形态一键命令）。
# 只透传有值的项；参数名与 mmb 的 cli_key 一一对应，不能靠下划线自动转。
mmb_collect_args() {
  MMB_ARGS=()
  [ -n "${MMB_PROTOCOLS:-}" ] || return 0
  MMB_ARGS=(add --protocols "${MMB_PROTOCOLS}")
  local spec name value
  for spec in \
    MMB_PORTS=ports MMB_NAME=name MMB_UUID=uuid MMB_PASSWD=passwd \
    MMB_SNI=sni MMB_WS_PATH=ws-path MMB_REALITY_DEST=reality-dest \
    MMB_XHTTP_PATH=xhttp-path MMB_TRANSPORT=transport \
    MMB_CDN_HOST=cdn-host MMB_CDN_PORT=cdn-port \
    MMB_CDN_ORIGIN_HOST=cdn-origin-host MMB_CDN_ORIGIN_PORT=cdn-origin-port \
    MMB_CDN_TRANSPORT=cdn-transport MMB_CDN_CERT=cdn-cert MMB_CDN_KEY=cdn-key \
    MMB_ARGO_MODE=argo-mode MMB_ARGO_TOKEN=argo-token MMB_ARGO_DOMAIN=argo-domain \
    MMB_ARGO_CDN_HOST=argo-cdn-host MMB_ARGO_TRANSPORT=argo-transport \
    MMB_ARGO_PROTOCOL=argo-protocol \
    MMB_SNELL_PSK=snell-psk MMB_SNELL_VER=snell-ver MMB_SNELL_MODE=snell-mode \
    MMB_USERNAME=socks-user MMB_PASSWORD=socks-pass \
    MMB_LOG_LEVEL=log-level MMB_CLASH_API_PORT=clash-port \
    MMB_NET_TUNE=net-tune MMB_DNS_SERVERS=dns-servers MMB_DIRECT_HOST=direct-host \
    MMB_SERVER_IP=server-ip MMB_UP_MBPS=up-mbps MMB_DOWN_MBPS=down-mbps \
    MMB_SUB_BACKEND=sub-backend MMB_SUB_TOKEN=sub-token MMB_SUB_NAME=sub-name \
    MMB_SUB_COLLECTION=sub-collection MMB_SUB_TARGET=sub-target \
    MMB_DEBUG_FLAG=debug; do
    name="${spec%=*}"
    eval "value=\${${name}:-}"
    [ -n "${value}" ] || continue
    MMB_ARGS+=("--${spec#*=}" "${value}")
  done
  if [ "${MMB_CLASH_API:-1}" = "0" ]; then
    MMB_ARGS+=(--no-clash)
  fi
  return 0
}

main() {
  local bundle action mtp_install_done
  ensure_runtime_deps || exit 1
  bundle="$(mktemp)"
  # 逐源下载并逐个校验：下载成功但哈希不符也要换下一个源，不能直接退出。
  local fetched=0 src
  for src in "${PACKAGE_URL_GITHUB}" "${PACKAGE_URL}" "https://${DL_BASE}/gh/${PACKAGE_URL_GITHUB#https://github.com/}"; do
    if download "${src}" "${bundle}" && verify_bundle "${bundle}"; then
      fetched=1; break
    fi
    echo "来源不可用或校验失败，尝试下一个源：${src}" >&2
  done
  if [ "${fetched}" != 1 ]; then
    rm -f "${bundle}"
    echo "下载发布包失败(已尝试 GitHub 与自建节点):${PACKAGE_URL_GITHUB}" >&2
    exit 1
  fi
  install_bundle "${bundle}"
  rm -f "${bundle}"
  echo "Singbox Manager ${PROJECT_VERSION} 安装完成：${INSTALL_BIN} / ${MTP_BIN} / xm（Xray 内核）/ mmb（mihomo 内核）"

  # MTProxy 独立脚本：设了 mtpt 即调用 mtp 完成安装（与 sbm 动作完全独立）
  mtp_install_done=0
  if [ -n "${mtpt:-}" ]; then
    bash "${MTP_BIN}" || {
      echo "MTProxy 安装失败。" >&2
      exit 1
    }
    mtp_install_done=1
  fi

  # KERNEL=mihomo 时：节点交给 mihomo 内核（mmb），sing-box/xray 套仅安装不执行动作
  if [ "${KERNEL:-singbox}" = "mihomo" ]; then
    MMB_INSTALL_BIN="/usr/local/bin/mmb"
    mmb_collect_args
    if [ "${#MMB_ARGS[@]}" -eq 0 ]; then
      echo "[注意] 没有选择任何协议，节点创建已跳过。装好后可运行 mmb add --protocols all 补建。" >&2
      exit 0
    fi
    exec "${MMB_INSTALL_BIN}" "${MMB_ARGS[@]}"
  fi
  # KERNEL=xray 时：代理节点配置交给 Xray 内核（xm），sing-box 套仅安装不执行动作
  if [ "${KERNEL:-singbox}" = "xray" ]; then
    XRAY_INSTALL_BIN="/usr/local/bin/xm"
    action="$(resolve_action "$@")"
    if [ -n "${action}" ]; then
      exec "${XRAY_INSTALL_BIN}" "${action}"
    fi
    if [ "${mtp_install_done}" = "1" ]; then
      exit 0
    fi
    exec "${XRAY_INSTALL_BIN}"
  fi
  action="$(resolve_action "$@")"
  if [ -n "${action}" ]; then
    exec "${INSTALL_BIN}" "${action}"
  fi
  # 既无可解析的 sbm 动作又已单独安装 mtp：直接进入 mtp 的命令入口返回（匹配页面只填 mtpt 的场景）
  if [ "${mtp_install_done}" = "1" ]; then
    exit 0
  fi
  exec "${INSTALL_BIN}"
}

main "$@"
