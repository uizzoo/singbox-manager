#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# 非交互 CLI：网页生成的一键命令走这里。所有参数以 --key value 传入。

cli_usage() {
  cat <<'EOF'
用法：
  mmb add --protocols <csv|all> [--sni DOM] [--ws-path /ws]
          [--reality-dest host:443] [--cdn-host DOM] [--cdn-port N]
          [--argo-token TOK] [--argo-domain DOM] [--argo-mode token|quick]
          [--argo-cdn-host DOM|IP] [--argo-protocol auto|http2|quic]
          [--sub-backend URL] [--sub-token TOK] [--sub-name NAME]
          [--sub-collection NAME] [--sub-target SingBox|ClashMeta|JSON]
          [--ports proto=port,proto=port] [--socks-user U] [--socks-pass P]
          [--snell-psk PSK] [--snell-ver 5|6] [--snell-mode default|unshaped|unsafe-raw]
          [--server-ip IP] [--up-mbps N] [--down-mbps N] [--name PREFIX]
          [--log-level LEVEL] [--clash-port N] [--no-clash]
          [--xhttp-path /xhttp] [--transport ws|xhttp|both]
          [--cdn-origin-host DOM] [--cdn-origin-port N] [--cdn-transport ws|xhttp|both]
          [--cdn-cert PEM] [--cdn-key PEM] [--argo-transport ws|xhttp|both]
          [--uuid UUID] [--passwd PASS] [--net-tune 0|1] [--dns-servers A,B]
          [--direct-host DOM] [--debug 0|1]
  mmb list                     列出已配置协议
  mmb show <协议>              查看单个协议详情
  mmb edit <协议>              修改端口/SNI/传输等
  mmb rotate <协议>            轮换密钥（UUID/密码/PSK）
  mmb rm <协议>                删除协议
  mmb apply                    重新渲染配置并重启服务
  mmb sub --push                上报 Sub-Store
  mmb link [--proto P]         打印分享链接
  mmb status                   查看状态
EOF
}

cli_key() {
  case "${1:-}" in
  protocols | protocol | p) printf '__PROTOCOLS__' ;;
  ports | port) printf '__PORTS__' ;;
  sni) printf 'MMB_SNI' ;;
  ws-path) printf 'MMB_WS_PATH' ;;
  reality-dest) printf 'MMB_REALITY_DEST' ;;
  cdn-host) printf 'MMB_CDN_HOST' ;;
  cdn-port) printf 'MMB_CDN_PORT' ;;
  argo-token) printf 'MMB_ARGO_TOKEN' ;;
  argo-domain) printf 'MMB_ARGO_DOMAIN' ;;
  argo-mode) printf 'MMB_ARGO_MODE' ;;
  argo-cdn-host) printf 'MMB_ARGO_CDN_HOST' ;;
  argo-protocol) printf 'MMB_ARGO_PROTOCOL' ;;
  sub-backend) printf 'MMB_SUB_BACKEND' ;;
  sub-token) printf 'MMB_SUB_TOKEN' ;;
  sub-name) printf 'MMB_SUB_NAME' ;;
  sub-collection) printf 'MMB_SUB_COLLECTION' ;;
  sub-target) printf 'MMB_SUB_TARGET' ;;
  server-ip) printf 'MMB_SERVER_IP' ;;
  up-mbps) printf 'MMB_UP_MBPS' ;;
  down-mbps) printf 'MMB_DOWN_MBPS' ;;
  name) printf 'MMB_NAME' ;;
  log-level) printf 'MMB_LOG_LEVEL' ;;
  clash-port) printf 'MMB_CLASH_API_PORT' ;;
  no-clash) printf 'MMB_CLASH_API' ;;
  socks-user | username) printf 'MMB_USERNAME' ;;
  socks-pass | password) printf 'MMB_PASSWORD' ;;
  snell-psk) printf 'MMB_SNELL_PSK' ;;
  snell-ver) printf 'MMB_SNELL_VER' ;;
  snell-mode) printf 'MMB_SNELL_MODE' ;;
  xhttp-path) printf 'MMB_XHTTP_PATH' ;;
  transport) printf 'MMB_TRANSPORT' ;;
  cdn-origin-host) printf 'MMB_CDN_ORIGIN_HOST' ;;
  cdn-origin-port) printf 'MMB_CDN_ORIGIN_PORT' ;;
  cdn-transport) printf 'MMB_CDN_TRANSPORT' ;;
  cdn-cert) printf 'MMB_CDN_CERT' ;;
  cdn-key) printf 'MMB_CDN_KEY' ;;
  argo-transport) printf 'MMB_ARGO_TRANSPORT' ;;
  uuid) printf 'MMB_UUID' ;;
  passwd | node-password) printf 'MMB_PASSWORD' ;;
  net-tune | bbr) printf 'MMB_NET_TUNE' ;;
  dns-servers) printf 'MMB_DNS_SERVERS' ;;
  direct-host) printf 'MMB_DIRECT_HOST' ;;
  debug | debug-flag) printf 'MMB_DEBUG_FLAG' ;;
  *) return 1 ;;
  esac
}

