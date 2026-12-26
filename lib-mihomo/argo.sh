#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# Cloudflare Argo 隧道：把 vless-argo（回环监听）挂到 trycloudflare 或自有域名。
# 两种模式：
#   token  —— 命名隧道，域名在 CF 面板里绑定，服务由 cloudflared 常驻；
#   quick  —— 临时隧道，域名每次随机，重启后会变（仅测试/临时用）。

argo_port() {
  local p
  p="$(node_field "vless-argo" port)"
  [ -n "${p}" ] || p="$(proto_default_port "vless-argo")"
  printf '%s' "${p}"
}

argo_installed() {
  [ -x "${CLOUDFLARED_BIN}" ] || command -v cloudflared >/dev/null 2>&1
}

argo_bin() {
  if [ -x "${CLOUDFLARED_BIN}" ]; then
    printf '%s' "${CLOUDFLARED_BIN}"
  else
    command -v cloudflared 2>/dev/null || return 1
  fi
}

argo_mode() { manager_env_or_setting "argo_mode" "token"; }
argo_token() {
  # 从面板复制来的 token 常带首尾空白或换行，写进 systemd 的 ExecStart 会直接起不来。
  local t
  t="$(manager_env_or_setting "argo_token" "")"
  printf '%s' "${t//[[:space:]]/}"
}

argo_protocol() { manager_env_or_setting "argo_protocol" ""; }
argo_domain_setting() { manager_env_or_setting "argo_domain" ""; }

# token 只经 0600 环境文件交给 cloudflared（TUNNEL_TOKEN），不进 argv
# （ps 可见），也不写进 0644 的 systemd unit / 0755 的 OpenRC 脚本。
argo_env_file() { printf '%s/argo.env' "${BASE_DIR}"; }

# Cloudflare tunnel token 为 base64/JWT 形态；只接受其字符集，
# 空格/换行/引号/$/;/` 等一律拒绝，防 unit/env 文件注入与参数拆分。
argo_token_valid() {
  [[ "${1:-}" =~ ^[A-Za-z0-9._~+/=-]+$ ]]
}

argo_protocol_valid() {
  case "${1:-}" in
  "" | auto | http2 | quic) return 0 ;;
  *) return 1 ;;
  esac
}

# 写/删 argo.env（0600，原子替换）。quick 模式删掉旧 token 文件。
argo_write_env_file() {
  local mode="$1" token="${2:-}" env_file tmp
  env_file="$(argo_env_file)"
  if [ "${mode}" != "token" ]; then
    rm -f -- "${env_file}"
    return 0
  fi
  mkdir -p "${BASE_DIR}" || return 1
  chmod 700 "${BASE_DIR}" 2>/dev/null || true
  if [ -L "${env_file}" ]; then
    rm -f -- "${env_file}" || return 1
  fi
  tmp="$(mktemp "${BASE_DIR}/.argo-env.XXXXXX")" || return 1
  printf 'TUNNEL_TOKEN=%s\n' "${token}" >"${tmp}"
  chmod 600 "${tmp}"
  mv -f -- "${tmp}" "${env_file}"
  chmod 600 "${env_file}"
  return 0
}

# 命名隧道的成功标志是日志里的 Registered tunnel connection；
# quick 模式没有这一行，所以只在 token 模式用它判断。
argo_tunnel_registered() {
  local log="${LOG_DIR}/argo.log"
  [ -f "${log}" ] || return 1
  tail -n 120 "${log}" 2>/dev/null | grep -q "Registered tunnel connection"
}

