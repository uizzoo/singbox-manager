#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# 节点查看/编辑/删除/应用。所有写操作都串行化（run_locked），避免并发改坏 JSON。

node_require() {
  local proto="${1:-}"
  if [ -z "${proto}" ]; then
    print_err "需要指定协议。"
    return 1
  fi
  if ! node_exists "${proto}"; then
    print_err "${proto} 还没有创建节点。"
    return 1
  fi
  return 0
}

node_list() {
  local count proto
  storage_init
  count="$(node_count)"
  print_title "已配置协议（${count} 个）"
  if [ "${count}" = "0" ]; then
    print_warn "还没有任何节点，先执行「新增协议」。"
    return 2
  fi
  printf '  %-14s %-7s %-10s %-24s %s\n' "协议" "端口" "监听" "SNI" "说明"
  print_hr
  for proto in "${NODE_ORDER[@]}"; do
    node_exists "${proto}" || continue
    printf '  %-14s %-7s %-10s %-24s %s\n' \
      "${proto}" "$(node_field "${proto}" port)" "$(node_field "${proto}" listen)" \
      "$(node_field "${proto}" sni)" "$(proto_label "${proto}")"
  done
  printf '\n'
  print_dim "查看链接：mmb link；单协议：mmb link <协议>"
  return 0
}

node_show() {
  local proto_raw="${1:-}" proto
  storage_init
  if [ -z "${proto_raw}" ]; then
    node_list
    return $?
  fi
  if ! proto="$(proto_alias "${proto_raw}")"; then
    print_err "未知协议：${proto_raw}"
    return 1
  fi
  node_require "${proto}" || return 1
  print_title "${proto} · $(proto_label "${proto}")"
  print_kv "端口" "$(node_field "${proto}" port)"
  print_kv "监听" "$(node_field "${proto}" listen)"
  print_kv "SNI" "$(node_field "${proto}" sni)"
  case "${proto}" in
  vless-reality)
    print_kv "伪装目标" "$(node_field "${proto}" dest)"
    print_kv "公钥" "$(secret_field "${proto}" reality_public)"
    print_kv "shortId" "$(secret_field "${proto}" short_id)"
    print_kv "私钥" "$(mask_secret "$(secret_field "${proto}" reality_private)" 8)"
    ;;
  vless-ws-tls | vless-argo)
    print_kv "WS 路径" "$(node_field "${proto}" ws_path)"
    print_kv "UUID" "$(secret_field "${proto}" uuid)"
    ;;
  tuic)
    print_kv "UUID" "$(secret_field "${proto}" uuid)"
    print_kv "密码" "$(mask_secret "$(secret_field "${proto}" password)" 4)"
    ;;
  anytls | hy2 | socks5)
    print_kv "用户名" "$(secret_field "${proto}" username)"
    print_kv "密码" "$(mask_secret "$(secret_field "${proto}" password)" 4)"
    ;;
  snell)
    local snell_ver_disp
    snell_ver_disp="$(node_field "${proto}" snell_ver || true)"
    [ -n "${snell_ver_disp}" ] || snell_ver_disp="$(manager_env_or_setting "snell_ver" "6")"
    print_kv "PSK" "$(mask_secret "$(secret_field "${proto}" psk)" 4)"
    print_kv "版本" "v${snell_ver_disp}"
    print_kv "模式" "$(manager_env_or_setting "snell_mode" "default")"
    ;;
  esac
  if proto_needs_cert "${proto}"; then
    print_kv "证书目录" "$(cert_dir_for "$(node_field "${proto}" sni)")"
  fi
  printf '\n'
  return 0
}

# 修改端口 / SNI / WS 路径 / REALITY 目标。回车表示保留原值。
node_edit_field() {
  local proto_raw="${1:-}" proto port sni ws_path dest
  storage_init
  if ! proto="$(proto_alias "${proto_raw}")"; then
    print_err "未知协议：${proto_raw}"
    return 1
  fi
  node_require "${proto}" || return 1
  ask_default "端口" "$(node_field "${proto}" port)" port
  if ! is_port "${port}"; then
    print_err "端口不合法：${port}"
    return 1
  fi
  ask_default "SNI/域名" "$(node_field "${proto}" sni)" sni
  if proto_uses_ws "${proto}"; then
    ask_default "WS 路径" "$(node_field "${proto}" ws_path)" ws_path
    node_update_field "${proto}" ws_path "${ws_path}"
  fi
  if [ "${proto}" = "vless-reality" ]; then
    ask_default "REALITY 伪装目标" "$(node_field "${proto}" dest)" dest
    node_update_field "${proto}" dest "${dest}"
  fi
  node_update_field "${proto}" port "${port}"
  node_update_field "${proto}" sni "${sni}"
  if proto_needs_cert "${proto}"; then
    cert_ensure "${sni}" >/dev/null || return 1
  fi
  print_ok "已更新 ${proto}。"
  return 0
}

