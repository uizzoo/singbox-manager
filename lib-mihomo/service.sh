#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# 服务管理：systemd（Debian/Ubuntu/CentOS）与 OpenRC（Alpine）双支持。
# mihomo 的 CLI 是 -d <目录> -f <配置>，与 sing-box 的 -c 不同。

service_init_kind() {
  if [ -n "${MMB_SERVICE_KIND:-}" ]; then
    printf '%s' "${MMB_SERVICE_KIND}"
    return 0
  fi
  if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    printf 'systemd'
  elif command -v rc-service >/dev/null 2>&1; then
    printf 'openrc'
  else
    printf 'unknown'
  fi
}

service_is_active() {
  case "$(service_init_kind)" in
  systemd) systemctl is-active --quiet "${SERVICE_NAME}" ;;
  openrc) rc-service "${SERVICE_NAME}" status >/dev/null 2>&1 ;;
  *) return 1 ;;
  esac
}

service_status_text() {
  case "$(service_init_kind)" in
  systemd)
    if service_is_active; then
      printf '运行中（systemd，%s）' "$(systemctl show -p ActiveState --value "${SERVICE_NAME}" 2>/dev/null || printf active)"
    else
      printf '未运行（systemd）'
    fi
    ;;
  openrc)
    if service_is_active; then printf '运行中（OpenRC）'; else printf '未运行（OpenRC）'; fi
    ;;
  *) printf '未知 init（请手动运行 %s）' "${MIHOMO_BIN}" ;;
  esac
}

service_write_systemd() {
  local unit="/etc/systemd/system/${SERVICE_NAME}.service"
  cat >"${unit}" <<EOF
[Unit]
Description=Mihomo proxy node (${PROJECT_NAME})
Documentation=https://github.com/MetaCubeX/mihomo
After=network-online.target nss-lookup.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=${BASE_DIR}
ExecStart=${MIHOMO_BIN} -d ${BASE_DIR} -f ${CONFIG_FILE}
ExecReload=/bin/kill -HUP \$MAINPID
Restart=always
RestartSec=3
LimitNOFILE=1048576
Environment=GOGC=50
Environment=GOMEMLIMIT=128MiB
MemoryHigh=160M
LogRateLimitIntervalSec=0

[Install]
WantedBy=multi-user.target
EOF
  chmod 644 "${unit}"
  systemctl daemon-reload
  systemctl enable "${SERVICE_NAME}" >/dev/null 2>&1 || true
  print_ok "systemd 单元已写入 ${unit}"
}

service_write_openrc() {
  cat >"${OPENRC_SERVICE_FILE}" <<EOF
#!/sbin/openrc-run
name="${PROJECT_NAME}"
description="Mihomo proxy node"
command="${MIHOMO_BIN}"
command_args="-d ${BASE_DIR} -f ${CONFIG_FILE}"
command_background=true
pidfile="${PID_FILE}"
output_log="${LOG_FILE}"
error_log="${LOG_FILE}"
export GOGC=50
export GOMEMLIMIT=128MiB
depend() {
  need net
  after firewall
}
EOF
  chmod 755 "${OPENRC_SERVICE_FILE}"
  rc-update add "${SERVICE_NAME}" default >/dev/null 2>&1 || true
  print_ok "OpenRC 服务已写入 ${OPENRC_SERVICE_FILE}"
}

service_install() {
  storage_init
  settings_init
  if [ ! -x "${MIHOMO_BIN}" ]; then
    print_err "内核 ${MIHOMO_BIN} 不存在，先安装内核。"
    return 1
  fi
  if [ ! -s "${CONFIG_FILE}" ]; then
    render_config || return 1
  fi
  case "$(service_init_kind)" in
  systemd) service_write_systemd ;;
  openrc) service_write_openrc ;;
  *)
    print_warn "未识别 init 系统，已跳过服务注册；配置在 ${CONFIG_FILE}。"
    return 1
    ;;
  esac
  return 0
}

service_start() {
  case "$(service_init_kind)" in
  systemd) systemctl start "${SERVICE_NAME}" ;;
  openrc) rc-service "${SERVICE_NAME}" start ;;
  *) print_err "未识别 init 系统。"; return 1 ;;
  esac
}

service_stop() {
  case "$(service_init_kind)" in
  systemd) systemctl stop "${SERVICE_NAME}" ;;
  openrc) rc-service "${SERVICE_NAME}" stop ;;
  *) print_err "未识别 init 系统。"; return 1 ;;
  esac
}

service_restart() {
  if [ "$(service_init_kind)" = "unknown" ]; then
    print_warn "未识别 init 系统，请手动重启内核。"
    return 0
  fi
  if ! service_install >/dev/null 2>&1; then
    print_err "服务注册失败，无法重启。"
    return 1
  fi
  case "$(service_init_kind)" in
  systemd) systemctl restart "${SERVICE_NAME}" ;;
  openrc) rc-service "${SERVICE_NAME}" restart ;;
  esac
  sleep 1
  if service_is_active; then
    return 0
  fi
  print_err "服务启动失败，最近日志："
  service_logs 20 || true
  return 1
}

service_logs() {
  local lines="${1:-40}"
  case "$(service_init_kind)" in
  systemd) journalctl -u "${SERVICE_NAME}" -n "${lines}" --no-pager ;;
  openrc)
    if [ -s "${LOG_FILE}" ]; then
      tail -n "${lines}" "${LOG_FILE}"
    else
      print_warn "日志文件为空：${LOG_FILE}"
    fi
    ;;
  *) print_err "未识别 init 系统。"; return 1 ;;
  esac
}

service_enable() {
  case "$(service_init_kind)" in
  systemd) systemctl enable "${SERVICE_NAME}" ;;
  openrc) rc-update add "${SERVICE_NAME}" default ;;
  *) return 1 ;;
  esac
}

service_disable() {
  case "$(service_init_kind)" in
  systemd) systemctl disable "${SERVICE_NAME}" ;;
  openrc) rc-update del "${SERVICE_NAME}" default ;;
  *) return 1 ;;
  esac
}

service_uninstall() {
  # 与主卸载同款守卫：非默认服务名/路径不按名停服务、不删文件。
  if [[ "${SERVICE_NAME}" != 'mihomo-manager' ]] ||
    ! uninstall_path_guard "${SYSTEMD_SERVICE_FILE}" '/etc/systemd/system/mihomo-manager.service' ||
    ! uninstall_path_guard "${OPENRC_SERVICE_FILE}" '/etc/init.d/mihomo-manager'; then
    print_err "服务路径非默认布局，拒绝自动移除（请手动检查）。"
    return 1
  fi
  if ! confirm "确认停止并移除 ${SERVICE_NAME} 服务（配置保留）？" n; then
    print_info "已取消。"
    return 0
  fi
  service_stop >/dev/null 2>&1 || true
  service_disable >/dev/null 2>&1 || true
  case "$(service_init_kind)" in
  systemd)
    rm -f -- "${SYSTEMD_SERVICE_FILE}"
    systemctl daemon-reload
    ;;
  openrc) rm -f -- "${OPENRC_SERVICE_FILE}" ;;
  esac
  argo_service_uninstall_quiet || true
  print_ok "服务已移除，配置与证书保留在 ${BASE_DIR}。"
  return 0
}
