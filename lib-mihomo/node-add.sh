#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# 节点创建：所有密钥/证书在这里一次生成，写 JSON 后由 render 统一出配置。

node_env_key() {
  printf '%s' "${1//-/_}"
}

# 端口优先级：环境变量（含协议后缀）> settings.json > 协议默认端口。
node_want_port() {
  local proto="$1" def v key
  key="port_$(node_env_key "${proto}")"
  def="$(proto_default_port "${proto}")"
  if v="$(env_var "${key}")"; then
    printf '%s' "${v}"
    return 0
  fi
  v="$(get_setting "${key}" "")"
  [ -n "${v}" ] || v="${def}"
  printf '%s' "${v}"
}

node_want_sni() {
  local proto="$1" v def
  def="${DEFAULT_TLS_SERVER}"
  [ "${proto}" = "vless-reality" ] && def="${DEFAULT_REALITY_SERVER}"
  if v="$(env_var "sni")"; then
    printf '%s' "${v}"
    return 0
  fi
  v="$(get_setting "sni" "")"
  [ -n "${v}" ] || v="${def}"
  printf '%s' "${v}"
}

node_want_ws_path() {
  local proto="$1" v def
  def="$(proto_default_ws_path "${proto}")"
  if v="$(env_var "ws_path")"; then
    printf '%s' "${v}"
    return 0
  fi
  v="$(get_setting "ws_path" "")"
  [ -n "${v}" ] || v="${def}"
  printf '%s' "${v}"
}

node_want_reality_dest() {
  local v
  if v="$(env_var "reality_dest")"; then
    printf '%s' "${v}"
    return 0
  fi
  v="$(get_setting "reality_dest" "")"
  [ -n "${v}" ] || v="${DEFAULT_REALITY_SERVER}:443"
  printf '%s' "${v}"
}

# 网页/CLI 可以指定 initial secret（目前是密码）：已有 secrets.json 的值优先，
# 保证重复执行不会把已经发出去的客户端凭据换掉。
node_want_secret() {
  local key="${1}" v
  if v="$(env_var "${key}")"; then
    printf "%s" "${v}"
    return 0
  fi
  get_setting "${key}" ""
}

node_want_username() {
  local proto="$1" v
  if v="$(env_var "username")"; then
    printf '%s' "${v}"
    return 0
  fi
  v="$(get_setting "username" "")"
  [ -n "${v}" ] || v="u1"
  printf '%s' "${v}"
}

# node_add <proto> [port]：幂等，重复执行只更新端口/证书，不会重置已有密钥。
# 全局配置：UUID / 密码优先于随机生成（网页「全局配置」卡、--uuid / --passwd）。
node_want_uuid() {
  local v
  if v="$(env_var uuid)"; then printf '%s' "${v}"; return 0; fi
  get_setting "uuid" ""
}

node_want_password() {
  local v
  if v="$(env_var password)"; then printf '%s' "${v}"; return 0; fi
  get_setting "password" ""
}

# 传输方式：仅 CDN 回源 / Argo 隧道节点可配 ws|xhttp，其它协议固定。
node_want_transport() {
  local proto="$1" v key
  proto_supports_transport "${proto}" || { proto_default_transport "${proto}"; return 0; }
  key="transport_$(node_env_key "${proto}")"
  if v="$(env_var "${key}")"; then printf '%s' "${v}"; return 0; fi
  v="$(get_setting "${key}" "")"
  [ -n "${v}" ] || v="$(get_setting "transport" "")"
  [ -n "${v}" ] || v="$(proto_default_transport "${proto}")"
  printf '%s' "${v}"
}

node_want_xhttp_path() {
  local v
  if v="$(env_var xhttp_path)"; then printf '%s' "${v}"; return 0; fi
  v="$(get_setting "xhttp_path" "")"
  [ -n "${v}" ] || v="${DEFAULT_XHTTP_PATH}"
  printf '%s' "${v}"
}