# cli_parse <outfile> <args...>：逐行写 KEY=value，值不经过 shell 解析。
cli_parse() {
  local out="${1}" key value var
  shift
  : >"${out}"
  while [ "$#" -gt 0 ]; do
    case "${1}" in
    --no-clash)
      printf 'MMB_CLASH_API=0\n' >>"${out}"
      shift
      ;;
    --*=*)
      key="${1#--}"
      key="${key%%=*}"
      value="${1#*=}"
      var="$(cli_key "${key}")" || {
        print_err "未知参数：--${key}"
        return 1
      }
      printf '%s=%s\n' "${var}" "${value}" >>"${out}"
      shift
      ;;
    --*)
      key="${1#--}"
      if [ "$#" -lt 2 ]; then
        print_err "参数 --${key} 缺少值。"
        return 1
      fi
      value="${2}"
      var="$(cli_key "${key}")" || {
        print_err "未知参数：--${key}"
        return 1
      }
      printf '%s=%s\n' "${var}" "${value}" >>"${out}"
      shift 2
      ;;
    *)
      print_err "未知参数：${1}"
      return 1
      ;;
    esac
  done
  return 0
}

# cli_apply_ports "proto=port,proto2=port2"：写入 settings.json 的 port_<proto> 键，
# node_want_port 会优先读它，因此网页里每个协议可以单独指定端口。
cli_apply_ports() {
  local spec="${1}" item raw proto port i j other key existing
  local -a want_proto=() want_port=()
  while IFS= read -r item; do
    [ -n "${item}" ] || continue
    proto="${item%%=*}"
    port="${item#*=}"
    if [ "${proto}" = "${item}" ] || [ -z "${port}" ]; then
      print_err "端口格式不正确：${item}（应为 协议=端口）"
      return 1
    fi
    raw="${item%%=*}"
    if ! proto="$(proto_alias "${raw}")"; then
      print_err "未知协议：${raw}"
      return 1
    fi
    if ! is_port "${port}"; then
      print_err "端口不合法：${item}"
      return 1
    fi
    want_proto+=("${proto}")
    want_port+=("${port}")
  done <<EOF
$(printf "%s" "${spec}" | tr "," "\n")
EOF
  # 先校验再写库：同一协议重复、两个协议抢同一端口、以及和已配置的其它协议撞端口。
  for ((i = 0; i < ${#want_proto[@]}; i++)); do
    for ((j = i + 1; j < ${#want_proto[@]}; j++)); do
      if [ "${want_port[i]}" = "${want_port[j]}" ]; then
        print_err "端口 ${want_port[i]} 被 ${want_proto[i]} 与 ${want_proto[j]} 重复占用。"
        return 1
      fi
    done
  done
  for ((i = 0; i < ${#want_proto[@]}; i++)); do
    for other in "${NODE_ORDER[@]}"; do
      [ "${other}" = "${want_proto[i]}" ] && continue
      key="port_$(node_env_key "${other}")"
      existing="$(get_setting "${key}" "")"
      if [ -n "${existing}" ] && [ "${existing}" = "${want_port[i]}" ]; then
        print_err "端口 ${existing} 已被 ${other} 使用，请换一个给 ${want_proto[i]}。"
        return 1
      fi
    done
  done
  for ((i = 0; i < ${#want_proto[@]}; i++)); do
    set_setting "port_$(node_env_key "${want_proto[i]}")" "${want_port[i]}"
  done
  return 0
}

cli_add() {
  storage_init
  settings_init
  local envfile protocols="" ports_spec="" proto key value had_sni=0
  envfile="$(mktemp "${RUNTIME_DIR}/cli.XXXXXX")"
  if ! cli_parse "${envfile}" "$@"; then
    rm -f "${envfile}"
    return 1
  fi
  while IFS='=' read -r key value; do
    [ -n "${key}" ] || continue
    if [ "${key}" = "__PROTOCOLS__" ]; then
      protocols="${value}"
    elif [ "${key}" = "__PORTS__" ]; then
      ports_spec="${value}"
    else
      key="${key#MMB_}"
      key="${key,,}"
      set_setting "${key}" "${value}"
      [ "${key}" = "sni" ] && had_sni=1
    fi
  done <"${envfile}"
  rm -f "${envfile}"
  if [ -n "${ports_spec}" ]; then
    cli_apply_ports "${ports_spec}" || return 1
  fi
  [ -n "${protocols}" ] || protocols="all"
  if ! install_all >/dev/null; then
    print_err "安装依赖/内核失败。"
    return 1
  fi
  if ! node_add_many "${protocols}"; then
    return 1
  fi
  if [ "${had_sni}" = "1" ]; then
    local sni
    sni="$(get_setting sni "")"
    for proto in $(parse_protocols "${protocols}"); do
      [ -n "${proto}" ] || continue
      node_update_field "${proto}" sni "${sni}"
      if proto_needs_cert "${proto}"; then
        cert_ensure "${sni}" >/dev/null || return 1
      fi
    done
  fi
  apply_global_tuning
  local cdn_on=0 cdn_port argo_port
  if [ -n "$(manager_env_or_setting "cdn_origin_host" "")" ] || \
    [ -n "$(manager_env_or_setting "cdn_origin_port" "")" ] || \
    [ -n "$(manager_env_or_setting "cdn_host" "")" ]; then
    cdn_on=1
  fi
  # CDN 回源和 Argo 是两个独立节点、各占一个端口，不共用：撞端口要提前拦，别建一半。
  if [ "${cdn_on}" = "1" ] && [ -n "$(manager_env_or_setting "argo_mode" "")" ]; then
    cdn_port="$(manager_env_or_setting "cdn_origin_port" "${DEFAULT_CDN_ORIGIN_PORT}")"
    argo_port="$(node_want_port "${ARGO_PROTOCOL}")"
    if [ "${cdn_port}" = "${argo_port}" ]; then
      print_err "CDN 回源端口和 Argo 端口不能是同一个（都是 ${cdn_port}）。两个节点各占一个端口，改一个再试。"
      return 1
    fi
  fi
  argo_node_sync || return 1
  if [ "${cdn_on}" = "1" ]; then
    cdn_node_sync || return 1
  fi
  render_config || return 1
  service_restart || return 1
  print_ok "配置已生成并应用。"
  # Argo：quick 模式的域名要等隧道起来才存在。这里顺手把隧道拉起来并抓域名，
  # 否则链接会缺主机名，看起来像「节点没建成功」。
  case "$(manager_env_or_setting "argo_mode" "")" in
  quick)
    if [ -z "$(manager_env_or_setting "argo_domain" "")" ]; then
      if ! argo_installed; then
        print_info "Argo 是临时隧道（quick）：正在安装 cloudflared..."
        argo_install_binary >/dev/null 2>&1 ||
          print_warn "cloudflared 安装失败，稍后手动执行 mmb argo install。"
      fi
      if argo_installed; then
        print_info "正在启动隧道并自动获取临时域名..."
        if argo_start >/dev/null 2>&1 && [ -n "$(manager_env_or_setting "argo_domain" "")" ]; then
          print_ok "Argo 临时域名已获取：$(manager_env_or_setting "argo_domain" "")"
        else
          print_warn "隧道域名暂时没拿到：等几秒执行 mmb link 会自动重试抓取，或 mmb argo logs 看隧道状态。"
        fi
      fi
    fi
    ;;
  token)
    if ! argo_installed; then
      print_info "Argo 是命名隧道（token）：正在安装 cloudflared..."
      argo_install_binary >/dev/null 2>&1 ||
        print_warn "cloudflared 安装失败，稍后手动执行 mmb argo install。"
    fi
    if argo_installed; then
      print_info "正在启动命名隧道（token）..."
      if argo_start; then
        if argo_tunnel_registered; then
          print_ok "Argo 命名隧道已连接（Registered tunnel connection）。"
        else
          print_warn "隧道还没连上：mmb argo logs 看错误（token 不对 / 隧道没绑定 public hostname / 出不了 QUIC）。"
        fi
      else
        print_warn "Argo 服务启动失败：mmb argo logs 查看原因。"
      fi
    fi
    if [ -z "$(manager_env_or_setting "argo_domain" "")" ]; then
      print_warn "命名隧道还没填对外域名：链接会缺主机名。先在 CF 面板给隧道绑定 public hostname，再补 --argo-domain 重跑。"
    fi
    ;;
  esac
  if [ -n "$(get_setting sub_backend "")" ]; then
    sub_push || print_warn "Sub-Store 上报失败，稍后可运行 mmb sub --push。"
  fi
  printf '\n分享链接：\n'
  link_all || true
  return 0
}

cli_sub_push() {
  sub_push || return 1
  sub_link || return 1
  printf '\n'
  return 0
}
