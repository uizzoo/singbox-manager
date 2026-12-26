#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

print_info() { printf '%s[信息]%s %s\n' "${COLOR_BLUE}" "${COLOR_RESET}" "$*"; }
print_ok() { printf '%s[完成]%s %s\n' "${COLOR_GREEN}" "${COLOR_RESET}" "$*"; }
print_warn() { printf '%s[注意]%s %s\n' "${COLOR_YELLOW}" "${COLOR_RESET}" "$*" >&2; }
print_err() { printf '%s[错误]%s %s\n' "${COLOR_RED}" "${COLOR_RESET}" "$*" >&2; }
print_dim() { printf '%s%s%s\n' "${COLOR_DIM}" "$*" "${COLOR_RESET}"; }

die() {
  print_err "$*"
  exit 1
}

fatal() {
  die "$@"
}

print_hr() {
  printf '%s\n' "------------------------------------------------------------"
}

print_kv() {
  local k="$1" v="$2"
  printf '  %-14s %s\n' "${k}" "${v}"
}

print_title() {
  printf '\n%s== %s ==%s\n' "${COLOR_GREEN}" "$*" "${COLOR_RESET}"
}

# 从 /dev/tty 读，兼容 curl|bash（stdin 是脚本正文）与本地直跑两种方式。
mmb_read_line() {
  local prompt="$1" __var="$2" __line=""
  # 局部变量不能叫 __value：调用方 ask_default/ask 也用这个名字，
  # 同名 local 会把 printf -v 的赋值关在本函数里，读到的输入永远传不出去
  # （表现：菜单里输入任何数字都被忽略，一律走默认值）。
  if [ "${MMB_STDIN:-0}" = "1" ]; then
    IFS= read -r __line || true
  elif [ -r /dev/tty ]; then
    IFS= read -r -p "${prompt}" __line < /dev/tty || true
  elif [ -t 0 ]; then
    IFS= read -r -p "${prompt}" __line || true
  else
    IFS= read -r __line || true
  fi
  printf -v "${__var}" '%s' "${__line}"
}

# ask <提示> <变量名>：必填，空输入重问。
ask() {
  local prompt="$1" __var="$2" __value=""
  while :; do
    mmb_read_line "${prompt}" __value
    [ -n "${__value}" ] && break
    print_warn "不能为空，请重新输入。"
  done
  printf -v "${__var}" '%s' "${__value}"
}

# ask_default <提示> <默认值> <变量名>：回车取默认值。
ask_default() {
  local prompt="$1" def="$2" __var="$3" __value=""
  mmb_read_line "${prompt} [${def}]: " __value
  [ -n "${__value}" ] || __value="${def}"
  printf -v "${__var}" '%s' "${__value}"
}

# ask_optional <提示> <变量名>：允许留空（用于回源域名等可选项）。
ask_optional() {
  local prompt="$1" __var="$2" __value=""
  mmb_read_line "${prompt}" __value
  printf -v "${__var}" '%s' "${__value}"
}

# confirm <提示> [默认 y|n]
confirm() {
  local prompt="$1" def="${2:-n}" hint="[y/N]" answer=""
  [ "${def}" = "y" ] && hint="[Y/n]"
  mmb_read_line "${prompt} ${hint}: " answer
  answer="${answer,,}"
  [ -n "${answer}" ] || answer="${def}"
  case "${answer}" in
  y | yes | 是) return 0 ;;
  *) return 1 ;;
  esac
}

pause_menu() {
  local _
  mmb_read_line "按回车继续..." _
}

# 数字校验：is_uint <值> [最小值] [最大值]
is_uint() {
  local v="$1" min="${2:-0}" max="${3:-4294967295}"
  [[ "${v}" =~ ^[0-9]+$ ]] || return 1
  [ "${v}" -ge "${min}" ] && [ "${v}" -le "${max}" ]
}

is_port() {
  is_uint "$1" 1 65535
}

# 把 "a b" 这类空白分隔的列表渲染成带序号的菜单。
print_numbered() {
  local i=0 item
  for item in "$@"; do
    i=$((i + 1))
    printf '  %2d) %s\n' "${i}" "${item}"
  done
}
