#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

port_in_use() {
  local port="$1" hex
  if command -v ss >/dev/null 2>&1; then
    # TCP 与 UDP 都要检查：tuic/hy2 等 UDP 监听不会出现在 -t 里。
    ss -lntuH 2>/dev/null | awk '{ c = ($1 ~ /^(tcp|tcp6|udp|udp6)$/) ? 5 : 4; print $c }' | grep -qE "[:.]${port}$"
    return
  fi
  if command -v netstat >/dev/null 2>&1; then
    netstat -lntu 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$"
    return
  fi
  hex="$(printf '%04X' "$((10#$port))")"
  awk -v p="${hex}" 'NR>1 { split($2, a, ":"); if (toupper(a[2]) == p) { found = 1 } } END { exit(found ? 0 : 1) }' /proc/net/tcp /proc/net/tcp6 /proc/net/udp /proc/net/udp6 2>/dev/null
}

port_available() {
  ! port_in_use "$1"
}

port_owner() {
  local port="$1"
  if command -v ss >/dev/null 2>&1; then
    ss -lntupH 2>/dev/null | awk -v p="${port}" '{ c = ($1 ~ /^(tcp|tcp6|udp|udp6)$/) ? 5 : 4; if ($c ~ (":" p "$")) { print $(c+2); exit } }'
  fi
}

# 本机主路由出口 IPv4（不依赖外网）。
local_ipv4() {
  ip -4 route get 1.1.1.1 2>/dev/null | awk '{for (i = 1; i <= NF; i++) if ($i == "src") { print $(i + 1); exit }}'
}

public_ip_cache_file() {
  printf '%s/public-ip' "${RUNTIME_DIR}"
}

_public_ip_fetch() {
  local fam="$1" url out
  for url in "https://api64.ipify.org" "https://ifconfig.co/ip" "https://ipinfo.io/ip"; do
    if [ "${fam}" = "6" ]; then
      out="$(curl -6 -fsS --max-time 4 "${url}" 2>/dev/null || true)"
    else
      out="$(curl -4 -fsS --max-time 4 "${url}" 2>/dev/null || true)"
    fi
    out="${out//[[:space:]]/}"
    if [[ "${out}" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      printf '%s' "${out}"
      return 0
    fi
  done
  return 1
}

# public_ip4 [--refresh]
public_ip4() {
  local cache
  cache="$(public_ip_cache_file)"
  if [ "${1:-}" != "--refresh" ] && [ -s "${cache}" ]; then
    cat "${cache}"
    return 0
  fi
  local ip
  if ! ip="$(_public_ip_fetch 4)"; then
    return 1
  fi
  mkdir -p "${RUNTIME_DIR}" 2>/dev/null || true
  printf '%s' "${ip}" >"${cache}"
  printf '%s' "${ip}"
}

has_public_ipv4() {
  [ -n "${HAS_PUBLIC_IPV4}" ] && { [ "${HAS_PUBLIC_IPV4}" = "1" ]; return; }
  if [ -n "$(local_ipv4)" ]; then
    local ip
    ip="$(local_ipv4)"
    if ! printf '%s' "${ip}" | grep -qE '^(10\.|127\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)'; then
      HAS_PUBLIC_IPV4=1
      return 0
    fi
  fi
  if public_ip4 >/dev/null 2>&1; then
    HAS_PUBLIC_IPV4=1
    return 0
  fi
  HAS_PUBLIC_IPV4=0
  return 1
}

# 入口地址：分享链接里客户端实际要连的地址。默认用本机默认路由的源地址（入口 IP），
# 不再回落到公网探测——那拿到的是出口/NAT 后的地址，写进节点必然连不上。
# 优先级：settings.server_ip（--server-ip 显式指定）→ 本机入口 IP。
server_address() {
  local configured ip
  configured="$(get_setting "server_ip" "")"
  if [ -n "${configured}" ]; then
    printf '%s' "${configured}"
    return 0
  fi
  ip="$(local_ipv4)"
  if [ -z "${ip}" ]; then
    print_err "无法确定入口 IP：本机没有可用的 IPv4 地址。请用 --server-ip 指定客户端可访问的地址。"
    return 1
  fi
  if printf '%s' "${ip}" | grep -qE '^(10\.|127\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[01])\.)'; then
    print_warn "节点地址使用本机入口 IP ${ip}（内网）。若客户端在公网，请加 --server-ip 指定公网 IP/域名后重跑。"
  fi
  printf '%s' "${ip}"
}

resolve_host() {
  getent ahosts "$1" 2>/dev/null | awk 'NR==1 {print $1}'
}

os_id() {
  [ -r /etc/os-release ] || { printf 'unknown'; return 0; }
  # shellcheck disable=SC1091
  . /etc/os-release
  printf '%s' "${ID:-unknown}"
}

pkg_manager() {
  if command -v apt-get >/dev/null 2>&1; then
    printf 'apt'
  elif command -v apk >/dev/null 2>&1; then
    printf 'apk'
  elif command -v dnf >/dev/null 2>&1; then
    printf 'dnf'
  elif command -v yum >/dev/null 2>&1; then
    printf 'yum'
  else
    printf 'unknown'
  fi
}

arch_name() {
  local m
  m="$(uname -m)"
  case "${m}" in
  x86_64 | amd64) printf 'amd64' ;;
  aarch64 | arm64) printf 'arm64' ;;
  armv7l | armv7) printf 'armv7' ;;
  i386 | i686) printf '386' ;;
  *) printf '%s' "${m}" ;;
  esac
}
