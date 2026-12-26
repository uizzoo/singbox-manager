#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# 内核 / 依赖安装与卸载。mihomo 从 MetaCubeX 官方 GitHub Release 下载 .gz，
# 复用官方 digest 做 SHA-256 校验；不使用任何第三方中转。

install_arch() {
  case "$(arch_name)" in
  amd64) printf 'amd64' ;;
  arm64) printf 'arm64' ;;
  arm) printf 'armv7' ;;
  *)
    print_err "不支持的架构：$(arch_name)"
    return 1
    ;;
  esac
}

install_deps() {
  local missing=() bin
  for bin in curl jq openssl; do
    command -v "${bin}" >/dev/null 2>&1 || missing+=("${bin}")
  done
  if [ "${#missing[@]}" = "0" ]; then
    print_ok "基础依赖齐全（curl / jq / openssl）。"
    return 0
  fi
  print_info "安装依赖：${missing[*]}"
  case "$(pkg_manager)" in
  apt | apt-get) DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq curl jq openssl ;;
  dnf) dnf install -y curl jq openssl ;;
  yum) yum install -y curl jq openssl ;;
  apk) apk add --no-cache curl jq openssl ;;
  *)
    print_err "未识别包管理器，请手动安装：${missing[*]}"
    return 1
    ;;
  esac
  print_ok "依赖安装完成。"
  return 0
}

# 从 GitHub API 取 latest 资产（优先 .gz，digest 形如 sha256:xxx）。
install_asset_info() {
  local arch
  arch="$(install_arch)" || return 1
  local json
  json="$(curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 60 \
    'https://api.github.com/repos/MetaCubeX/mihomo/releases/latest' 2>/dev/null)" || {
    print_err "无法访问 GitHub API。"
    return 1
  }
  local hit
  hit="$(printf '%s' "${json}" | jq -er --arg arch "${arch}" \
    '[.assets[] | select(.name | contains("linux-" + $arch) and endswith(".gz"))][0] |
     select(.browser_download_url | startswith("https://github.com/")) |
     select(.digest | type == "string") |
     [.browser_download_url, .digest, .name] | @tsv')" || {
    print_err "没有找到 mihomo linux-${arch} 的官方 .gz 资产（含 SHA-256 digest）。"
    return 1
  }
  printf '%s' "${hit}"
}

install_kernel() {
  local force="${1:-0}"
  if [ -x "${MIHOMO_BIN}" ] && [ "${force}" != "1" ]; then
    print_ok "mihomo 已安装：$("${MIHOMO_BIN}" -v 2>/dev/null | head -n1 || printf '版本未知')"
    return 0
  fi
  install_deps || return 1
  local info url digest name want got tmp
  info="$(install_asset_info)" || return 1
  url="$(printf '%s' "${info}" | cut -f1)"
  digest="$(printf '%s' "${info}" | cut -f2 | sed 's/^sha256://')"
  name="$(printf '%s' "${info}" | cut -f3)"
  print_info "下载 ${name} ..."
  tmp="$(mktemp "${RUNTIME_DIR}/mihomo.XXXXXX" 2>/dev/null || mktemp /tmp/mihomo.XXXXXX)"
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 20 --max-time 300 \
    -o "${tmp}.gz" "${url}"; then
    print_err "下载失败：${url}"
    rm -f "${tmp}.gz"
    return 1
  fi
  if [ -z "${digest}" ]; then
    print_warn "官方未提供 digest，跳过校验（不推荐）。"
  else
    got="$(sha256sum "${tmp}.gz" | awk '{print $1}')"
    if [ "${got}" != "${digest}" ]; then
      print_err "SHA-256 校验失败：期望 ${digest}，实际 ${got}。"
      rm -f "${tmp}.gz"
      return 1
    fi
    print_ok "SHA-256 校验通过。"
  fi
  if ! gzip -dc "${tmp}.gz" >"${tmp}.bin" 2>/dev/null; then
    print_err "解压失败。"
    rm -f "${tmp}.gz" "${tmp}.bin"
    return 1
  fi
  if ! grep -aqE 'MetaCubeX|mihomo' "${tmp}.bin"; then
    print_warn "解压结果不像 mihomo 二进制，请确认资产来源。"
  fi
  chmod 755 "${tmp}.bin"
  mv "${tmp}.bin" "${MIHOMO_BIN}"
  rm -f "${tmp}.gz"
  print_ok "mihomo 已安装到 ${MIHOMO_BIN}"
  return 0
}

install_cloudflared() {
  if command -v cloudflared >/dev/null 2>&1 || [ -x "${CLOUDFLARED_BIN}" ]; then
    print_ok "cloudflared 已安装。"
    return 0
  fi
  argo_install_binary || return 1
  return 0
}

install_all() {
  install_deps || return 1
  install_kernel || return 1
  return 0
}

# 卸载只支持默认安装布局（与 sing-box 套一致）：任一路径被环境变量改到
# 非默认位置、含符号链接分量或非 root 所有，一律拒绝且不删任何文件。
install_uninstall_preflight() {
  [[ "${EUID:-$(id -u)}" = 0 ]] || return 1
  [[ "${SERVICE_NAME}" = 'mihomo-manager' && "${ARGO_SERVICE_NAME}" = 'mihomo-manager-argo' ]] || return 1
  uninstall_path_guard "${BASE_DIR}" '/usr/local/etc/mihomo-manager' || return 1
  uninstall_path_guard "${LIB_DIR}" '/usr/local/lib/mihomo-manager' || return 1
  uninstall_path_guard "${MIHOMO_BIN}" '/usr/local/bin/mihomo' || return 1
  uninstall_path_guard "${SYSTEMD_SERVICE_FILE}" '/etc/systemd/system/mihomo-manager.service' || return 1
  uninstall_path_guard "${SYSTEMD_ARGO_SERVICE_FILE}" '/etc/systemd/system/mihomo-manager-argo.service' || return 1
  uninstall_path_guard "${OPENRC_SERVICE_FILE}" '/etc/init.d/mihomo-manager' || return 1
  uninstall_path_guard "/etc/init.d/${ARGO_SERVICE_NAME}" '/etc/init.d/mihomo-manager-argo' || return 1
  return 0
}

install_uninstall() {
  if ! install_uninstall_preflight; then
    print_err "卸载预检失败：仅支持默认安装路径（root、非符号链接），未删除任何文件。"
    return 1
  fi
  if ! confirm "确认卸载 mihomo-manager（服务 + 内核 + 配置 + 证书）？此操作不可撤销" n; then
    print_info "已取消。"
    return 0
  fi
  # 停服务前与删除前各复检一次，防确认/停服期间路径被换成符号链接。
  install_uninstall_preflight || {
    print_err "卸载预检失败：路径已变化，未删除任何文件。"
    return 1
  }
  service_stop >/dev/null 2>&1 || true
  service_disable >/dev/null 2>&1 || true
  argo_service_uninstall_quiet || true
  install_uninstall_preflight || {
    print_err "卸载预检失败：路径已变化，已保留剩余文件。"
    return 1
  }
  rm -f -- "${SYSTEMD_SERVICE_FILE}" "${SYSTEMD_ARGO_SERVICE_FILE}" "${OPENRC_SERVICE_FILE}" "/etc/init.d/${ARGO_SERVICE_NAME}"
  rm -rf -- "${BASE_DIR}" "${LIB_DIR}"
  rm -f -- "${MIHOMO_BIN}"
  systemctl daemon-reload >/dev/null 2>&1 || true
  print_ok "已卸载。若需保留订阅链接，请先导出。"
  return 0
}
