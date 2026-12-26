#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

settings_init() {
  json_ensure "${SETTING_FILE}" '{}'
}

get_setting() {
  local key="$1" def="${2:-}" value
  value="$(jq -r --arg k "${key}" '.[$k] | if . == null then empty elif type == "string" then . else tostring end' "${SETTING_FILE}" 2>/dev/null || true)"
  [ -n "${value}" ] || value="${def}"
  printf '%s' "${value}"
}

set_setting() {
  local key="$1" value="$2"
  json_write "${SETTING_FILE}" '.[$k] = $v' --arg k "${key}" --arg v "${value}"
}

set_setting_num() {
  local key="$1" value="$2"
  json_write "${SETTING_FILE}" '.[$k] = ($v | tonumber)' --arg k "${key}" --arg v "${value}"
}

unset_setting() {
  local key="$1"
  json_write "${SETTING_FILE}" 'del(.[$k])' --arg k "${key}"
}

setting_has() {
  local key="$1"
  jq -e --arg k "${key}" 'has($k)' "${SETTING_FILE}" >/dev/null 2>&1
}

# 环境变量优先：先看 <原样 key>（如 sni=...），再看 MMB_<大写 key>（如 MMB_SNI=...）。
# 注意：函数内局部变量名不能叫 name/upper/v —— ${!x} 是间接展开，如果局部变量
# 恰好和 key 同名就会自引用（历史上 env_var name 恒返回字符串 "name"，
# 导致分享链接节点名变成 name-hy2）。
env_var() {
  local _key="$1" _upper _val
  _val="${!_key:-}"
  if [ -n "${_val}" ]; then
    printf '%s' "${_val}"
    return 0
  fi
  _upper="${MANAGER_ENV_PREFIX}_${_key^^}"
  _val="${!_upper:-}"
  [ -n "${_val}" ] || return 1
  printf '%s' "${_val}"
}

# manager_env_or_setting <key> [默认值]：用于一键安装时的覆盖，菜单里则读 settings.json。
manager_env_or_setting() {
  local key="$1" def="${2:-}" v
  if v="$(env_var "${key}")"; then
    printf '%s' "${v}"
    return 0
  fi
  get_setting "${key}" "${def}"
}

setting_int() {
  local key="$1" def="$2" v
  v="$(get_setting "${key}" "${def}")"
  is_uint "${v}" && printf '%s' "${v}" || printf '%s' "${def}"
}

# 一次性把 CLI/env 提供的覆盖值落进 settings.json（只写非空项）。
settings_apply_overrides() {
  local pair key value
  for pair in "$@"; do
    key="${pair%%=*}"
    value="${pair#*=}"
    [ -n "${value}" ] || continue
    set_setting "${key}" "${value}"
  done
}
