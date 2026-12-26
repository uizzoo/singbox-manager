#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

TUNE_SYSCTL_FILE="/etc/sysctl.d/99-mihomo-manager.conf"

tune_bbr_enabled() {
  [ "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || printf '')" = "bbr" ]
}

tune_enable_bbr() {
  if tune_bbr_enabled; then
    print_ok "BBR 已启用。"
    return 0
  fi
  if ! grep -q '^tcp_bbr' /proc/modules 2>/dev/null && modprobe tcp_bbr 2>/dev/null; then
    :
  fi
  cat >"${TUNE_SYSCTL_FILE}" <<'SYSCTL'
# mihomo-manager：网络栈调优（BBR + 大缓冲）
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.tcp_rmem = 4096 87380 16777216
net.ipv4.tcp_wmem = 4096 65536 16777216
net.ipv4.tcp_fastopen = 3
net.ipv4.ip_local_port_range = 10240 65000
SYSCTL
  chmod 644 "${TUNE_SYSCTL_FILE}"
  sysctl -p "${TUNE_SYSCTL_FILE}" >/dev/null 2>&1 || print_warn "部分 sysctl 参数写入失败（内核不支持的项会被忽略）。"
  tune_bbr_enabled && print_ok "已启用 BBR。" || print_warn "BBR 未生效（内核可能不支持）。"
}

# Go 运行时参数：低配机压 GC，避免 RSS 冲高被 OOM。
tune_go_env() {
  local gc limit
  gc="$(manager_env_or_setting "go_gc" "100")"
  limit="$(manager_env_or_setting "mem_limit_mb" "0")"
  printf 'GOGC=%s' "${gc}"
  if [ "${limit}" -gt 0 ] 2>/dev/null; then
    printf ' GOMEMLIMIT=%sMiB' "${limit}"
  fi
}

tune_memory_high() {
  local mb
  mb="$(manager_env_or_setting "mem_high_mb" "0")"
  [ "${mb}" -gt 0 ] 2>/dev/null && printf '%sM' "${mb}" || true
}

tune_status() {
  print_kv "TCP 拥塞控制" "$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || printf '-')"
  print_kv "默认 qdisc" "$(sysctl -n net.core.default_qdisc 2>/dev/null || printf '-')"
  print_kv "Go 环境" "$(tune_go_env)"
  local high
  high="$(tune_memory_high)"
  print_kv "MemoryHigh" "${high:--}"
  local sw
  sw="$(swapon --show --noheadings 2>/dev/null | awk '{s += $3} END {printf "%d", s}')"
  print_kv "swap 大小" "${sw:-0} MB"
}
