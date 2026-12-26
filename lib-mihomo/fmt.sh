#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

fmt_bytes() {
  local b="${1:-0}"
  if [ "${b}" -lt 1024 ]; then
    printf '%s B' "${b}"
  elif [ "${b}" -lt 1048576 ]; then
    printf '%d KB' $((b / 1024))
  elif [ "${b}" -lt 1073741824 ]; then
    printf '%d MB' $((b / 1048576))
  else
    printf '%d GB' $((b / 1073741824))
  fi
}

fmt_bool() {
  case "${1:-0}" in
  1 | on | yes | true) printf '是' ;;
  *) printf '否' ;;
  esac
}

fmt_dash() {
  [ -n "${1:-}" ] && printf '%s' "$1" || printf '-'
}

mask_secret() {
  local s="${1:-}"
  if [ "${#s}" -le 8 ]; then
    printf '********'
  else
    printf '%s...%s' "${s:0:4}" "${s: -4}"
  fi
}

# 百分比编码：只保留 RFC3986 unreserved，其余转 %XX。
# 用于分享链接的 fragment（节点名）与 query 参数值。
fmt_name() {
  # 链接末尾的 #名字 片段：中文等 UTF-8 原样保留（客户端会直接显示），
  # 只把会破坏 URI 的字节编码：控制字符、空格、#、%。
  local s="${1:-}" hb out="" i hex ch
  hb="$(printf '%s' "${s}" | od -An -v -tx1 | tr -d ' \n')"
  for ((i = 0; i < ${#hb}; i += 2)); do
    hex="${hb:i:2}"
    case "${hex}" in
    0[0-9a-f] | 1[0-9a-f] | 7f | 20 | 23 | 25)
      out+="%$(printf '%s' "${hex}" | tr '[:lower:]' '[:upper:]')"
      ;;
    *)
      printf -v ch '%b' "\\x${hex}"
      out+="${ch}"
      ;;
    esac
  done
  printf '%s' "${out}"
}

fmt_urlencode() {
  # 按字节做 UTF-8 百分号编码：多字节字符不能按「字符」取，否则中文会被编成 %4E2D 这种非法序列。
  local s="${1:-}" hb out="" i hex ch
  hb="$(printf '%s' "${s}" | od -An -v -tx1 | tr -d ' \n')"
  for ((i = 0; i < ${#hb}; i += 2)); do
    hex="${hb:i:2}"
    case "${hex}" in
    2d | 2e | 5f | 7e | 3[0-9] | 4[1-9a-f] | 5[0-9a] | 6[1-9a-f] | 7[0-9a])
      printf -v ch '%b' "\\x${hex}"
      out+="${ch}"
      ;;
    *) out+="%$(printf '%s' "${hex}" | tr '[:lower:]' '[:upper:]')" ;;
    esac
  done
  printf '%s' "${out}"
}

fmt_b64() {
  base64 | tr -d '\n'
}

# 生成 UUID v4（优先 /proc/sys/kernel/random/uuid，回退 openssl rand）。
uuid_gen() {
  if [ -r /proc/sys/kernel/random/uuid ]; then
    tr '[:upper:]' '[:lower:]' < /proc/sys/kernel/random/uuid
    return 0
  fi
  local h
  h="$(openssl rand -hex 16)"
  printf '%s-%s-4%s-a%s-%s\n' "${h:0:8}" "${h:8:4}" "${h:13:3}" "${h:17:3}" "${h:20:12}"
}

rand_password() {
  local len="${1:-16}"
  local raw
  raw="$(openssl rand -base64 48 | tr -d '/+=' | tr -d '\n')"
  printf '%s' "${raw:0:${len}}"
}

format_uptime() {
  local s="${1:-0}"
  printf '%dd %dh %dm' $((s / 86400)) $(((s % 86400) / 3600)) $(((s % 3600) / 60))
}
