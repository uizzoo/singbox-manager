#!/usr/bin/env bash
set -eEuo pipefail

umask 077
# CF 分发回退地址（自部署 Worker 域名，不带协议）。解析顺序与 lib/io.sh 的 sbm_dl_host() 一致：
#   SBM_DL_HOST / SBM_DL_BASE / DL_BASE → 安装期落盘的 dl-base → 默认域名。
# 两处默认值必须相同：lip/io.sh 用 dl.hand.cc.cd，这里若仍指向旧节点，
# 老机器（没有 dl-base 文件）update 会从旧节点拿到与预期哈希不符的发布包。
DL_HOST="$(printf '%s' "${SBM_DL_HOST:-${SBM_DL_BASE:-${DL_BASE:-}}}" | sed -E 's|^https?://||; s|/.*$||')"
if [ -z "${DL_HOST}" ]; then
  for _dl_file in "${BASE_DIR:-}/dl-base" "${XRAY_BASE_DIR:-}/dl-base" \
    /usr/local/etc/singbox-manager/dl-base /usr/local/etc/xray-manager/dl-base; do
    [ -r "${_dl_file}" ] || continue
    DL_HOST="$(head -n1 "${_dl_file}" 2>/dev/null | tr -d '[:space:]')"
    if [ -n "${DL_HOST}" ]; then
      break
    fi
  done
  unset _dl_file
fi
DL_HOST="${DL_HOST#http://}"
DL_HOST="${DL_HOST#https://}"
DL_HOST="${DL_HOST%%/*}"
DL_HOST="${DL_HOST%.}"
# DL 域名只接受合法主机名（可选 :端口）；含空格/@/?/#/$ 等字符时回退默认域名，
# 防环境变量/dl-base 注入造成 URL 混淆或 curl 参数拆分。
if ! [[ "${DL_HOST}" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*(:[0-9]{1,5})?$ ]]; then
  DL_HOST="dl.hand.cc.cd"
fi
DL_BASE_URL="https://${DL_HOST}"

detect_arch() {
  case "$(uname -m)" in
  x86_64 | amd64) printf 'amd64' ;;
  aarch64 | arm64) printf 'arm64' ;;
  armv7l | armv7) printf 'armv7' ;;
  armv6l | armv6) printf 'armv6' ;;
  *) return 1 ;;
  esac
}

pkg_install() {
  if [ "$#" -eq 0 ]; then
    fatal "未解析出需要安装的依赖包。"
  fi
  if command_exists apt-get; then
    export DEBIAN_FRONTEND=noninteractive
    # 单个第三方源损坏不应阻断整个安装：update 失败仅告警，最终由
    # verify_runtime_prereqs 校验真正缺失的命令。
    apt-get update -y >/dev/null 2>&1 || print_warn "apt-get update 失败，继续尝试安装依赖。"
    apt-get install -y "$@" || {
      apt-get update -y >/dev/null 2>&1 || true
      apt-get install -y "$@"
    }
  elif command_exists dnf; then
    dnf install -y "$@"
  elif command_exists yum; then
    yum install -y "$@"
  elif command_exists apk; then
    apk update >/dev/null 2>&1 || true
    apk add --no-cache "$@"
  elif command_exists pacman; then
    pacman -Sy --noconfirm "$@"
  elif command_exists zypper; then
    zypper --non-interactive install "$@"
  else
    fatal "暂不支持当前包管理器，请手动安装以下依赖：$*"
  fi
}

required_commands() {
  printf '%s\n' curl tar unzip jq openssl awk sed grep find head mktemp install nohup tr hostname kill rm mv chmod cat cp
  if systemd_available; then
    printf '%s\n' systemctl
  elif openrc_available; then
    printf '%s\n' rc-service rc-update
  fi
}

deps_present() {
  local cmd
  while IFS= read -r cmd; do
    command_exists "${cmd}" || return 1
  done < <(required_commands)
  command_exists ss || command_exists netstat || return 1
  return 0
}

ensure_dependencies() {
  # 依赖齐全时跳过包管理器（避免每次菜单操作都全量刷新软件源索引）
  if ! deps_present; then
    local packages=()
    if command_exists apt-get; then
      packages=(ca-certificates curl tar unzip jq openssl procps iproute2 util-linux findutils grep sed gawk coreutils)
    elif command_exists dnf || command_exists yum; then
      packages=(ca-certificates curl tar unzip jq openssl procps-ng iproute util-linux findutils grep sed gawk coreutils)
    elif command_exists apk; then
      packages=(ca-certificates curl tar unzip jq openssl procps iproute2 util-linux findutils grep sed gawk coreutils gcompat)
    elif command_exists pacman; then
      packages=(ca-certificates curl tar unzip jq openssl procps-ng iproute2 util-linux findutils grep sed gawk coreutils)
    elif command_exists zypper; then
      packages=(ca-certificates curl tar unzip jq openssl procps iproute2 util-linux findutils grep sed gawk coreutils)
    fi

    pkg_install "${packages[@]}"
  fi
  verify_runtime_prereqs
}

verify_runtime_prereqs() {
  local missing=() cmd
  while IFS= read -r cmd; do
    command_exists "${cmd}" || missing+=("${cmd}")
  done < <(required_commands)

  if ! command_exists ss && ! command_exists netstat; then
    missing+=("ss/netstat")
  fi

  if [ "${#missing[@]}" -gt 0 ]; then
    fatal "缺少必要命令：${missing[*]}"
  fi
}