node_add() {
  local proto_raw="${1:-}" port_raw="${2:-}" proto
  storage_init
  settings_init
  if ! proto="$(proto_alias "${proto_raw}")"; then
    print_err "未知协议：${proto_raw}"
    return 1
  fi
  local port
  if [ -n "${port_raw}" ]; then
    port="${port_raw}"
  else
    port="$(node_want_port "${proto}")"
  fi
  if ! is_port "${port}"; then
    print_err "端口不合法：${port}"
    return 1
  fi
  local used
  used="$(jq -r --arg k "${proto}" 'to_entries[] | select(.key != $k) | .value.port // empty' "${NODES_FILE}" 2>/dev/null || true)"
  if printf '%s\n' "${used}" | grep -qx "${port}"; then
    print_err "端口 ${port} 已被其它协议占用。"
    return 1
  fi
  if port_in_use "${port}"; then
    print_warn "端口 ${port} 当前已被其它进程监听（可能正是本管理器在跑）。"
  fi

  local listen sni ws_path dest uuid password username transport xhttp_path
  listen="0.0.0.0"
  proto_is_loopback "${proto}" && listen="127.0.0.1"
  sni="$(node_want_sni "${proto}")"
  ws_path="$(node_want_ws_path "${proto}")"
  transport="$(node_want_transport "${proto}")"
  xhttp_path="$(node_want_xhttp_path "${proto}")"
  case "${transport}" in
  ws | xhttp | both) ;;
  *)
    print_err "传输只支持 ws / xhttp / both（当前：${transport}）。"
    return 1
    ;;
  esac
  dest="$(node_want_reality_dest)"
  username="$(node_want_username "${proto}")"

  # 已有密钥就复用，保证重复执行不会让客户端失效。
  uuid="$(secret_field "${proto}" uuid)"
  password="$(secret_field "${proto}" password)"
  [ -n "${uuid}" ] || uuid="$(node_want_uuid)"
  [ -n "${uuid}" ] || uuid="$(uuid_gen)"
  [ -n "${password}" ] || password="$(node_want_secret password)"
  [ -n "${password}" ] || password="$(node_want_password)"
  [ -n "${password}" ] || password="$(rand_password 16)"

  local reality_private="" reality_public="" short_id="" obfs_password="" psk="" snell_ver="" _v=""
  reality_private="$(secret_field "${proto}" reality_private)"
  reality_public="$(secret_field "${proto}" reality_public)"
  short_id="$(secret_field "${proto}" short_id)"
  obfs_password="$(secret_field "${proto}" obfs_password)"
  psk="$(secret_field "${proto}" psk)"

  if proto_uses_reality "${proto}" && [ -z "${reality_private}" ]; then
    local pair
    if ! pair="$(reality_keypair)"; then
      print_err "生成 REALITY 密钥失败（需要 openssl）。"
      return 1
    fi
    reality_private="$(printf '%s\n' "${pair}" | sed -n '1p')"
    reality_public="$(printf '%s\n' "${pair}" | sed -n '2p')"
    short_id="$(reality_short_id)"
  fi
  if [ "${proto}" = "hy2" ] && [ -z "${obfs_password}" ]; then
    obfs_password="$(rand_password 12)"
  fi
  if [ "${proto}" = "snell" ]; then
    local psk_arg="" psk_len snell_mode_check
    if _v="$(env_var snell_ver)"; then snell_ver="${_v}"; fi
    [ -n "${snell_ver}" ] || snell_ver="$(get_setting "snell_ver" "6")"
    case "${snell_ver}" in
    5 | 6) ;;
    *)
      print_err "Snell 版本只支持 5 / 6（当前：${snell_ver}）。"
      return 1
      ;;
    esac
    if _v="$(env_var snell_psk)"; then psk_arg="${_v}"; fi
    [ -n "${psk_arg}" ] || psk_arg="$(get_setting "snell_psk" "")"
    # v6 官方要求 12-255 字节；v5 只要求非空，不能误拒短 PSK。
    if [ "${snell_ver}" = "6" ] && [ -n "${psk_arg}" ]; then
      psk_len="$(printf '%s' "${psk_arg}" | wc -c | tr -d ' ')"
      if [ "${psk_len}" -lt 12 ] || [ "${psk_len}" -gt 255 ]; then
        print_err "Snell v6 的 psk 长度必须在 12-255 字节之间（当前 ${psk_len} 字节）。"
        return 1
      fi
    fi
    snell_mode_check="$(manager_env_or_setting "snell_mode" "")"
    case "${snell_mode_check}" in
    "" | default | unshaped | unsafe-raw) ;;
    *)
      print_err "snell_mode 只支持 default / unshaped / unsafe-raw，当前：${snell_mode_check}"
      return 1
      ;;
    esac
    if [ "${snell_ver}" = "5" ] && [ -n "${snell_mode_check}" ] && [ "${snell_mode_check}" != "default" ]; then
      print_err "Snell v5 不支持流量整形（mode=${snell_mode_check}），请改成 default 或改用 v6。"
      return 1
    fi
    # 已有 psk 优先（幂等），否则用显式传入的值，最后才随机生成。
    [ -n "${psk}" ] || psk="${psk_arg}"
    [ -n "${psk}" ] || psk="$(rand_password 32)"
    if [ "${snell_ver}" = "6" ]; then
      psk_len="$(printf '%s' "${psk}" | wc -c | tr -d ' ')"
      if [ "${psk_len}" -lt 12 ] || [ "${psk_len}" -gt 255 ]; then
        print_err "Snell v6 的 psk 长度必须在 12-255 字节之间（当前 ${psk_len} 字节）。"
        return 1
      fi
    elif [ -z "${psk}" ]; then
      print_err "Snell v5 的 psk 不能为空。"
      return 1
    fi
  fi
  if proto_needs_cert "${proto}"; then
    cert_ensure "${sni}" || return 1
  fi

  local node_json secret_json now
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  node_json="$(jq -n \
    --arg type "${proto}" --arg label "$(proto_label "${proto}")" \
    --arg port "${port}" --arg listen "${listen}" --arg sni "${sni}" \
    --arg ws_path "${ws_path}" --arg transport "${transport}" --arg xpath "${xhttp_path}" \
    --arg dest "${dest}" --arg now "${now}" --arg sver "${snell_ver}" \
    '{type: $type, label: $label, port: ($port | tonumber), listen: $listen, sni: $sni, ws_path: $ws_path, transport: $transport, xhttp_path: $xpath, dest: $dest, snell_ver: $sver, created_at: $now}')"
  secret_json="$(jq -n \
    --arg uuid "${uuid}" --arg password "${password}" --arg username "${username}" \
    --arg rp "${reality_private}" --arg rpub "${reality_public}" --arg sid "${short_id}" \
    --arg obfs "${obfs_password}" --arg psk "${psk}" \
    '{uuid: $uuid, password: $password, username: $username, reality_private: $rp, reality_public: $rpub, short_id: $sid, obfs_password: $obfs, psk: $psk}')"
  node_save "${proto}" "${node_json}" "${secret_json}"
  print_ok "${proto} 已就绪（端口 ${port}，SNI ${sni}）。"
  return 0
}