argo_status() {
  settings_init
  print_title "Argo 隧道"
  if argo_installed; then
    local ver abin
    abin="$(argo_bin)"
    ver="$("${abin}" --version 2>/dev/null | head -n1 || true)"
    print_kv "cloudflared" "${abin} ${ver}"
  else
    print_kv "cloudflared" "未安装（mmb argo install）"
  fi
  print_kv "模式" "$(argo_mode)"
  if [ "$(argo_mode)" = "token" ]; then
    print_kv "令牌" "$(mask_secret "$(argo_token)" 6)"
  fi
  local dom proto
  dom="$(argo_domain_setting)"
  proto="$(argo_protocol)"
  print_kv "域名" "${dom:-未设置}"
  print_kv "连接协议" "${proto:-auto（cloudflared 自选 quic / http2）}"
  print_kv "本地端口" "$(argo_port)"
  print_kv "服务" "$(argo_service_status_text)"
  if [ "$(argo_mode)" = "token" ]; then
    if argo_tunnel_registered; then
      print_kv "隧道" "已注册（Cloudflare 边缘已建立连接）"
    else
      print_kv "隧道" "未注册"
    fi
  fi
  printf '\n'
  if [ "$(argo_service_status_text)" != "运行中" ]; then
    print_dim "服务没在跑，最近日志："
    argo_logs 15 || true
  elif [ "$(argo_mode)" = "token" ] && ! argo_tunnel_registered; then
    print_warn "服务在跑，但日志里没有 Registered tunnel connection：token 可能不对，或隧道没在 CF 面板绑定 public hostname。"
    print_dim "最近日志："
    argo_logs 15 || true
  fi
  return 0
}
argo_configure() {
  local mode token domain
  settings_init
  print_title "配置 Argo 隧道"
  echo "  1) 命名隧道（token，域名固定，推荐）"
  echo "  2) 临时隧道（quick，域名随机，重启即变）"
  echo "  3) 关闭 Argo"
  local choice
  ask_default "选择" "1" choice
  case "${choice}" in
  1)
    mode="token"
    ask_optional "粘贴 tunnel token（留空表示稍后填写）: " token
    ask_optional "对外域名（可选，用于生成分享链接）: " domain
    ;;
  2)
    mode="quick"
    token=""
    domain=""
    ;;
  3)
    set_setting "argo_enabled" "0"
    argo_stop >/dev/null 2>&1 || true
    print_ok "已关闭 Argo。"
    return 0
    ;;
  *)
    print_err "无效选择。"
    return 1
    ;;
  esac
  token="${token//[[:space:]]/}"
  if [ -n "${token}" ] && ! argo_token_valid "${token}"; then
    print_err "tunnel token 含不合法字符（只允许字母数字与 . _ ~ + / = -），未保存。"
    return 1
  fi
  settings_apply_overrides "argo_mode=${mode}" "argo_token=${token}" "argo_domain=${domain}" "argo_enabled=1"
  print_ok "已保存。"
  if [ "${mode}" = "token" ] && [ -z "${token}" ]; then
    print_warn "还没填 token：补好再执行 mmb argo configure 或 mmb add --argo-mode token --argo-token ..."
    return 0
  fi
  if ! argo_installed; then
    print_info "cloudflared 未安装，正在安装..."
    if ! argo_install_binary; then
      print_warn "cloudflared 安装失败，稍后执行 mmb argo install。"
      return 1
    fi
  fi
  argo_start || return 1
  printf '\n'
  argo_status
  return 0
}

argo_write_service() {
  local mode exec_args proto token port init_kind env_line openrc_env
  mode="$(argo_mode)"
  if ! argo_installed; then
    print_err "cloudflared 未安装，先执行安装。"
    return 1
  fi
  proto="$(argo_protocol)"
  if ! argo_protocol_valid "${proto}"; then
    print_err "Argo 连接协议不合法：${proto}（只允许 auto/http2/quic）。"
    return 1
  fi
  init_kind="$(service_init_kind)"
  case "${init_kind}" in
  systemd | openrc) ;;
  *)
    print_err "未识别 init 系统。"
    return 1
    ;;
  esac
  token=""
  case "${mode}" in
  quick)
    port="$(argo_port)"
    if ! [[ "${port}" =~ ^[0-9]+$ ]] || [ "${port}" -lt 1 ] || [ "${port}" -gt 65535 ]; then
      print_err "Argo 本地端口不合法：${port}"
      return 1
    fi
    exec_args="--no-autoupdate --url http://127.0.0.1:${port}"
    ;;
  token)
    token="$(argo_token)"
    if [ -z "${token}" ]; then
      print_err "token 模式需要先填写 tunnel token。"
      return 1
    fi
    if ! argo_token_valid "${token}"; then
      print_err "tunnel token 含不合法字符（只允许字母数字与 . _ ~ + / = -），已拒绝写入服务。"
      return 1
    fi
    # 不带 --token：cloudflared 从 TUNNEL_TOKEN 环境变量读取（见 argo.env）。
    exec_args="--no-autoupdate tunnel run"
    ;;
  *)
    print_err "未知的 Argo 模式：${mode}"
    return 1
    ;;
  esac
  if [ -n "${proto}" ] && [ "${proto}" != "auto" ]; then
    exec_args="${exec_args} --protocol ${proto}"
  fi
  # 先落 0600 环境文件（quick 模式则删除旧文件），unit/init 脚本里不含 token。
  argo_write_env_file "${mode}" "${token}" || return 1
  case "${init_kind}" in
  systemd)
    env_line=""
    if [ "${mode}" = "token" ]; then
      env_line="EnvironmentFile=$(argo_env_file)"
    else
      exec_args="${exec_args} --logfile ${LOG_DIR}/argo.log"
    fi
    cat >"${SYSTEMD_ARGO_SERVICE_FILE}" <<EOF
