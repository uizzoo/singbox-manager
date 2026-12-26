#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# ---------- 基础片段 ----------

render_yaml_q() {
  printf "'%s'" "$(printf '%s' "${1-}" | sed "s/'/''/g")"
}

render_log_level() {
  local lvl
  lvl="$(manager_env_or_setting "log_level" "warning")"
  case "${lvl}" in
  silent | error | warning | info | debug) printf '%s' "${lvl}" ;;
  *) printf 'warning' ;;
  esac
}

render_clash_port() {
  local p
  p="$(manager_env_or_setting "clash_api_port" "19990")"
  is_port "${p}" && printf '%s' "${p}" || printf '19990'
}

render_clash_api_enabled() {
  case "$(manager_env_or_setting "clash_api" "1")" in
  0 | off | no | false) return 1 ;;
  *) return 0 ;;
  esac
}

render_clash_secret() {
  local s
  s="$(get_setting "clash_api_secret" "")"
  if [ -z "${s}" ]; then
    s="$(openssl rand -hex 16)"
    set_setting "clash_api_secret" "${s}"
  fi
  printf '%s' "${s}"
}

# ---------- 单节点渲染 ----------

# mihomo 的 listener 字段是 kebab-case；users 有三种形状：
# vless/vmess/socks 是数组，anytls/tuic/hysteria2 是 map（用户名/密码 或 uuid/密码）。
render_listener() {
  local proto="$1" port listen sni uuid password
  port="$(node_field "${proto}" port)"
  listen="$(node_field "${proto}" listen)"
  [ -n "${listen}" ] || listen="0.0.0.0"
  sni="$(node_field "${proto}" sni)"
  uuid="$(secret_field "${proto}" uuid)"
  password="$(secret_field "${proto}" password)"

  printf '  - name: %s\n' "$(render_yaml_q "${proto}")"
  case "${proto}" in
  vless-reality)
    printf '    type: vless\n'
    printf '    listen: %s\n' "$(render_yaml_q "${listen}")"
    printf '    port: %s\n' "${port}"
    printf '    users:\n'
    printf '      - username: %s\n' "$(render_yaml_q "u1")"
    printf '        uuid: %s\n' "$(render_yaml_q "${uuid}")"
    printf '        flow: %s\n' "$(render_yaml_q "xtls-rprx-vision")"
    printf '    reality-config:\n'
    printf '      dest: %s\n' "$(render_yaml_q "$(node_field "${proto}" dest)")"
    printf '      private-key: %s\n' "$(render_yaml_q "$(secret_field "${proto}" reality_private)")"
    printf '      short-id:\n'
    printf '        - %s\n' "$(render_yaml_q "$(secret_field "${proto}" short_id)")"
    printf '      server-names:\n'
    printf '        - %s\n' "$(render_yaml_q "${sni}")"
    ;;
  vless-xhttp-reality)
    printf '    type: vless\n'
    printf '    listen: %s\n' "$(render_yaml_q "${listen}")"
    printf '    port: %s\n' "${port}"
    printf '    users:\n'
    printf '      - username: %s\n' "$(render_yaml_q "u1")"
    printf '        uuid: %s\n' "$(render_yaml_q "${uuid}")"
    printf '    xhttp-config:\n'
    printf '      path: %s\n' "$(render_yaml_q "$(proto_xhttp_path "${proto}")")"
    printf '    reality-config:\n'
    printf '      dest: %s\n' "$(render_yaml_q "$(node_field "${proto}" dest)")"
    printf '      private-key: %s\n' "$(render_yaml_q "$(secret_field "${proto}" reality_private)")"
    printf '      short-id:\n'
    printf '        - %s\n' "$(render_yaml_q "$(secret_field "${proto}" short_id)")"
    printf '      server-names:\n'
    printf '        - %s\n' "$(render_yaml_q "${sni}")"
    ;;
  vless-ws-tls | vless-argo)
    printf '    type: vless\n'
    printf '    listen: %s\n' "$(render_yaml_q "${listen}")"
    printf '    port: %s\n' "${port}"
    printf '    users:\n'
    printf '      - username: %s\n' "$(render_yaml_q "u1")"
    printf '        uuid: %s\n' "$(render_yaml_q "${uuid}")"
    # 两种传输可以同时开在同一个端口：mihomo 的 xhttp handler 只吃 xhttp 路径，
    # 其它路径回退给 ws mux，所以 ws 与 xhttp 能共用一个 listen 端口（已实测两个客户端同时连通）。
    local tr ws_p xh_p
    tr="$(proto_transport "${proto}")"
    ws_p="$(node_field "${proto}" ws_path)"
    xh_p="$(proto_xhttp_path "${proto}")"
    if [ "${tr}" = "both" ] && [ "${ws_p}" = "${xh_p}" ]; then
      print_err "ws 路径与 xhttp 路径不能相同（都是 ${ws_p}），否则 xhttp 会把 ws 请求也吃掉。"
      return 1
    fi
    if [ "${tr}" = "ws" ] || [ "${tr}" = "both" ]; then
      printf '    ws-path: %s\n' "$(render_yaml_q "${ws_p}")"
    fi
    if [ "${tr}" = "xhttp" ] || [ "${tr}" = "both" ]; then
      printf '    xhttp-config:\n'
      printf '      path: %s\n' "$(render_yaml_q "${xh_p}")"
    fi
    if [ "${proto}" = "${CDN_PROTOCOL}" ]; then
      render_cert_lines "${sni}" || return 1
    fi
    ;;
  anytls)
    printf '    type: anytls\n'
    printf '    listen: %s\n' "$(render_yaml_q "${listen}")"
    printf '    port: %s\n' "${port}"
    printf '    users:\n'
    printf '      %s: %s\n' "$(render_yaml_q "$(secret_field "${proto}" username)")" "$(render_yaml_q "${password}")"
    render_cert_lines "${sni}"
    ;;
  tuic)
    printf '    type: tuic\n'
    printf '    listen: %s\n' "$(render_yaml_q "${listen}")"
    printf '    port: %s\n' "${port}"
    printf '    users:\n'
    printf '      %s: %s\n' "$(render_yaml_q "${uuid}")" "$(render_yaml_q "${password}")"
    printf '    congestion-controller: %s\n' "$(render_yaml_q "bbr")"
    render_cert_lines "${sni}"
    ;;
  hy2)
    printf '    type: hysteria2\n'
    printf '    listen: %s\n' "$(render_yaml_q "${listen}")"
    printf '    port: %s\n' "${port}"
    printf '    users:\n'
    printf '      %s: %s\n' "$(render_yaml_q "$(secret_field "${proto}" username)")" "$(render_yaml_q "${password}")"
    render_cert_lines "${sni}"
    printf '    up: %s\n' "$(render_yaml_q "$(manager_env_or_setting "up_mbps" "${DEFAULT_DOWN_MBPS}") Mbps")"
    printf '    down: %s\n' "$(render_yaml_q "$(manager_env_or_setting "down_mbps" "${DEFAULT_DOWN_MBPS}") Mbps")"
    local obfs
    obfs="$(secret_field "${proto}" obfs_password)"
    if [ -n "${obfs}" ]; then
      printf '    obfs: %s\n' "$(render_yaml_q "salamander")"
      printf '    obfs-password: %s\n' "$(render_yaml_q "${obfs}")"
    fi
    ;;
  snell)
    local snell_ver snell_mode snell_psk snell_psk_len
    snell_ver="$(node_field "${proto}" snell_ver)"
    [ -n "${snell_ver}" ] || snell_ver="$(manager_env_or_setting "snell_ver" "6")"
    case "${snell_ver}" in
    5 | 6) ;;
    *)
      print_err "Snell 版本只支持 5 / 6，当前：${snell_ver}"
      return 1
      ;;
    esac
    snell_psk="$(secret_field "${proto}" psk)"
    if [ "${snell_ver}" = "6" ]; then
      snell_psk_len="$(printf '%s' "${snell_psk}" | wc -c | tr -d ' ')"
      if [ "${snell_psk_len}" -lt 12 ] || [ "${snell_psk_len}" -gt 255 ]; then
        print_err "Snell v6 的 psk 长度必须在 12-255 字节之间（当前 ${snell_psk_len} 字节）。"
        return 1
      fi
    elif [ -z "${snell_psk}" ]; then
      print_err "Snell v5 的 psk 不能为空。"
      return 1
    fi
    printf '    type: snell\n'
    printf '    listen: %s\n' "$(render_yaml_q "${listen}")"
    printf '    port: %s\n' "${port}"
    printf '    psk: %s\n' "$(render_yaml_q "${snell_psk}")"
    printf '    version: %s\n' "${snell_ver}"
    printf '    udp: true\n'
    snell_mode="$(manager_env_or_setting "snell_mode" "")"
    if [ "${snell_ver}" = "5" ] && [ -n "${snell_mode}" ] && [ "${snell_mode}" != "default" ]; then
      print_err "Snell v5 不支持流量整形（mode=${snell_mode}），请改成 default 或改用 v6。"
      return 1
    fi
    case "${snell_mode}" in
    "" | default) ;;
    unshaped | unsafe-raw) printf '    mode: %s\n' "$(render_yaml_q "${snell_mode}")" ;;
    *)
      print_err "snell_mode 只支持 default / unshaped / unsafe-raw，当前：${snell_mode}"
      return 1
      ;;
    esac
    ;;
  socks5)
    printf '    type: socks\n'
    printf '    listen: %s\n' "$(render_yaml_q "${listen}")"
    printf '    port: %s\n' "${port}"
    printf '    udp: true\n'
    printf '    users:\n'
    printf '      - username: %s\n' "$(render_yaml_q "$(secret_field "${proto}" username)")"
    printf '        password: %s\n' "$(render_yaml_q "${password}")"
    ;;
  *)
    print_err "未知协议 ${proto}"
    return 1
    ;;
  esac
}

