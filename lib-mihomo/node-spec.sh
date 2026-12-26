#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# 协议注册表：新增协议只要在这几个函数里加分支，渲染/链接/菜单/网页会自动跟上。

proto_default_port() {
  case "$1" in
  vless-reality) printf '24443' ;;
  vless-xhttp-reality) printf '24451' ;;
  vless-ws-tls) printf '24444' ;;
  vless-argo) printf '8001' ;;
  anytls) printf '24446' ;;
  tuic) printf '24447' ;;
  hy2) printf '24448' ;;
  socks5) printf '24449' ;;
  snell) printf '24450' ;;
  *) return 1 ;;
  esac
}

proto_label() {
  case "$1" in
  vless-reality) printf 'VLESS + REALITY' ;;
  vless-xhttp-reality) printf 'VLESS + XHTTP + REALITY' ;;
  vless-ws-tls) printf 'VLESS + WS + TLS（回源/CDN）' ;;
  vless-argo) printf 'VLESS + WS + Argo 隧道' ;;
  anytls) printf 'AnyTLS' ;;
  tuic) printf 'TUIC v5' ;;
  hy2) printf 'Hysteria2' ;;
  socks5) printf 'SOCKS5' ;;
  snell) printf 'Snell v6' ;;
  *) printf '%s' "$1" ;;
  esac
}

proto_desc() {
  case "$1" in
  vless-reality) printf '抗封锁最强，不需要域名和证书；伪装目标默认 bing。' ;;
  vless-ws-tls) printf '挂 CDN/回源最常用；需要域名指向本机（TLS 证书可用自签）。' ;;
  vless-argo) printf '只监听回环，由 cloudflared 隧道对外；不需要公网端口和证书。' ;;
  anytls) printf '轻量 TLS 代理，单端口多路复用，适合低配机。' ;;
  tuic) printf 'QUIC + BBR，弱网表现好；UDP 转发天然可用。' ;;
  hy2) printf 'Hysteria2，QUIC + 混淆，高带宽场景首选。' ;;
  socks5) printf '标准 SOCKS5（可选 UDP），给局域网设备或其它程序当跳板。' ;;
  snell) printf 'Snell v6，单端口 PSK 加密代理（Surge/mihomo 系客户端）；v6 内置流量整形，不支持 obfs。' ;;
  *) printf '%s' "$1" ;;
  esac
}

proto_alias() {
  case "${1,,}" in
  vless-reality | reality | vlrt | rel) printf 'vless-reality' ;;
  vless-xhttp-reality | xhttp-reality | xhrt | vlxh | xht) printf 'vless-xhttp-reality' ;;
  vless-ws-tls | ws | vless-ws | ws-tls | wspt) printf 'vless-ws-tls' ;;
  vless-argo | argo | vlpt) printf 'vless-argo' ;;
  anytls | any | anypt) printf 'anytls' ;;
  tuic | tuic-v5 | tupt) printf 'tuic' ;;
  hy2 | hysteria2 | hy | hypt) printf 'hy2' ;;
  socks5 | socks | s5 | socks5pt) printf 'socks5' ;;
  snell | sn | snell6 | sn6) printf 'snell' ;;
  *) return 1 ;;
  esac
}

# parse_protocols <csv|all|none>：按 PROTOCOL_ORDER 归一化并去重，未知值返回 1。
parse_protocols() {
  local raw="${1:-}" item canonical out=() seen=" "
  case "${raw,,}" in
  "" | none) return 0 ;;
  all | '*') out=("${PROTOCOL_ORDER[@]}") ;;
  *)
    local IFS=','
    for item in ${raw}; do
      item="${item// /}"
      [ -n "${item}" ] || continue
      if ! canonical="$(proto_alias "${item}")"; then
        print_err "未知协议：${item}（可用：${PROTOCOL_ORDER[*]}）"
        return 1
      fi
      case "${seen}" in
      *" ${canonical} "*) continue ;;
      esac
      seen+="${canonical} "
      out+=("${canonical}")
    done
    ;;
  esac
  # 保持 PROTOCOL_ORDER 的展示顺序
  local p
  for p in "${PROTOCOL_ORDER[@]}"; do
    local hit=""
    for item in "${out[@]:-}"; do
      [ "${item}" = "${p}" ] && hit=1 && break
    done
    [ -n "${hit}" ] && printf '%s\n' "${p}"
  done
  return 0
}

proto_needs_cert() {
  case "$1" in
  vless-ws-tls | anytls | tuic | hy2) return 0 ;;
  *) return 1 ;;
  esac
}

proto_is_loopback() {
  [ "$1" = "vless-argo" ]
}

proto_users_shape() {
  case "$1" in
  anytls | tuic | hy2) printf 'map' ;;
  socks5 | vless-reality | vless-xhttp-reality | vless-ws-tls | vless-argo) printf 'list' ;;
  snell) printf 'psk' ;;
  *) printf 'list' ;;
  esac
}

proto_uses_uuid() {
  case "$1" in
  vless-reality | vless-xhttp-reality | vless-ws-tls | vless-argo | tuic) return 0 ;;
  *) return 1 ;;
  esac
}

proto_default_ws_path() {
  case "$1" in
  vless-ws-tls) printf '/ws' ;;
  vless-argo) printf '/argo' ;;
  *) printf '' ;;
  esac
}

proto_uses_ws() {
  case "$1" in
  vless-ws-tls | vless-argo) return 0 ;;
  *) return 1 ;;
  esac
}

# 供菜单/网页展示：一行一个 "id<TAB>标签<TAB>默认端口"
proto_uses_reality() {
  case "$1" in
  vless-reality | vless-xhttp-reality) return 0 ;;
  *) return 1 ;;
  esac
}

# 传输方式：CDN 回源与 Argo 隧道节点可选 ws 或 xhttp；xhttp-reality 固定 xhttp，其余固定 ws。
proto_default_transport() {
  case "$1" in
  vless-xhttp-reality | vless-ws-tls | vless-argo) printf 'xhttp' ;;
  *) printf 'ws' ;;
  esac
}

proto_supports_transport() {
  case "$1" in
  vless-ws-tls | vless-argo) return 0 ;;
  *) return 1 ;;
  esac
}

# 节点实际传输：优先 nodes.json 里的 transport，其次协议默认值。
proto_transport() {
  local proto="${1:-}" t=""
  # settings 优先：cdn_node_sync / argo_node_sync 与 --cdn-transport / --argo-transport 都写这里，
  # 这样已存在的节点也能跟着切换传输方式，不用删了重建。
  t="$(manager_env_or_setting "transport_${proto//-/_}" "")"
  if [ -z "${t}" ] && node_exists "${proto}" 2>/dev/null; then
    t="$(node_field "${proto}" transport 2>/dev/null || printf '')"
  fi
  [ -n "${t}" ] || t="$(proto_default_transport "${proto}")"
  printf '%s' "${t}"
}

# XHTTP 路径：节点值 > settings.xhttp_path > /xhttp
proto_xhttp_path() {
  local p=""
  if node_exists "${1:-}" 2>/dev/null; then
    p="$(node_field "${1}" xhttp_path 2>/dev/null || printf '')"
  fi
  [ -n "${p}" ] || p="$(get_setting "xhttp_path" "")"
  [ -n "${p}" ] || p="${DEFAULT_XHTTP_PATH}"
  printf '%s' "${p}"
}

proto_table() {
  local p
  for p in "${PROTOCOL_ORDER[@]}"; do
    printf '%s\t%s\t%s\n' "${p}" "$(proto_label "${p}")" "$(proto_default_port "${p}")"
  done
}
