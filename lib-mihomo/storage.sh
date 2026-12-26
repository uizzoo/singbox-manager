#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# 所有落盘状态都在 BASE_DIR 下，权限 700/600；JSON 写入一律 tmp+mv 原子替换。

# 卸载路径守卫（与 sing-box 套 lib/install.sh 的 uninstall_path_guard 同款）：
# 路径必须与预期默认布局逐字相等、为绝对路径且不是 /，任一路径分量不得是
# . / .. 或符号链接，已存在的分量必须 root 所有。BASE_DIR/LIB_DIR/服务名等
# 都可被环境变量覆盖，未守卫时 rm -rf "${BASE_DIR}" 可被指向任意目录。
uninstall_path_guard() {
  local path="$1" expected="$2" part="" component
  [[ "${path}" = "${expected}" && "${path}" = /* && "${path}" != / ]] || return 1
  local -a components=()
  IFS=/ read -r -a components <<<"${path}"
  for component in "${components[@]}"; do
    [[ -n "${component}" ]] || continue
    [[ "${component}" != . && "${component}" != .. ]] || return 1
    part="${part}/${component}"
    [[ ! -L "${part}" ]] || return 1
    if [[ -e "${part}" ]]; then
      [[ "$(stat -c %u "${part}" 2>/dev/null)" = 0 ]] || return 1
    fi
  done
  return 0
}
mmb_dirs() {
  mkdir -p "${BASE_DIR}" "${CERT_DIR}" "${LOG_DIR}" "${RUNTIME_DIR}" "${SUB_DIR}" "${BASE_DIR}/clients"
  chmod 700 "${BASE_DIR}" 2>/dev/null || true
  chmod 700 "${CERT_DIR}" 2>/dev/null || true
}

json_ensure() {
  local file="$1" def="${2:-{\}}"
  [ -s "${file}" ] && return 0
  mkdir -p "$(dirname "${file}")"
  printf '%s\n' "${def}" >"${file}"
  chmod 600 "${file}"
}

storage_init() {
  mmb_dirs
  json_ensure "${NODES_FILE}" '{}'
  json_ensure "${SECRETS_FILE}" '{}'
  json_ensure "${SETTING_FILE}" '{}'
}

json_valid() {
  jq -e . "$1" >/dev/null 2>&1
}

# json_write <file> <jq filter> [jq args...]
json_write() {
  local file="$1" filter="$2"
  shift 2
  local tmp err detail hint
  tmp="$(mktemp "$(dirname "${file}")/.mmb.XXXXXX")"
  err="$(mktemp "$(dirname "${file}")/.mmb-err.XXXXXX")"
  if ! jq "$@" "${filter}" "${file}" >"${tmp}" 2>"${err}"; then
    detail="$(head -n 1 "${err}" 2>/dev/null || true)"
    rm -f "${tmp}" "${err}"
    if ! command -v jq >/dev/null 2>&1; then
      # 最常见的情况：机器上根本没装 jq（Alpine / Debian 最小镜像默认没有）。
      # 报「jq 过滤器有误」会让人误以为是脚本 bug，这里直接说清缺什么、怎么装。
      if declare -F deps_install_hint >/dev/null 2>&1; then
        hint="$(deps_install_hint jq)"
      else
        hint="apk add --no-cache jq（Alpine）/ apt-get install -y jq（Debian）"
      fi
      print_err "缺少依赖：jq。安装：${hint}"
    else
      print_err "写入 $(basename "${file}") 失败：${detail:-jq 过滤器或参数有误}"
    fi
    return 1
  fi
  rm -f "${err}"
  chmod 600 "${tmp}"
  mv "${tmp}" "${file}"
}

# ---------- 节点（nodes.json / secrets.json，按协议 id 作 key） ----------

node_exists() {
  local proto="$1"
  [ -n "$(node_field "${proto}" "type")" ]
}

node_field() {
  local proto="$1" field="$2"
  jq -r --arg k "${proto}" --arg f "${field}" '.[$k][$f] // empty' "${NODES_FILE}" 2>/dev/null || true
}

secret_field() {
  local proto="$1" field="$2"
  jq -r --arg k "${proto}" --arg f "${field}" '.[$k][$f] // empty' "${SECRETS_FILE}" 2>/dev/null || true
}

node_keys() {
  jq -r 'keys[]' "${NODES_FILE}" 2>/dev/null || true
}

node_count() {
  jq -r 'length' "${NODES_FILE}" 2>/dev/null || printf '0'
}

# node_save <proto> <node-json> <secret-json>
node_save() {
  local proto="$1" node_json="$2" secret_json="$3"
  json_write "${NODES_FILE}" '.[$k] = $v' --arg k "${proto}" --argjson v "${node_json}"
  json_write "${SECRETS_FILE}" '.[$k] = $v' --arg k "${proto}" --argjson v "${secret_json}"
}

node_remove() {
  local proto="$1"
  json_write "${NODES_FILE}" 'del(.[$k])' --arg k "${proto}"
  json_write "${SECRETS_FILE}" 'del(.[$k])' --arg k "${proto}"
}

node_update_field() {
  local proto="$1" field="$2" value="$3"
  json_write "${NODES_FILE}" '.[$k][$f] = $v' --arg k "${proto}" --arg f "${field}" --arg v "${value}"
}

# ---------- 互斥锁 ----------

lock_acquire() {
  [ "${LOCK_HELD}" = "true" ] && return 0
  mkdir -p "$(dirname "${LOCK_FILE}")" 2>/dev/null || true
  if command -v flock >/dev/null 2>&1; then
    exec 200>"${LOCK_FILE}"
    if ! flock -w "${LOCK_TIMEOUT}" 200; then
      print_err "等待锁超时（${LOCK_TIMEOUT}s）：${LOCK_FILE}"
      return 1
    fi
    LOCK_FD=200
  else
    local waited=0
    while ! mkdir "${LOCK_DIR_FALLBACK}" 2>/dev/null; do
      sleep 1
      waited=$((waited + 1))
      if [ "${waited}" -ge "${LOCK_TIMEOUT}" ]; then
        print_err "等待锁超时（${LOCK_TIMEOUT}s）：${LOCK_DIR_FALLBACK}"
        return 1
      fi
    done
  fi
  LOCK_HELD=true
  return 0
}

lock_release() {
  [ "${LOCK_HELD}" = "true" ] || return 0
  if [ -n "${LOCK_FD}" ]; then
    flock -u "${LOCK_FD}" 2>/dev/null || true
    exec 200>&- 2>/dev/null || true
    LOCK_FD=""
  else
    rmdir "${LOCK_DIR_FALLBACK}" 2>/dev/null || true
  fi
  LOCK_HELD=false
  return 0
}

# 带锁执行：run_locked <函数> [参数...]
run_locked() {
  local fn="$1"
  shift
  lock_acquire || return 1
  local rc=0
  "${fn}" "$@" || rc=$?
  lock_release
  return "${rc}"
}