render_cert_lines() {
  local sni="$1"
  cert_ensure "${sni}" || return 1
  printf '    certificate: %s\n' "$(render_yaml_q "$(cert_file "${sni}")")"
  printf '    private-key: %s\n' "$(render_yaml_q "$(key_file "${sni}")")"
}

# ---------- 整份配置 ----------

render_config() {
  storage_init
  settings_init
  local tmp proto
  tmp="$(mktemp "${BASE_DIR}/.config.XXXXXX")"
  {
    printf '# 由 mihomo-manager 生成；手工改动会在下次 render 时被覆盖。\n'
    printf '# 内核：mihomo（更详细的键说明见 README 的「mihomo 速查」）。\n'
    printf 'mode: rule\n'
    printf 'log-level: %s\n' "$(render_log_level)"
    printf 'allow-lan: false\n'
    printf 'ipv6: true\n'
    printf 'bind-address: %s\n' "$(render_yaml_q "*")"
    render_dns_block
    if render_clash_api_enabled; then
      printf 'external-controller: %s\n' "$(render_yaml_q "127.0.0.1:$(render_clash_port)")"
      printf 'secret: %s\n' "$(render_yaml_q "$(render_clash_secret)")"
    fi
    printf 'listeners:\n'
    for proto in "${NODE_ORDER[@]}"; do
      node_exists "${proto}" || continue
      render_listener "${proto}" || {
        rm -f "${tmp}"
        return 1
      }
    done
    printf 'rules:\n'
    printf '  - MATCH,DIRECT\n'
  } >"${tmp}"

  # 落盘前用内核自检，失败则保留旧配置（fail-closed）。
  if [ -x "${MIHOMO_BIN}" ]; then
    if ! "${MIHOMO_BIN}" -t -d "${BASE_DIR}" -f "${tmp}" >"${RUNTIME_DIR}/check.log" 2>&1; then
      print_err "mihomo -t 校验失败，已保留旧配置。日志：${RUNTIME_DIR}/check.log"
      sed -n '1,10p' "${RUNTIME_DIR}/check.log" >&2 || true
      rm -f "${tmp}"
      return 1
    fi
  fi
  chmod 600 "${tmp}"
  mv "${tmp}" "${CONFIG_FILE}"
  return 0
}

# DNS：settings.dns_servers 留空则不写 dns 段（mihomo 用系统解析）。
render_dns_block() {
  local servers s
  servers="$(manager_env_or_setting "dns_servers" "")"
  [ -n "${servers}" ] || return 0
  printf 'dns:\n'
  printf '  enable: true\n'
  printf '  ipv6: true\n'
  printf '  nameserver:\n'
  # 必须带换行：最后一行没有换行时 read 返回非 0，循环体不会执行（曾导致 nameserver 为空）。
  printf '%s\n' "${servers}" | tr ',' '\n' | while IFS= read -r s; do
    s="$(printf '%s' "${s}" | tr -d ' \t')"
    [ -n "${s}" ] || continue
    printf '    - %s\n' "$(render_yaml_q "${s}")"
  done
}

render_preview() {
  [ -s "${CONFIG_FILE}" ] || render_config || return 1
  sed -e 's/^secret: .*/secret: '"'"'***'"'"'/' -e 's/private-key: .*/private-key: '"'"'***'"'"'/' "${CONFIG_FILE}"
}