# 轮换密钥：uuid / password / REALITY 密钥对（会让旧链接立即失效）。
node_rotate() {
  local proto_raw="${1:-}" proto secret_json pair
  storage_init
  if ! proto="$(proto_alias "${proto_raw}")"; then
    print_err "未知协议：${proto_raw}"
    return 1
  fi
  node_require "${proto}" || return 1
  if ! confirm "确认轮换 ${proto} 的密钥？旧链接会立即失效" n; then
    print_info "已取消。"
    return 0
  fi
  secret_json="$(jq --arg uuid "$(uuid_gen)" --arg pw "$(rand_password 16)" \
    '.[$k] | .uuid = $uuid | .password = $pw' --arg k "${proto}" "${SECRETS_FILE}")"
  if [ "${proto}" = "snell" ]; then
    secret_json="$(printf '%s' "${secret_json}" | jq --arg psk "$(rand_password 32)" '.psk = $psk')"
  fi
  if [ "${proto}" = "vless-reality" ]; then
    pair="$(reality_keypair)" || return 1
    secret_json="$(printf '%s' "${secret_json}" | jq \
      --arg rp "$(printf '%s\n' "${pair}" | sed -n '1p')" \
      --arg rpub "$(printf '%s\n' "${pair}" | sed -n '2p')" \
      --arg sid "$(reality_short_id)" \
      '.reality_private = $rp | .reality_public = $rpub | .short_id = $sid')"
  fi
  json_write "${SECRETS_FILE}" '.[$k] = $v' --arg k "${proto}" --argjson v "${secret_json}" || return 1
  print_ok "${proto} 密钥已轮换。"
  return 0
}

node_remove_cmd() {
  local proto_raw="${1:-}" proto
  storage_init
  if ! proto="$(proto_alias "${proto_raw}")"; then
    print_err "未知协议：${proto_raw}"
    return 1
  fi
  node_require "${proto}" || return 1
  if ! confirm "确认删除节点 ${proto}（证书保留）？" n; then
    print_info "已取消。"
    return 0
  fi
  node_remove "${proto}"
  print_ok "${proto} 已删除；记得重新应用配置。"
  return 0
}

# 应用：渲染配置 + 内核自检 + 重启服务。
node_apply() {
  storage_init
  settings_init
  if [ "$(node_count)" = "0" ]; then
    print_err "还没有任何节点，先执行「新增协议」。"
    return 1
  fi
  apply_global_tuning
  argo_node_sync || return 1
  if [ -n "$(manager_env_or_setting "cdn_origin_host" "")" ] || \
    [ -n "$(manager_env_or_setting "cdn_origin_port" "")" ] || \
    [ -n "$(manager_env_or_setting "cdn_host" "")" ]; then
    cdn_node_sync || return 1
  fi
  print_info "渲染配置并自检..."
  render_config || return 1
  print_ok "配置已写入 ${CONFIG_FILE}"
  service_restart || return 1
  print_ok "服务已重启。"
  return 0
}

node_status() {
  local ver ports
  storage_init
  settings_init
  if [ -x "${MIHOMO_BIN}" ]; then
    ver="$("${MIHOMO_BIN}" -v 2>/dev/null | head -n1)"
  else
    ver="未安装"
  fi
  local bin_name="${MIHOMO_BIN##*/}"
  ports="$(ss -lntupH 2>/dev/null | awk -v bin="${MIHOMO_BIN}" -v name="${bin_name}" 'index($0, bin) > 0 || (name != "" && index($0, "\"" name "\"") > 0) { c = ($1 ~ /^(tcp|tcp6|udp|udp6)$/) ? 5 : 4; print $c }' | paste -sd ' ' - || true)"
  print_title "运行状态"
  print_kv "内核" "${ver}"
  print_kv "配置" "${CONFIG_FILE}"
  print_kv "节点数" "$(node_count)"
  print_kv "服务" "$(service_status_text)"
  print_kv "监听" "${ports:-无}"
  return 0
}