[Unit]
Description=Cloudflare Argo tunnel for ${PROJECT_NAME}
After=network-online.target ${SERVICE_NAME}.service
Wants=network-online.target

[Service]
Type=simple
${env_line}
ExecStart=$(argo_bin) ${exec_args}
Restart=always
RestartSec=5
LimitNOFILE=65536
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
    # unit 内已无 token，0644 可保留；token 只在 0600 的 argo.env。
    chmod 644 "${SYSTEMD_ARGO_SERVICE_FILE}"
    systemctl daemon-reload
    systemctl enable "${ARGO_SERVICE_NAME}" >/dev/null 2>&1 || true
    ;;
  openrc)
    openrc_env=""
    if [ "${mode}" = "token" ]; then
      # 只解析 TUNNEL_TOKEN= 行并 export，不 source 环境文件（防文件内容执行）。
      openrc_env="TUNNEL_TOKEN=\"\$(sed -n 's/^TUNNEL_TOKEN=//p' \"$(argo_env_file)\" | head -n 1)\"
export TUNNEL_TOKEN"
    else
      exec_args="${exec_args} --logfile ${LOG_DIR}/argo.log"
    fi
    cat >"/etc/init.d/${ARGO_SERVICE_NAME}" <<EOF
#!/sbin/openrc-run
name="Cloudflare Argo tunnel"
command="$(argo_bin)"
command_args="${exec_args}"
command_background=true
pidfile="${RUNTIME_DIR}/argo.pid"
output_log="${LOG_DIR}/argo.log"
error_log="${LOG_DIR}/argo.log"
${openrc_env}
depend() { need net; }
EOF
    chmod 755 "/etc/init.d/${ARGO_SERVICE_NAME}"
    rc-update add "${ARGO_SERVICE_NAME}" default >/dev/null 2>&1 || true
    ;;
  esac
  print_ok "Argo 服务已写入。"
  return 0
}

argo_start() {
  if ! argo_installed; then
    print_info "cloudflared 未安装，正在安装..."
    argo_install_binary || return 1
  fi
  if [ "$(argo_mode)" = "token" ] && [ -z "$(argo_token)" ]; then
    print_err "token 模式缺少 token。"
    return 1
  fi
  argo_write_service || return 1
  case "$(service_init_kind)" in
  systemd) systemctl restart "${ARGO_SERVICE_NAME}" ;;
  openrc) rc-service "${ARGO_SERVICE_NAME}" restart ;;
  *) return 1 ;;
  esac
  sleep 3
  if [ "$(argo_mode)" = "quick" ]; then
    if argo_wait_quick_domain; then
      print_ok "临时隧道域名：$(argo_domain_setting)"
    else
      print_warn "还没抓到隧道域名，等 10 秒后执行 mmb link 会自动重试。"
    fi
  elif [ "$(argo_mode)" = "token" ]; then
    # 命名隧道：等 cloudflared 在边缘注册成功，日志里会出现 Registered tunnel connection。
    local i
    for i in 1 2 3 4 5; do
      argo_tunnel_registered && break
      sleep 2
    done
    if argo_tunnel_registered; then
      print_ok "隧道已连接（Registered tunnel connection）。"
      if [ -z "$(argo_domain_setting)" ]; then
        print_warn "别忘了在 Cloudflare 面板给这条隧道绑定 public hostname，再用 --argo-domain 填上对外域名。"
      fi
    else
      print_warn "隧道还没连上：mmb argo logs 看错误（常见：token 不对、隧道没绑定 public hostname、本机出不了 7844/QUIC）。"
    fi
  fi
  argo_service_status_text
  return 0
}

# quick 模式的域名只能从 cloudflared 日志里拿：隧道起来后要等它打印 trycloudflare URL，
# 这里轮询最多约 15 秒，拿到就写进 settings（链接生成直接复用）。
argo_wait_quick_domain() {
  [ "$(argo_mode)" = "quick" ] || return 0
  [ -n "$(argo_domain_setting)" ] && return 0
  # 隧道没在跑就不必等：日志里不会冒出新的域名，只抓一次现有日志。
  case "$(argo_service_status_text)" in
  运行中) ;;
  *) argo_capture_quick_domain >/dev/null 2>&1 && return 0; return 1 ;;
  esac
  local i
  for i in 1 2 3 4 5; do
    if argo_capture_quick_domain >/dev/null 2>&1; then
      return 0
    fi
    sleep 2
  done
  return 1
}