ensure_binary_runs() {
  local binary="$1"
  local label="$2"
  shift 2

  if "$binary" "$@" >/dev/null 2>&1; then
    return 0
  fi

  if command_exists apk; then
    print_info "检测到 Alpine，正在安装 gcompat 兼容层"
    apk update >/dev/null 2>&1 || true
    apk add --no-cache gcompat >/dev/null 2>&1
  fi

  "$binary" "$@" >/dev/null 2>&1 || fatal "${label} 已安装，但当前系统无法运行。"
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

sync_project_assets_from_source() {
  if [ -z "${SOURCE_ROOT}" ]; then
    return 0
  fi

  validate_release_tree "${SOURCE_ROOT}" "v${SCRIPT_VERSION}" || return 1
  init_storage
  install -d -m 700 "${LIB_DIR}" "${BASE_DIR}"
  # 原子替换入口：源码目录直接执行时，sync 会覆盖正在运行的 xm 自身
  install_atomic "${SOURCE_ROOT}/xm.sh" "${INSTALL_BIN}" 0755
  for lib_file in "${SOURCE_ROOT}"/lib-xray/*.sh; do
    install_atomic "$lib_file" "${LIB_DIR}/$(basename "$lib_file")" 0644
  done
  if [ -d "${SOURCE_ROOT}/lib-common" ]; then
    for lib_file in "${SOURCE_ROOT}"/lib-common/*.sh; do
      install_atomic "$lib_file" "${LIB_DIR}/$(basename "$lib_file")" 0644
    done
  fi
  install_atomic "${SOURCE_ROOT}/metadata/upstream-xray.env" "${UPSTREAM_ENV}" 0644
  install_atomic "${SOURCE_ROOT}/scripts/watchdog.sh" "${WATCHDOG_TARGET}" 0755
  sanitize_permissions
}

install_release_bundle() {
  local tag="$1"
  local bundle_url checksums_url install_url bundle_name tmpdir bundle_file checksums_file installer_file expected root_dir installer_tag lib_file
  [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { print_err "发布版本格式无效：$tag"; return 1; }

  tmpdir="$(mktemp -d)"
  bundle_name="singbox-manager-${tag}.tar.gz"
  bundle_url="https://github.com/${REPO_OWNER}/${REPO_NAME}/releases/download/${tag}/${bundle_name}"
  checksums_url="https://github.com/${REPO_OWNER}/${REPO_NAME}/releases/download/${tag}/checksums.txt"
  install_url="https://github.com/${REPO_OWNER}/${REPO_NAME}/releases/download/${tag}/install.sh"
  bundle_file="${tmpdir}/${bundle_name}"
  checksums_file="${tmpdir}/checksums.txt"
  installer_file="${tmpdir}/install.sh"

  # 单次尝试：失败即走下面的 install.sh 回退，不做 retry/wget 放大。
  if ! download_file "${checksums_url}" "${checksums_file}" 1; then
    # 兼容历史 Release 未上传 checksums.txt 的情况：回退从同 tag 的 install.sh
    # 读取 PACKAGE_SHA256（发布包摘要始终内嵌在安装器里），避免 xm update 永久 404。
    print_warn "checksums.txt 不可用，尝试从 install.sh 读取发布包校验值。"
    if ! download_file_multi "${installer_file}" "${install_url}" "${DL_BASE_URL}/install.sh"; then
      rm -rf "${tmpdir}"
      print_err "下载 checksums.txt / install.sh 均失败，无法更新。"
      return 1
    fi
    installer_tag="$(sed -n 's/^PROJECT_VERSION="\(v[0-9.]*\)"$/\1/p' "${installer_file}")"
    if [ "${installer_tag}" != "${tag}" ]; then
      rm -rf "${tmpdir}"
      print_err "回退安装器版本(${installer_tag}) 与请求版本(${tag}) 不一致。"
      return 1
    fi
    expected="$(grep -m1 '^PACKAGE_SHA256=' "${installer_file}" 2>/dev/null | grep -o '[a-f0-9]\{64\}' || true)"
  else
    # 兼容 GNU sha256sum 二进制模式输出（文件名带 * 前缀）与 CRLF
    expected="$(awk -v file="${bundle_name}" '{ sub(/\r$/, "", $2); sub(/^\*/, "", $2); if ($2 == file) print $1 }' "${checksums_file}")"
  fi
  if ! [[ "${expected}" =~ ^[a-f0-9]{64}$ ]]; then
    rm -rf "${tmpdir}"
    print_err "未找到 ${bundle_name} 的唯一有效 SHA256，已取消更新。"
    return 1
  fi
  # SBM_DL_EXPECT_SHA256：某个源拿到坏包/旧包时自动换下一个源，而不是直接判定更新失败。
  if ! SBM_DL_EXPECT_SHA256="${expected}" download_file_multi "${bundle_file}" "${bundle_url}" "${DL_BASE_URL}/${bundle_name}"; then
    rm -rf "${tmpdir}"
    print_err "下载 ${bundle_name} 失败。"
    return 1
  fi
  if ! sha256_matches "${bundle_file}" "${expected}"; then
    rm -rf "${tmpdir}"
    print_err "发布包 SHA256 校验失败，已取消更新。"
    return 1
  fi

  root_dir="${tmpdir}/singbox-manager-${tag}"
  if ! tar -xzf "${bundle_file}" -C "${tmpdir}" ||
    ! validate_release_tree "${root_dir}" "${tag}"; then
    rm -rf "${tmpdir}"
    print_err "发布包预检失败，已取消更新（原文件未改动）。"
    return 1
  fi

  install -d -m 700 "${LIB_DIR}" "${BASE_DIR}"
  # 先装共享库与 watchdog，最后原子替换入口 xm，保证入口加载到配套实现，
  # 且更新期间正在运行的菜单不会读到被截断的脚本。
  for lib_file in "${root_dir}"/lib-xray/*.sh; do
    install_atomic "$lib_file" "${LIB_DIR}/$(basename "$lib_file")" 0644 || {
      print_err "写入 $(basename "$lib_file") 失败。"
      return 1
    }
  done
  if [ -d "${root_dir}/lib-common" ]; then
    for lib_file in "${root_dir}"/lib-common/*.sh; do
      install_atomic "$lib_file" "${LIB_DIR}/$(basename "$lib_file")" 0644 || {
        print_err "写入 $(basename "$lib_file") 失败。"
        return 1
      }
    done
  fi
  install_atomic "${root_dir}/metadata/upstream-xray.env" "${UPSTREAM_ENV}" 0644 || return 1
  install_atomic "${root_dir}/scripts/watchdog-xray.sh" "${WATCHDOG_TARGET}" 0755 || return 1
  install_atomic "${root_dir}/xm.sh" "${INSTALL_BIN}" 0755 || return 1
  sanitize_permissions
  rm -rf "${tmpdir}"
}

install_xray_core() {
  local arch asset tmpdir archive binary expected
  local -a urls
  arch="$(detect_arch)" || fatal "暂不支持当前 CPU 架构：$(uname -m)"
  asset="${XRAY_ASSET[$arch]:-}"
  expected="${XRAY_SHA256[$arch]:-}"
  [ -n "${asset}" ] || fatal "未配置 ${arch} 对应的 xray 安装包。"
  [ -n "${expected}" ] || fatal "未配置 ${arch} 对应的 xray 校验值。"

  # 官方源优先，官方源不可达时回退本仓库镜像（SHA256 校验不因换源放松）
  local -a urls=()
  urls+=("https://github.com/XTLS/Xray-core/releases/download/${XRAY_VERSION}/${asset}")
  [ -n "${XRAY_MIRROR_BASE:-}" ] && urls+=("${XRAY_MIRROR_BASE}/${asset}")

  tmpdir="$(mktemp -d)"
  archive="${tmpdir}/${asset}"
  print_info "正在安装 xray ${XRAY_VERSION} (${arch})"
  # SBM_DL_EXPECT_SHA256：每个源下载后立即按预期哈希判定，拦截页/半截文件直接换源，
  # 不再走到最后的 verify_sha256 才 fatal（用户无需手动重跑）。
  # SBM_DL_MAX_TIME=900：内核包 10-20MB，慢出口（<50KB/s）下默认 300 秒会超时失败。
  if ! SBM_DL_EXPECT_SHA256="${expected}" SBM_DL_MAX_TIME="${SBM_DL_MAX_TIME:-900}" \
    download_file_multi "${archive}" "${urls[@]}"; then
    rm -rf "${tmpdir}"
    fatal "下载 xray 失败（已尝试 ${#urls[@]} 个源）。"
  fi
  verify_sha256 "${archive}" "${expected}"
  unzip -q "${archive}" -d "${tmpdir}"
  binary="$(find "${tmpdir}" -type f -name xray | head -n 1)"
  [ -n "${binary}" ] || fatal "安装包中未找到 xray 可执行文件。"
  install -m 0755 "${binary}" "${XRAY_BIN}"
  ensure_binary_runs "${XRAY_BIN}" "xray" version
  rm -rf "${tmpdir}"
  print_ok "xray 已安装到 ${XRAY_BIN}"
}

cloudflared_runtime_version_ok() {
  local file="$1"
  local expected="$2"
  local actual
  chmod 0755 "${file}" 2>/dev/null || return 1
  actual="$("${file}" version 2>/dev/null | grep -oE '[0-9]{4}\.[0-9]+\.[0-9]+' | head -n 1 || true)"
  [ "${actual}" = "${expected}" ]
}

# 尝试安装单个 cloudflared 版本；失败只返回 1，由调用方决定回退，绝不中途退出。
install_cloudflared_candidate() {
  if declare -F dependency_transaction >/dev/null; then
    dependency_transaction install_cloudflared_candidate_locked "$@"
  else
    install_cloudflared_candidate_locked "$@"
  fi
}

install_cloudflared_candidate_locked() {
  local version="$1"
  local expected="$2"
  local verify_mode="$3"
  local asset="$4"
  local tmpfile dl_expected="" dependency_claim=false
  if declare -F dependency_cloud_claimable >/dev/null && dependency_cloud_claimable; then dependency_claim=true; fi
  local -a urls=()

  urls+=("https://github.com/cloudflare/cloudflared/releases/download/${version}/${asset}")
  [ -n "${CLOUDFLARED_MIRROR_BASE:-}" ] && urls+=("${CLOUDFLARED_MIRROR_BASE}/${asset}")

  tmpfile="$(mktemp)" || return 1
  print_info "正在安装 cloudflared ${version}（${asset}）"
  # sha256 模式：每个源下载后立即按官方 digest 判定，拦截页/半截文件直接换源（runtime 模式无预期值）。
  if [ "${verify_mode}" = "sha256" ]; then
    dl_expected="${expected}"
  fi
  if ! SBM_DL_EXPECT_SHA256="${dl_expected}" SBM_DL_MAX_TIME="${SBM_DL_MAX_TIME:-900}" \
    download_file_multi "${tmpfile}" "${urls[@]}"; then
    rm -f "${tmpfile}"
    print_warn "下载 cloudflared ${version} 失败（已尝试 ${#urls[@]} 个源）。"
    return 1
  fi
  if [ "${verify_mode}" = "sha256" ]; then
    if ! sha256_matches "${tmpfile}" "${expected}"; then
      rm -f "${tmpfile}"
      print_warn "cloudflared ${version} SHA256 校验失败，已丢弃该文件。"
      return 1
    fi
  elif ! cloudflared_runtime_version_ok "${tmpfile}" "${version}"; then
    rm -f "${tmpfile}"
    print_warn "cloudflared ${version} 运行时版本校验失败。"
    return 1
  fi
  if ! install_atomic "${tmpfile}" "${CLOUDFLARED_BIN}" 0755; then
    rm -f "${tmpfile}"
    print_warn "写入 ${CLOUDFLARED_BIN} 失败。"
    return 1
  fi
  rm -f "${tmpfile}"
  if ! ensure_binary_runs "${CLOUDFLARED_BIN}" "cloudflared" version; then
    return 1
  fi
  if [[ "$dependency_claim" = true ]]; then
    dependency_receipt_write cloudflared "$CLOUDFLARED_BIN" download - - || print_warn "cloudflared 已安装，但无法记录归属；卸载时将保守保留。"
  fi
  print_ok "cloudflared 已安装到 ${CLOUDFLARED_BIN}（${version}，校验：${verify_mode}）"
  return 0
}

install_cloudflared_bin() {
  local arch asset fallback_version fallback_expected
  local info latest_version latest_digest runtime_mode
  arch="$(detect_arch)" || fatal "暂不支持当前 CPU 架构：$(uname -m)"
  asset="${CLOUDFLARED_ASSET[$arch]:-}"
  [ -n "${asset}" ] || fatal "未配置 ${arch} 对应的 cloudflared 安装包。"
  fallback_version="${CLOUDFLARED_FALLBACK_VERSION:-}"
  fallback_expected="${CLOUDFLARED_SHA256[$arch]:-}"
  runtime_mode="${CLOUDFLARED_ALLOW_RUNTIME_VERIFY:-0}"

  # 最新版优先：能拿到 GitHub API 的版本+digest 时走完整 SHA256。
  # 拿不到 digest 时不再 fail-closed 卡死安装，而是回退到固定版本（同样完整校验）——
  # 这是"有时装不上"最常见的根因（API 被墙/限流/资产 digest 缺失）。
  if [ "${CLOUDFLARED_LATEST:-false}" = "true" ]; then
    info="$(cloudflared_latest_info "${asset}" 2>/dev/null || true)"
    latest_version="${info%% *}"
    if [ "${info}" = "${latest_version}" ]; then
      latest_digest=""
    else
      latest_digest="${info#* }"
    fi
    if [ -n "${latest_version}" ] && [ -n "${latest_digest}" ]; then
      print_info "cloudflared 官方最新版本：${latest_version}"
      if install_cloudflared_candidate "${latest_version}" "${latest_digest}" sha256 "${asset}"; then
        return 0
      fi
      print_warn "最新版 cloudflared ${latest_version} 安装失败，回退固定版本。"
    elif [ -n "${latest_version}" ] && [ "${latest_version}" = "${fallback_version}" ] && [ -n "${fallback_expected}" ]; then
      # 版本恰好等于固定回退版本：可用固定版本表的 digest 完整校验
      if install_cloudflared_candidate "${latest_version}" "${fallback_expected}" sha256 "${asset}"; then
        return 0
      fi
    elif [ -n "${latest_version}" ] && [ "${runtime_mode}" = "1" ]; then
      print_warn "无法获取 cloudflared ${latest_version} 的官方 digest，按显式配置降级为运行时版本校验。"
      if install_cloudflared_candidate "${latest_version}" "" runtime "${asset}"; then
        return 0
      fi
    elif [ -n "${latest_version}" ]; then
      print_warn "无法获取 cloudflared ${latest_version} 的可信 SHA256，回退固定版本 ${fallback_version:-（未配置）}。"
    else
      print_warn "无法获取 cloudflared 最新版本信息，回退固定版本 ${fallback_version:-（未配置）}。"
    fi
  fi

  if [ "${CLOUDFLARED_LATEST:-false}" != "true" ] && [ -n "${CLOUDFLARED_VERSION:-}" ] &&
    [ "${CLOUDFLARED_VERSION}" != "${fallback_version}" ]; then
    fatal "固定版本模式仅支持内置回退版本 ${fallback_version:-（未配置）}，请改用 CLOUDFLARED_LATEST=true。"
  fi

  # 固定版本兜底（官方 → 本仓库镜像），摘要来自版本表，安全强度不降级。
  if [ -n "${fallback_version}" ] && [ -n "${fallback_expected}" ]; then
    if install_cloudflared_candidate "${fallback_version}" "${fallback_expected}" sha256 "${asset}"; then
      return 0
    fi
    fatal "cloudflared 安装失败：最新版与固定版本 ${fallback_version} 均不可用（已尝试官方源与本仓库镜像）。"
  fi
  fatal "无法获取 cloudflared 可信版本/校验值，拒绝安装未校验的二进制。"
}

install_core() {
  acquire_lock
  ensure_dependencies
  init_storage
  sync_project_assets_from_source
  install_xray_core
  ensure_aux_cores_for_nodes
  if argo_required; then
    install_cloudflared_bin
  else
    print_info "未启用 Argo：跳过 cloudflared 安装（仅 Argo 节点需要，节省磁盘与内存）。"
    cleanup_unused_cloudflared
  fi
  ensure_low_memory_guard
  render_config
  apply_network_tune
  if systemd_available; then
    create_systemd_units
  elif openrc_available; then
    create_openrc_units
    create_cron_watchdog
  else
    create_cron_watchdog
  fi
  start_service
  restart_all_argo_nodes
  sanitize_permissions
  release_lock
}

update_script() {
  local latest_tag
  # 首选 GitHub API；不可用时回退 jsdelivr 镜像索引（只接受 v0.0.0 语义化 tag，
  # 防止二进制镜像等特殊 tag 混入）
  latest_tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --retry 2 --retry-delay 2 --max-time 20 -H "Accept: application/vnd.github+json" "https://api.github.com/repos/${REPO_OWNER}/${REPO_NAME}/releases/latest" 2>/dev/null | jq -r '.tag_name // empty' 2>/dev/null || true)"
  if [ -z "${latest_tag}" ]; then
    latest_tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --retry 2 --max-time 20 "https://data.jsdelivr.com/v1/package/gh/${REPO_OWNER}/${REPO_NAME}" 2>/dev/null | jq -r '.versions[]? | select(type == "string" and test("^v[0-9]+\\.[0-9]+\\.[0-9]+$"))' 2>/dev/null | head -n 1 || true)"
    [ -n "${latest_tag}" ] && print_info "GitHub API 不可用，已经 jsdelivr 获取最新版本：${latest_tag}"
  fi
  if [ -z "${latest_tag}" ]; then
    # GitHub 与 jsdelivr 均不可用（仓库 suspended 等）：回退 CF 分发安装器内嵌版本号
    latest_tag="$(curl -fsSL --proto '=https' --proto-redir '=https' --retry 2 --max-time 20 "${DL_BASE_URL}/install.sh" 2>/dev/null | grep -m1 '^PROJECT_VERSION=' | cut -d\" -f2 | sed 's/\r$//')"
    [ -n "${latest_tag}" ] && print_info "已从 CF 分发获取最新版本：${latest_tag}"
  fi
  [ -n "${latest_tag}" ] || {
    print_err "无法获取最新发布版本（GitHub API、jsdelivr 与 CF 分发均不可用）。"
    return 1
  }
  acquire_lock
  # 更新失败必须返回菜单，而不是让 fatal/exit 把交互会话一起带走
  if ! install_release_bundle "${latest_tag}"; then
    release_lock
    print_err "更新失败，当前版本保持可用。"
    return 1
  fi
  sanitize_permissions
  cleanup_unused_cloudflared || true
  apply_network_tune || true
  # 让运行中的服务与新版本文件保持一致（配置未变时仅为快速重启）
  if [ -x "${XRAY_BIN}" ] && [ -f "${CONFIG_FILE}" ]; then
    print_info "重启服务以应用新版本..."
    start_service || true
    restart_all_argo_nodes || true
  fi
  ensure_sub || sub_report_notify_failure "订阅上报未成功（下次巡检会重试，可用 sub status 查看）。"
  release_lock
  print_ok "项目文件已更新到 ${latest_tag}"
  return 0
}

# Uninstall deliberately supports only the installed default layout. There is no
# dependency receipts allow conservative cloudflared/nginx removal; other shared binaries stay.
# Bash + Linux /proc + BusyBox-compatible readlink/stat/awk are sufficient.
uninstall_path_guard() {
  local path="$1" expected="$2" part="" component
  [[ "$path" = "$expected" && "$path" = /* && "$path" != / ]] || return 1
  local -a components=()
  IFS=/ read -r -a components <<<"$path"
  for component in "${components[@]}"; do
    [[ -n "$component" ]] || continue
    [[ "$component" != . && "$component" != .. ]] || return 1
    part="$part/$component"
    [[ ! -L "$part" ]] || return 1
    if [[ -e "$part" ]]; then
      [[ "$(stat -c %u "$part")" = 0 ]] || return 1
    fi
  done
}

uninstall_no_mounts() {
  local path="$1" mount rest
  [[ -r /proc/self/mountinfo ]] || return 1
  while read -r _ _ _ _ mount rest; do
    case "$mount" in "$path"|"$path"/*) return 1 ;; esac
  done </proc/self/mountinfo
}

uninstall_file_line() {
  [[ -e "$1" ]] || return 0
  [[ -f "$1" && ! -L "$1" ]] && grep -Fxq -- "$2" "$1" || return 1
  # Refuse overridden/duplicate commands and stop hooks in a modified unit.
  case "$1" in
    *.service|*.timer)
      awk -v expected="$2" '/^[[:space:]]*(Exec[A-Za-z]*|Unit)[[:space:]]*=/ { if ($0 != expected) exit 1; n++ } END { if (n != 1) exit 1 }' "$1" || return 1 ;;
  esac
  return 0
}

uninstall_preflight() {
  local path name expected
  [[ "$EUID" = 0 && -r /proc/self/stat && -r /proc/self/mountinfo ]] || return 1
  for name in stat readlink grep awk rm sleep; do command -v "$name" >/dev/null || return 1; done
  [[ "$SERVICE_NAME" = 'xray-manager' && "$WATCHDOG_SERVICE_NAME" = 'xray-manager-watchdog' && "$WATCHDOG_TIMER_NAME" = 'xray-manager-watchdog.timer' ]] || return 1
  local -a names=(BASE_DIR LIB_DIR INSTALL_BIN RUNTIME_DIR CONFIG_FILE PID_FILE LOCK_FILE LOCK_DIR_FALLBACK WATCHDOG_TARGET SYSTEMD_SERVICE_FILE SYSTEMD_WATCHDOG_SERVICE_FILE SYSTEMD_WATCHDOG_TIMER_FILE OPENRC_SERVICE_FILE XRAY_BIN CLOUDFLARED_BIN)
  local -a paths=('/usr/local/etc/xray-manager' '/usr/local/lib/xray-manager' '/usr/local/bin/xm' '/usr/local/etc/xray-manager/runtime' '/usr/local/etc/xray-manager/config.json' '/usr/local/etc/xray-manager/runtime/xray.pid' '/usr/local/etc/xray-manager/.lock' '/usr/local/etc/xray-manager/.lock.d' '/usr/local/etc/xray-manager/watchdog.sh' '/etc/systemd/system/xray-manager.service' '/etc/systemd/system/xray-manager-watchdog.service' '/etc/systemd/system/xray-manager-watchdog.timer' '/etc/init.d/xray-manager' '/usr/local/bin/xray' '/usr/local/bin/cloudflared')
  for ((name=0; name<${#names[@]}; name++)); do
    expected="${names[$name]}"
    uninstall_path_guard "${!expected}" "${paths[$name]}" || return 1
  done
  [[ -d "$BASE_DIR" && -d "$LIB_DIR" ]] || return 1
  for path in "$BASE_DIR" "$LIB_DIR" "$INSTALL_BIN" "$SYSTEMD_SERVICE_FILE" "$SYSTEMD_WATCHDOG_SERVICE_FILE" "$SYSTEMD_WATCHDOG_TIMER_FILE" "$OPENRC_SERVICE_FILE"; do uninstall_no_mounts "$path" || return 1; done
  uninstall_file_line "$SYSTEMD_SERVICE_FILE" "ExecStart=${XRAY_BIN} run -c $CONFIG_FILE" || return 1
  uninstall_file_line "$SYSTEMD_WATCHDOG_SERVICE_FILE" "ExecStart=$WATCHDOG_TARGET" || return 1
  uninstall_file_line "$SYSTEMD_WATCHDOG_TIMER_FILE" "Unit=$WATCHDOG_SERVICE_NAME.service" || return 1
  uninstall_file_line "$OPENRC_SERVICE_FILE" "command=\"${XRAY_BIN}\"" || return 1
  uninstall_file_line "$OPENRC_SERVICE_FILE" "command_args=\"run -c $CONFIG_FILE\"" || return 1
  uninstall_file_line "$INSTALL_BIN" 'if ! xm_load_all; then' || return 1
  # A modified/redirected loaded unit must not be stopped merely by its name.
  if systemd_available; then
    for path in "$SYSTEMD_SERVICE_FILE" "$SYSTEMD_WATCHDOG_SERVICE_FILE" "$SYSTEMD_WATCHDOG_TIMER_FILE"; do
      name="${path##*/}"
      expected="$(systemctl show -p LoadState --value "$name")" || return 1
      if [[ -e "$path" ]]; then
        [[ "$expected" = loaded ]] || return 1
        [[ "$(systemctl show -p FragmentPath --value "$name")" = "$path" ]] || return 1
        expected="$(systemctl show -p DropInPaths --value "$name")" || return 1
        [[ -z "$expected" ]] || return 1
      else
        [[ "$expected" = not-found ]] || return 1
      fi
    done
  elif [[ -e "$SYSTEMD_SERVICE_FILE" || -e "$SYSTEMD_WATCHDOG_SERVICE_FILE" || -e "$SYSTEMD_WATCHDOG_TIMER_FILE" ]]; then
    return 1
  fi
  if [[ -e "$OPENRC_SERVICE_FILE" ]]; then openrc_available || return 1; fi
  uninstall_path_guard "$TUIC_BIN" '/usr/local/bin/tuic-server' || return 1
  uninstall_path_guard "$HYSTERIA_BIN" '/usr/local/bin/hysteria' || return 1
  uninstall_path_guard "$TUIC_PID_FILE" "$RUNTIME_DIR/tuic.pid" || return 1
  uninstall_path_guard "$HYSTERIA_PID_FILE" "$RUNTIME_DIR/hysteria.pid" || return 1
  uninstall_path_guard "$BASE_DIR/nginx.pid" "$BASE_DIR/nginx.pid" || return 1
  return 0
}

