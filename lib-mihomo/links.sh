#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# 分享链接：只做生成，不落盘（订阅内容由 sub 模块按需写入）。
# 链接格式与 mihomo / sing-box 客户端共用，字段名以各协议 URI 规范为准。

link_node_name() {
  local proto="$1" base short p count=0
  base="$(manager_env_or_setting "name" "$(hostname 2>/dev/null || printf 'node')")"
  for p in "${NODE_ORDER[@]}"; do
    if node_exists "${p}"; then count=$((count + 1)); fi
  done
  # 只有一个节点时，名字就是用户输入的原名（中文/字母原样显示）；
  # 多节点才加短标签区分，标签用协议简写而不是内部 id。
  if [ "${count}" -le 1 ]; then
    printf '%s' "${base}"
    return 0
  fi
  case "${proto}" in
  vless-reality) short="reality" ;;
  vless-xhttp-reality) short="xhttp" ;;
  vless-ws-tls) short="cdn" ;;
  vless-argo) short="argo" ;;
  anytls) short="anytls" ;;
  tuic) short="tuic" ;;
  hy2) short="hy2" ;;
  socks5) short="socks5" ;;
  snell) short="snell" ;;
  *) short="${proto}" ;;
  esac
  printf '%s-%s' "${base}" "${short}"
}

# Argo 优选域名/IP：只改客户端「连哪台 CF 边缘」，SNI 与 Host 仍然必须是隧道域名。
link_argo_cdn_host() {
  manager_env_or_setting "argo_cdn_host" ""
}

link_cdn_host() {
  manager_env_or_setting "cdn_host" ""
}

link_cdn_port() {
  local p
  p="$(manager_env_or_setting "cdn_port" "443")"
  is_port "${p}" && printf '%s' "${p}" || printf '443'
}

link_argo_domain() {
  local d
  d="$(manager_env_or_setting "argo_domain" "")"
  d="${d#https://}"
  d="${d#http://}"
  printf '%s' "${d%/}"
}

# 对外主机：回源优先 cdn_host，Argo 用隧道域名，其它用本机公网/内网地址。
link_host() {
  local proto="$1" host
  case "${proto}" in
  vless-argo)
    host="$(link_argo_cdn_host)"
    if [ -z "${host}" ]; then host="$(link_argo_domain)"; fi
    [ -n "${host}" ] && printf '%s' "${host}" && return 0
    return 1
    ;;
  vless-ws-tls)
    host="$(link_cdn_host)"
    if [ -n "${host}" ]; then
      printf '%s' "${host}"
      return 0
    fi
    ;;
  esac
  host="$(manager_env_or_setting "direct_host" "")"
  if [ -n "${host}" ]; then
    printf '%s' "${host}"
    return 0
  fi
  server_address
}

link_port() {
  local proto="$1"
  case "${proto}" in
  vless-argo) printf '443' ;;
  vless-ws-tls)
    if [ -n "$(link_cdn_host)" ]; then
      link_cdn_port
    else
      node_field "${proto}" port
    fi
    ;;
  *) node_field "${proto}" port ;;
  esac
}

link_sni() {
  local proto="$1" sni
  case "${proto}" in
  vless-ws-tls)
    sni="$(manager_env_or_setting "cdn_origin_host" "")"
    [ -n "${sni}" ] && printf '%s' "${sni}" && return 0
    sni="$(link_cdn_host)"
    [ -n "${sni}" ] && printf '%s' "${sni}" && return 0
    ;;
  esac
  node_field "${proto}" sni
}