# 一次性创建多个协议：node_add_many "<csv|all>" [起始端口递增由各协议默认端口决定]
node_add_many() {
  local list proto rc=0
  if ! list="$(parse_protocols "${1:-all}")"; then
    return 1
  fi
  if [ -z "${list}" ]; then
    print_warn "没有选中任何协议。"
    return 0
  fi
  while IFS= read -r proto; do
    [ -n "${proto}" ] || continue
    node_add "${proto}" || rc=1
  done <<<"${list}"
  return "${rc}"
}

# 交互式新增（菜单用）：逐个问端口，回车用默认值。
node_add_interactive() {
  local proto port id label def
  print_title "新增协议"
  while IFS="$(printf '\t')" read -r id label def; do
    printf '  %-14s %-32s 默认端口 %s\n' "${id}" "${label}" "${def}"
  done < <(proto_table)
  echo
  local raw list
  ask_default "输入协议（可多个，逗号分隔；all=全部）" "all" raw
  if ! list="$(parse_protocols "${raw}")"; then
    return 1
  fi
  if [ -z "${list}" ]; then
    print_warn "没有选中任何协议。"
    return 0
  fi
  while IFS= read -r proto; do
    [ -n "${proto}" ] || continue
    ask_default "  ${proto} 端口" "$(node_want_port "${proto}")" port
    node_add "${proto}" "${port}" || return 1
  done <<<"${list}"
  print_ok "配置写盘完成。"
  return 0
}