# /proc stat field 22 (starttime) distinguishes PID reuse, including same executable.
uninstall_process_start() {
  local stat rest
  IFS= read -r stat <"/proc/$1/stat" || return 1
  rest="${stat##*) }"
  local -a fields=()
  read -r -a fields <<<"$rest"
  [[ "${fields[0]:-}" != Z && "${fields[0]:-}" != X && "${fields[19]:-}" =~ ^[0-9]+$ ]] || return 1
  printf '%s' "${fields[19]}"
}

uninstall_arg_pair() {
  local i count=0
  for ((i=0; i<${#uninstall_args[@]}; i++)); do
    if [[ "${uninstall_args[$i]}" = "$1" ]]; then
      [[ "${uninstall_args[$((i+1))]:-}" = "$2" ]] || return 1
      count=$((count + 1))
    fi
  done
  [[ "$count" = 1 ]]
}

uninstall_process_owned() {
  local pid="$1" binary="$2" kind="$3" exe arg log
  exe="$(readlink "/proc/$pid/exe")" || return 1
  [[ "$exe" = "$(readlink -f "$binary")" ]] || return 1
  local -a uninstall_args=()
  while IFS= read -r -d '' arg; do uninstall_args+=("$arg"); done <"/proc/$pid/cmdline"
  case "$kind" in
    core) [[ "${#uninstall_args[@]}" = 4 && "${uninstall_args[1]:-}" = run ]] && uninstall_arg_pair -c "$CONFIG_FILE" ;;
    tuic) [[ "${#uninstall_args[@]}" = 3 ]] && uninstall_arg_pair -c "$BASE_DIR/tuic.json" ;;
    hysteria) uninstall_arg_pair -c "$BASE_DIR/hysteria.yaml" || uninstall_arg_pair --config "$BASE_DIR/hysteria.yaml" ;;
    http)
      if [[ "${binary##*/}" = darkhttpd ]]; then
        { [[ "${uninstall_args[1]:-}" = "$BASE_DIR/sub/public" ]] || [[ "${uninstall_args[1]:-}" = "$BASE_DIR/sub" ]]; } && uninstall_arg_pair --addr 127.0.0.1
      else
        [[ "${#uninstall_args[@]}" = 8 ]] && uninstall_arg_pair -m http.server && { uninstall_arg_pair --directory "$BASE_DIR/sub/public" || uninstall_arg_pair --directory "$BASE_DIR/sub"; } && uninstall_arg_pair --bind 127.0.0.1
      fi ;;
    nginx)
      # nginx rewrites argv to a single master-process title on Linux.
      [[ "${uninstall_args[0]:-}" = "nginx: master process nginx -c $BASE_DIR/nginx.conf" || "${uninstall_args[0]:-}" = "nginx: master process $binary -c $BASE_DIR/nginx.conf" ]] ;;
    cloud)
      [[ "${uninstall_args[1]:-}" = tunnel ]] || return 1
      log="$(readlink "/proc/$pid/fd/1")" || return 1
      case "$log" in "$BASE_DIR/logs/"*.cloudflared.log|"$BASE_DIR/logs/sub-tunnel.log")
        [[ "${log#"$BASE_DIR/logs/"}" != */* && "$log" != *' (deleted)' ]] ;;
        *) return 1 ;;
      esac ;;
    *) return 1 ;;
  esac
}

uninstall_record_pid() {
  local file="$1" binary="$2" kind="$3" pid start
  [[ -e "$file" || -L "$file" ]] || return 0
  uninstall_path_guard "$file" "$file" || return 1
  [[ -f "$file" ]] || return 1
  pid="$(<"$file")"
  [[ "$pid" =~ ^[1-9][0-9]{0,9}$ && "$pid" != "$$" ]] || return 1
  ((pid > 1 && pid <= 2147483647)) || return 1
  if [[ ! -d "/proc/$pid" ]]; then return 0; fi
  start="$(uninstall_process_start "$pid")" || return 1
  uninstall_process_owned "$pid" "$binary" "$kind" || return 1
  [[ "$(uninstall_process_start "$pid")" = "$start" ]] || return 1
  uninstall_pids+=("$pid"); uninstall_starts+=("$start"); uninstall_bins+=("$binary"); uninstall_kinds+=("$kind")
}

uninstall_collect_pids() {
  local file binary
  uninstall_record_pid "$PID_FILE" "${XRAY_BIN}" core || return 1
  uninstall_record_pid "$TUIC_PID_FILE" "$TUIC_BIN" tuic || return 1
  uninstall_record_pid "$HYSTERIA_PID_FILE" "$HYSTERIA_BIN" hysteria || return 1
  if [[ -e "$BASE_DIR/nginx.pid" ]]; then
    binary="$(command -v nginx)" || return 1
    uninstall_record_pid "$BASE_DIR/nginx.pid" "$binary" nginx || return 1
  fi
  for file in "$RUNTIME_DIR"/*.pid; do
    [[ -e "$file" || -L "$file" ]] || continue
    case "$file" in "$PID_FILE"|"$TUIC_PID_FILE"|"$HYSTERIA_PID_FILE") continue ;; esac
    if [[ "$file" = "$RUNTIME_DIR/sub-http.pid" ]]; then
      binary="$(command -v darkhttpd || true)"
      if [[ -n "$binary" ]] && uninstall_record_pid "$file" "$binary" http; then continue; fi
      binary="$(command -v python3 || true)"
      [[ -n "$binary" ]] && uninstall_record_pid "$file" "$binary" http || return 1
    else
      uninstall_record_pid "$file" "$CLOUDFLARED_BIN" cloud || return 1
    fi
  done
}

uninstall_stop_recorded() {
  local i pid start n
  for ((i=0; i<${#uninstall_pids[@]}; i++)); do
    pid="${uninstall_pids[$i]}"; start="${uninstall_starts[$i]}"
    [[ -d "/proc/$pid" ]] || continue
    [[ "$(uninstall_process_start "$pid")" = "$start" ]] || return 1
    uninstall_process_owned "$pid" "${uninstall_bins[$i]}" "${uninstall_kinds[$i]}" || return 1
    [[ "$(uninstall_process_start "$pid")" = "$start" ]] || return 1
    kill -TERM "$pid" || return 1
    for n in 1 2 3 4 5 6 7 8 9 10; do
      [[ -d "/proc/$pid" ]] || break
      [[ "$(uninstall_process_start "$pid")" = "$start" ]] || break
      sleep 1
    done
    # No SIGKILL: resistant processes (and nginx workers) require manual review.
    # In particular, never signal a PID again after observing changed identity.
    if [[ -d "/proc/$pid" ]]; then
      start="$(uninstall_process_start "$pid")" || return 1
      print_err "进程 $pid 未确认退出，保留文件。"; return 1
    fi
  done
}

uninstall_remove_cron() {
  local old line new="" err
  command -v crontab >/dev/null || return 0
  if ! old="$(LC_ALL=C crontab -l 2>&1)"; then
    case "$old" in *'no crontab for '*) return 0 ;; *) return 1 ;; esac
  fi
  while IFS= read -r line; do
    if [[ "$line" = "* * * * * $WATCHDOG_TARGET >/dev/null 2>&1" ]]; then continue; fi
    # Unknown entries referencing this installation need manual review; never
    # remove sibling commands via a substring filter.
    [[ "$line" != *"$WATCHDOG_TARGET"* ]] || return 1
    new+="$line"$'\n'
  done <<<"$old"
  [[ "$new" = "$old"$'\n' ]] || printf '%s' "$new" | crontab - || return 1
}

uninstall_stop_supervisors() {
  local path name state
  if systemd_available; then
    for path in "$SYSTEMD_WATCHDOG_TIMER_FILE" "$SYSTEMD_WATCHDOG_SERVICE_FILE" "$SYSTEMD_SERVICE_FILE"; do
      [[ -e "$path" ]] || continue
      name="${path##*/}"
      systemctl stop "$name" || return 1
      state="$(systemctl show -p ActiveState --value "$name")" || return 1
      [[ "$state" = inactive || "$state" = failed ]] || return 1
      if [[ "$path" != "$SYSTEMD_WATCHDOG_SERVICE_FILE" ]]; then systemctl disable "$name" || return 1; fi
    done
  fi
  if [[ -e "$OPENRC_SERVICE_FILE" ]]; then
    rc-service "$SERVICE_NAME" stop || return 1
    if rc-service "$SERVICE_NAME" status >/dev/null 2>&1; then return 1; fi
    rc-update del "$SERVICE_NAME" default || return 1
  fi
}

