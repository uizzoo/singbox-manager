#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

# Sub-Store 直报：把本机节点链接写成一个 local 订阅，客户端只需要订阅地址。
# 语义与 singbox-manager 的 SUBSTORE-MODE.md 保持一致：
#   GET  /api/sub/<name>  200 -> PATCH /api/sub/<name>（保留其他 VPS 块）
#                         404/不存在 -> POST /api/subs
#   body {"name":..., "source":"local", "content":"<多行链接>"}
# 订阅地址 {backend}/download/{name}?target=SingBox|ClashMeta|JSON

sub_backend() { manager_env_or_setting "sub_backend" ""; }
sub_token() { manager_env_or_setting "sub_token" ""; }
sub_name() { manager_env_or_setting "sub_name" "$(manager_env_or_setting "name" "$(hostname 2>/dev/null || printf 'node')")"; }
sub_collection() { manager_env_or_setting "sub_collection" ""; }

sub_target() {
  local t
  t="$(manager_env_or_setting "sub_target" "SingBox")"
  case "${t}" in
  SingBox | singbox | sing-box) printf 'SingBox' ;;
  ClashMeta | clashmeta | mihomo | clash) printf 'ClashMeta' ;;
  JSON | json) printf 'JSON' ;;
  *) printf 'SingBox' ;;
  esac
}

sub_api_base() {
  local b
  b="$(sub_backend)"
  b="${b%/}"
  printf '%s' "${b}"
}

sub_ready() {
  if [ -z "$(sub_backend)" ]; then
    print_warn "还没有设置 Sub-Store 后端地址。"
    return 1
  fi
  return 0
}

sub_status() {
  settings_init
  print_title "Sub-Store 上报"
  print_kv "后端" "$(sub_backend)"
  print_kv "订阅名" "$(sub_name)"
  print_kv "归组" "$(sub_collection)"
  print_kv "客户端目标" "$(sub_target)"
  if [ -n "$(sub_token)" ]; then
    print_kv "令牌" "$(mask_secret "$(sub_token)" 4)"
  else
    print_kv "令牌" "（未设置，后端需要鉴权时请填写）"
  fi
  printf '\n'
  print_dim "订阅地址：$(sub_link)"
  return 0
}

sub_link() {
  local base name target
  base="$(sub_api_base)"
  [ -n "${base}" ] || return 1
  name="$(sub_name)"
  target="$(sub_target)"
  printf '%s/download/%s?target=%s' "${base}" "$(fmt_urlencode "${name}")" "${target}"
}

sub_configure() {
  local backend token name collection
  settings_init
  print_title "配置 Sub-Store 上报"
  ask_default "后端地址（如 https://sub.example.com）" "$(sub_backend)" backend
  if [ -z "${backend}" ]; then
    print_err "后端地址不能为空。"
    return 1
  fi
  case "${backend}" in
  http://* | https://*) ;;
  *)
    print_err "后端地址必须以 http:// 或 https:// 开头。"
    return 1
    ;;
  esac
  ask_optional "访问令牌（留空表示不需要）: " token
  ask_default "订阅名" "$(sub_name)" name
  ask_optional "归组 collection（留空不归组）: " collection
  settings_apply_overrides \
    "sub_backend=${backend}" "sub_token=${token}" "sub_name=${name}" "sub_collection=${collection}"
  print_ok "已保存。"
  return 0
}

# ---- 共享上报核心（lib-common/sub-report.sh）适配层 ----
# 三种内核共用同一套合并/校验/锁/归组逻辑；这里只做 mihomo 命名与路径适配。
command_exists() { command -v "$1" >/dev/null 2>&1; }
sub_dir() { printf '%s' "${SUB_DIR}"; }
sub_url_file() { printf '%s/url' "${SUB_DIR}"; }
sub_machine() { sub_name; }
url_encode() { jq -nr --arg s "$1" '$s | @uri'; }
sub_content_hash() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$file" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then shasum -a 256 "$file" | awk '{print $1}'
  elif command -v openssl >/dev/null 2>&1; then openssl dgst -sha256 "$file" | awk '{print $NF}'
  else return 1; fi
}

msub_load_shared_report() {
  if declare -F sub_report_substore >/dev/null 2>&1; then return 0; fi
  local here="" candidate
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)" || true
  for candidate in \
    "${here}/../lib-common/sub-report.sh" \
    "${here}/sub-report.sh" \
    "${LIB_DIR:-}/sub-report.sh" \
    "${SOURCE_ROOT:-}/lib-common/sub-report.sh"; do
    if [ -n "${candidate}" ] && [ -f "${candidate}" ]; then
      # shellcheck disable=SC1090
      . "${candidate}"
      return 0
    fi
  done
  print_err '缺少共享上报模块 sub-report.sh（应为 lib-common/sub-report.sh）。'
  return 1
}
msub_load_shared_report || return 1

# 兼容旧调用：所有上报统一走公共核心，不再维护 msub_* 副本。
sub_push() {
  local content tmp rc=0
  storage_init
  settings_init
  sub_ready || return 1
  if [ -z "$(sub_name)" ]; then
    print_err '订阅名不能为空。'
    return 1
  fi
  mkdir -p "$(sub_dir)" || { print_err "无法创建订阅目录：$(sub_dir)"; return 1; }
  sub_report_lock_acquire || return 1
  tmp="$(mktemp -d "${RUNTIME_DIR}/sub.XXXXXX" 2>/dev/null)" || {
    print_err "无法创建临时文件（目录 ${RUNTIME_DIR}）。"
    sub_report_lock_release
    return 1
  }
  if ! content="$(link_all)"; then
    print_err '生成节点链接失败。'
    rm -rf -- "$tmp"
    sub_report_lock_release
    return 1
  fi
  content="$(printf '%s\n' "$content" | awk 'NF && !seen[$0]++')"
  if [ -z "$content" ]; then
    print_err '没有可用节点链接，先「新增协议」。'
    rm -rf -- "$tmp"
    sub_report_lock_release
    return 1
  fi
  printf '%s\n' "$content" >"${tmp}/local" || { rm -rf -- "$tmp"; sub_report_lock_release; return 1; }
  cp -- "${tmp}/local" "$(substore_links_file)" && chmod 600 "$(substore_links_file)" || {
    rm -rf -- "$tmp"
    sub_report_lock_release
    return 1
  }
  print_info '检查订阅是否已存在...'
  sub_report_substore || rc=$?
  rm -rf -- "$tmp"
  sub_report_lock_release
  return "$rc"
}