# ---------- CDN 回源 / Argo 隧道：由 ⑤ 回源 CDN、④ Argo 配置段自动生成节点 ----------

# 回源证书：上传了就用上传的（cert_install_text 会校验 PEM），否则自签。
cdn_cert_apply() {
  local sni="$1" cert key
  cert="$(get_setting "cdn_cert" "")"
  key="$(get_setting "cdn_key" "")"
  if [ -z "${cert}" ] && [ -z "${key}" ]; then
    cert_ensure "${sni}"
    return $?
  fi
  if [ -z "${cert}" ] || [ -z "${key}" ]; then
    print_err "上传证书必须同时提供证书与私钥（--cdn-cert / --cdn-key）。"
    return 1
  fi
  [ -f "${cert}" ] || { print_err "找不到证书文件：${cert}"; return 1; }
  [ -f "${key}" ] || { print_err "找不到私钥文件：${key}"; return 1; }
  cert_install_text "${sni}" "${cert}" "${key}"
}

# CDN 回源节点：端口 cdn_origin_port（默认 24444），SNI cdn_origin_host，传输 ws|xhttp。
cdn_node_sync() {
  local port host transport
  port="$(manager_env_or_setting "cdn_origin_port" "${DEFAULT_CDN_ORIGIN_PORT}")"
  host="$(manager_env_or_setting "cdn_origin_host" "")"
  transport="$(manager_env_or_setting "cdn_transport" "")"
  [ -n "${transport}" ] || transport="$(proto_default_transport "${CDN_PROTOCOL}")"
  case "${transport}" in
  ws | xhttp | both) ;;
  *)
    print_err "CDN 回源传输只支持 ws / xhttp / both（当前：${transport}）。"
    return 1
    ;;
  esac
  set_setting "transport_$(node_env_key "${CDN_PROTOCOL}")" "${transport}"
  node_add "${CDN_PROTOCOL}" "${port}" || return 1
  if [ -n "${host}" ]; then
    node_update_field "${CDN_PROTOCOL}" sni "${host}"
    cdn_cert_apply "${host}" || return 1
  fi
  return 0
}

# Argo 隧道节点：只有配置了 argo_mode 才创建；传输 ws|xhttp。
argo_node_sync() {
  local mode transport
  mode="$(manager_env_or_setting "argo_mode" "")"
  [ -n "${mode}" ] || return 0
  transport="$(manager_env_or_setting "argo_transport" "")"
  [ -n "${transport}" ] || transport="$(proto_default_transport "${ARGO_PROTOCOL}")"
  case "${transport}" in
  ws | xhttp | both) ;;
  *)
    print_err "Argo 传输只支持 ws / xhttp / both（当前：${transport}）。"
    return 1
    ;;
  esac
  set_setting "transport_$(node_env_key "${ARGO_PROTOCOL}")" "${transport}"
  node_add "${ARGO_PROTOCOL}" || return 1
  return 0
}

# 全局配置生效：BBR / 调试日志。
apply_global_tuning() {
  local tune dbg
  tune="$(manager_env_or_setting "net_tune" "1")"
  case "${tune}" in
  1 | true | yes | on) tune_enable_bbr || print_warn "开启 BBR 失败（内核可能不支持）。" ;;
  esac
  dbg="$(manager_env_or_setting "debug_flag" "0")"
  case "${dbg}" in
  1 | true | yes | on) set_setting "log_level" "debug" ;;
  esac
  return 0
}