# Catch orphan/unrecorded processes retaining our configs, logs or working dir.
# We do not kill them based on a scan: ambiguous ownership is a hard stop.
uninstall_no_references() {
  local proc pid arg target fd
  for proc in /proc/[0-9]*; do
    pid="${proc##*/}"
    [[ "$pid" != "$$" && "$pid" != "$BASHPID" ]] || continue
    [[ -d "$proc" ]] || continue
    if [[ ! -r "$proc/cmdline" ]]; then [[ ! -d "$proc" ]] && continue; return 1; fi
    while IFS= read -r -d '' arg; do
      case "$arg" in "$BASE_DIR"|"$BASE_DIR"/*|"$LIB_DIR"|"$LIB_DIR"/*) return 1 ;; esac
    done <"$proc/cmdline"
    for fd in "$proc/cwd" "$proc"/fd/*; do
      target="$(readlink "$fd" 2>/dev/null || true)"
      case "$target" in "$BASE_DIR"|"$BASE_DIR"/*|"$LIB_DIR"|"$LIB_DIR"/*) return 1 ;; esac
    done
  done
}

uninstall_locked() {
  uninstall_preflight || return 1
  # Failed attempts leave this marker: watchdogs remain inhibited until operator
  # review. Retry uninstall to finish; to resume instead, inspect the remaining
  # installation, remove BASE_DIR/.uninstalling manually and re-enable its services.
  # Reinstallation alone intentionally does not bypass this safety marker.
  uninstall_path_guard "$BASE_DIR/.uninstalling" "$BASE_DIR/.uninstalling" || return 1
  : >"$BASE_DIR/.uninstalling" || return 1
  uninstall_stop_recorded || return 1
  uninstall_no_references || return 1
  # Revalidate paths immediately before deletion. Shared binaries and lib-common
  # are intentionally not in this list, regardless of other-manager detection.
  uninstall_preflight || return 1
  rm -f -- "$SYSTEMD_SERVICE_FILE" "$SYSTEMD_WATCHDOG_SERVICE_FILE" "$SYSTEMD_WATCHDOG_TIMER_FILE" "$OPENRC_SERVICE_FILE" || return 1
  if systemd_available; then systemctl daemon-reload || return 1; fi
  if declare -F dependency_uninstall >/dev/null; then
    dependency_uninstall
  else
    print_warn "保留 cloudflared/nginx：依赖归属模块缺失，无法安全检查。"
  fi
  rm -f -- "$INSTALL_BIN" || return 1
  rm -rf -- "$LIB_DIR" "$BASE_DIR" || return 1
}

uninstall_project() {
  local -a uninstall_pids=() uninstall_starts=() uninstall_bins=() uninstall_kinds=()
  confirm_yes "这将卸载 ${PROJECT_NAME}，是否继续？" || return 1
  if ! uninstall_preflight || ! uninstall_collect_pids; then
    print_err "卸载预检失败：仅支持默认安装路径，进程/服务归属必须明确；未删除文件。"; return 1
  fi
  # Stop relaunch sources BEFORE acquiring the lock or signalling any child.
  if ! uninstall_remove_cron || ! uninstall_stop_supervisors; then
    print_err "无法停止自动拉起来源；保留项目文件。"; return 1
  fi
  # Avoid acquire_lock's init_storage side effects during removal.
  if command -v flock >/dev/null; then
    [[ -f "$LOCK_FILE" && ! -L "$LOCK_FILE" ]] || return 1
    exec {LOCK_FD}<"$LOCK_FILE" || return 1
    if ! flock -w "${LOCK_TIMEOUT:-30}" "$LOCK_FD"; then
      eval "exec ${LOCK_FD}>&-"; LOCK_FD=""; return 1
    fi
  else
    mkdir "$LOCK_DIR_FALLBACK" || return 1
  fi
  LOCK_HELD=true
  if ! uninstall_locked; then
    release_lock
    print_err "卸载未完成，已保留尚未删除的文件；请检查服务、PID、挂载和权限后重试。若需恢复运行，确认安装完整后手动删除 $BASE_DIR/.uninstalling 并重新启用服务。"; return 1
  fi
  release_lock
  print_ok "管理器已卸载；cloudflared/nginx 按上述逐项检查结果删除或保留。其他共享核心/TUIC/Hysteria、共享库及系统网络设置保留。"
}