argo_stop() {
  case "$(service_init_kind)" in
  systemd) systemctl stop "${ARGO_SERVICE_NAME}" 2>/dev/null || true ;;
  openrc) rc-service "${ARGO_SERVICE_NAME}" stop 2>/dev/null || true ;;
  esac
  return 0
}

argo_service_status_text() {
  case "$(service_init_kind)" in
  systemd)
    if systemctl is-active --quiet "${ARGO_SERVICE_NAME}" 2>/dev/null; then
      printf '运行中'
    else
      printf '未运行'
    fi
    ;;
  openrc)
    if rc-service "${ARGO_SERVICE_NAME}" status >/dev/null 2>&1; then printf '运行中'; else printf '未运行'; fi
    ;;
  *) printf '未知' ;;
  esac
}

argo_logs() {
  local lines="${1:-40}"
  case "$(service_init_kind)" in
  systemd) journalctl -u "${ARGO_SERVICE_NAME}" -n "${lines}" --no-pager 2>/dev/null || true ;;
  *) tail -n "${lines}" "${LOG_DIR}/argo.log" 2>/dev/null || true ;;
  esac
}

# quick 模式从日志里抓 trycloudflare 域名并写进 settings，供链接生成使用。
argo_capture_quick_domain() {
  local domain
  domain="$(argo_logs 200 | grep -Eo 'https://[a-z0-9-]+\.trycloudflare\.com' | tail -n1 | sed 's#https://##')"
  if [ -n "${domain}" ]; then
    set_setting "argo_domain" "${domain}"
    print_ok "临时隧道域名：${domain}"
    return 0
  fi
  print_warn "还没抓到隧道域名，等 10 秒后再执行「查看 Argo」重试。"
  return 1
}

argo_service_uninstall_quiet() {
  # 与主卸载同款守卫：服务名/文件路径非默认布局时不按名停服务、不删文件。
  if [[ "${ARGO_SERVICE_NAME}" != 'mihomo-manager-argo' ]] ||
    ! uninstall_path_guard "${SYSTEMD_ARGO_SERVICE_FILE}" '/etc/systemd/system/mihomo-manager-argo.service' ||
    ! uninstall_path_guard "/etc/init.d/${ARGO_SERVICE_NAME}" '/etc/init.d/mihomo-manager-argo'; then
    print_warn "Argo 服务路径非默认布局，跳过自动移除（请手动检查）。"
    return 1
  fi
  case "$(service_init_kind)" in
  systemd)
    systemctl stop "${ARGO_SERVICE_NAME}" >/dev/null 2>&1 || true
    systemctl disable "${ARGO_SERVICE_NAME}" >/dev/null 2>&1 || true
    rm -f -- "${SYSTEMD_ARGO_SERVICE_FILE}"
    systemctl daemon-reload >/dev/null 2>&1 || true
    ;;
  openrc)
    rc-service "${ARGO_SERVICE_NAME}" stop >/dev/null 2>&1 || true
    rc-update del "${ARGO_SERVICE_NAME}" default >/dev/null 2>&1 || true
    rm -f -- "/etc/init.d/${ARGO_SERVICE_NAME}"
    ;;
  esac
  # token 环境文件一并删除（仅默认 BASE_DIR 下，避免按任意路径删文件）。
  if uninstall_path_guard "${BASE_DIR}" '/usr/local/etc/mihomo-manager'; then
    rm -f -- "$(argo_env_file)"
  fi
  return 0
}

argo_install_binary() {
  local arch out url digest
  if argo_installed; then
    print_ok "cloudflared 已安装：$(argo_bin)"
    return 0
  fi
  arch="$(arch_name)"
  case "${arch}" in
  amd64) out="cloudflared-linux-amd64" ;;
  arm64) out="cloudflared-linux-arm64" ;;
  arm) out="cloudflared-linux-arm" ;;
  *)
    print_err "cloudflared 没有 ${arch} 的预编译包。"
    return 1
    ;;
  esac
  url="https://github.com/cloudflare/cloudflared/releases/latest/download/${out}"
  print_info "下载 cloudflared（${arch}）..."
  if ! curl -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --max-time 180 \
    -o "${CLOUDFLARED_BIN}.tmp" "${url}"; then
    print_err "下载失败：${url}"
    return 1
  fi
  chmod 755 "${CLOUDFLARED_BIN}.tmp"
  mv "${CLOUDFLARED_BIN}.tmp" "${CLOUDFLARED_BIN}"
  print_ok "cloudflared 已安装：${CLOUDFLARED_BIN}"
  return 0
}