link_build() {
  local proto_raw="${1:-}" proto host port sni name q uuid password username transport
  if ! proto="$(proto_alias "${proto_raw}")"; then
    print_err "未知协议：${proto_raw}"
    return 1
  fi
  node_exists "${proto}" || {
    print_err "${proto} 还没有创建节点。"
    return 1
  }
  if ! host="$(link_host "${proto}")" || [ -z "${host}" ]; then
    case "${proto}" in
    vless-argo)
      print_warn "vless-argo 还没有隧道域名：quick 模式先运行 mmb argo start（会自动抓域名），token 模式补 --argo-domain 后再 mmb link。"
      ;;
    vless-ws-tls)
      print_warn "vless-ws-tls 还没有 CF 优选域名：补 --cdn-host 后再 mmb link。"
      ;;
    *)
      print_warn "${proto} 缺少对外主机名：先补 --direct-host 或 --server-ip。"
      ;;
    esac
    return 1
  fi
  port="$(link_port "${proto}")"
  sni="$(link_sni "${proto}")"
  name="$(fmt_name "$(link_node_name "${proto}")")"
  uuid="$(secret_field "${proto}" uuid)"
  password="$(secret_field "${proto}" password)"
  username="$(secret_field "${proto}" username)"
  transport="$(proto_transport "${proto}")"

  case "${proto}" in
  vless-reality)
    printf 'vless://%s@%s:%s?encryption=none&flow=xtls-rprx-vision&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&type=tcp&headerType=none#%s' \
      "${uuid}" "${host}" "${port}" "${sni}" \
      "$(secret_field "${proto}" reality_public)" "$(secret_field "${proto}" short_id)" "${name}"
    ;;
  vless-xhttp-reality)
    printf 'vless://%s@%s:%s?encryption=none&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&type=xhttp&path=%s&mode=auto#%s' \
      "${uuid}" "${host}" "${port}" "${sni}" \
      "$(secret_field "${proto}" reality_public)" "$(secret_field "${proto}" short_id)" \
      "$(fmt_urlencode "$(proto_xhttp_path "${proto}")")" "${name}"
    ;;
  vless-ws-tls)
    # both：同一端口同时开 ws 与 xhttp，两条链接各给一条（名字加后缀区分）
    if [ "${transport}" = "ws" ] || [ "${transport}" = "both" ]; then
      local n_ws="${name}"
      if [ "${transport}" = "both" ]; then n_ws="${name}-ws"; fi
      printf 'vless://%s@%s:%s?encryption=none&security=tls&sni=%s&fp=chrome&type=ws&host=%s&path=%s#%s' \
        "${uuid}" "${host}" "${port}" "${sni}" "${host}" \
        "$(fmt_urlencode "$(node_field "${proto}" ws_path)")" "${n_ws}"
      if [ "${transport}" = "both" ]; then printf '\n'; fi
    fi
    if [ "${transport}" = "xhttp" ] || [ "${transport}" = "both" ]; then
      local n_xh="${name}"
      if [ "${transport}" = "both" ]; then n_xh="${name}-xhttp"; fi
      printf 'vless://%s@%s:%s?encryption=none&security=tls&sni=%s&fp=chrome&type=xhttp&host=%s&path=%s&mode=auto#%s' \
        "${uuid}" "${host}" "${port}" "${sni}" "${host}" \
        "$(fmt_urlencode "$(proto_xhttp_path "${proto}")")" "${n_xh}"
    fi
    ;;
  vless-argo)
    # Cloudflare 隧道在边缘终结 TLS：客户端必须走 tls（wss / https），
    # SNI 与 Host 都是隧道域名；配了优选域名/IP 时只有连接地址换成它（host 变量）。
    local adomain
    adomain="$(link_argo_domain)"
    if [ -z "${adomain}" ]; then
      print_warn "vless-argo 还没有隧道域名，生成不了链接。"
      return 1
    fi
    if [ "${transport}" = "ws" ] || [ "${transport}" = "both" ]; then
      local a_ws="${name}"
      if [ "${transport}" = "both" ]; then a_ws="${name}-ws"; fi
      printf 'vless://%s@%s:%s?encryption=none&security=tls&sni=%s&fp=chrome&type=ws&host=%s&path=%s#%s' \
        "${uuid}" "${host}" "${port}" "${adomain}" "${adomain}" \
        "$(fmt_urlencode "$(node_field "${proto}" ws_path)")" "${a_ws}"
      if [ "${transport}" = "both" ]; then printf '\n'; fi
    fi
    if [ "${transport}" = "xhttp" ] || [ "${transport}" = "both" ]; then
      local a_xh="${name}"
      if [ "${transport}" = "both" ]; then a_xh="${name}-xhttp"; fi
      printf 'vless://%s@%s:%s?encryption=none&security=tls&sni=%s&fp=chrome&type=xhttp&host=%s&path=%s&mode=auto#%s' \
        "${uuid}" "${host}" "${port}" "${adomain}" "${adomain}" \
        "$(fmt_urlencode "$(proto_xhttp_path "${proto}")")" "${a_xh}"
    fi
    ;;
  anytls)
    printf 'anytls://%s@%s:%s?sni=%s&insecure=1#%s' \
      "$(fmt_urlencode "${password}")" "${host}" "${port}" "${sni}" "${name}"
    ;;
  tuic)
    printf 'tuic://%s:%s@%s:%s?congestion_control=bbr&alpn=h3&sni=%s&udp_relay_mode=native&allow_insecure=1#%s' \
      "${uuid}" "$(fmt_urlencode "${password}")" "${host}" "${port}" "${sni}" "${name}"
    ;;
  hy2)
    q="sni=${sni}&insecure=1"
    [ -n "$(secret_field "${proto}" obfs_password)" ] && \
      q="${q}&obfs=salamander&obfs-password=$(fmt_urlencode "$(secret_field "${proto}" obfs_password)")"
    printf 'hysteria2://%s@%s:%s?%s#%s' \
      "$(fmt_urlencode "${password}")" "${host}" "${port}" "${q}" "${name}"
    ;;
  socks5)
    printf 'socks5://%s:%s@%s:%s#%s' \
      "$(fmt_urlencode "${username}")" "$(fmt_urlencode "${password}")" \
      "${host}" "${port}" "${name}"
    ;;
  snell)
    local snell_ver snell_mode
    snell_ver="$(node_field "${proto}" snell_ver)"
    [ -n "${snell_ver}" ] || snell_ver="$(manager_env_or_setting "snell_ver" "6")"
    q="version=${snell_ver}"
    snell_mode="$(manager_env_or_setting "snell_mode" "default")"
    if [ "${snell_ver}" = "6" ]; then
      [ -n "${snell_mode}" ] || snell_mode="default"
      q="${q}&mode=${snell_mode}"
    fi
    q="${q}&reuse=1"
    printf 'snell://%s@%s:%s?%s#%s' \
      "$(fmt_urlencode "$(secret_field "${proto}" psk)")" "${host}" "${port}" "${q}" "${name}"
    ;;
  *)
    print_err "未知协议 ${proto}"
    return 1
    ;;
  esac
  return 0
}

# Argo quick 模式的域名只存在于隧道日志里：生成链接前顺手抓一次，
# 否则用户会看到「缺少隧道域名」而以为节点没建成功。
link_sync_argo_domain() {
  [ "$(manager_env_or_setting "argo_mode" "")" = "quick" ] || return 0
  [ -z "$(link_argo_domain)" ] || return 0
  node_exists "${ARGO_PROTOCOL}" || return 0
  argo_wait_quick_domain >/dev/null 2>&1 || argo_capture_quick_domain >/dev/null 2>&1 || true
  return 0
}

link_all() {
  local proto rc=0
  link_sync_argo_domain
  for proto in "${NODE_ORDER[@]}"; do
    node_exists "${proto}" || continue
    if link_build "${proto}"; then
      printf '\n'
    else
      rc=1
    fi
  done
  return "${rc}"
}

# 终端展示：协议 + 端口 + 链接（链接过长时换行显示）。
link_show() {
  local proto_raw="${1:-}" proto
  storage_init
  link_sync_argo_domain
  if [ -n "${proto_raw}" ]; then
    if ! proto="$(proto_alias "${proto_raw}")"; then
      print_err "未知协议：${proto_raw}"
      return 1
    fi
    print_title "$(proto_label "${proto}")"
    print_kv "端口" "$(node_field "${proto}" port)"
    print_kv "SNI" "$(node_field "${proto}" sni)"
    link_build "${proto}" || return 1
    printf '\n'
    return 0
  fi
  print_title "分享链接"
  if [ "$(node_count)" = "0" ]; then
    print_warn "还没有任何节点，先执行「新增协议」。"
    return 2
  fi
  for proto in "${NODE_ORDER[@]}"; do
    node_exists "${proto}" || continue
    printf '\n%s[%s]%s\n' "${COLOR_YELLOW}" "${proto}" "${COLOR_RESET}"
    link_build "${proto}" || true
    printf '\n'
  done
  return 0
}
