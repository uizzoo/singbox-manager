#!/usr/bin/env bash
# mihomo 内核套件（lib-mihomo/ + mh.sh）在 sbm 里的载入测试：
#   1) 按安装形态把 lib-mihomo/*.sh 装进临时 LIB_DIR（/tmp/xxx/lib）、mh.sh 装进同层，
#      BASE_DIR 指向 /tmp/xxx/etc，全程不写 /usr/local、不装服务、不联网；
#   2) MMB_TEST_MODE=1 source mh.sh，断言 20 个模块全部加载（无 missing module）；
#   3) 跑 mmb help、添加一个 socks5+hy2 节点并渲染 config.yaml；
#   4) 有真 mihomo 内核（$MIHOMO_BIN 或 /tmp/mh/mihomo 或 PATH 里的 mihomo）时跑 -t 校验。
# 临时目录自清理；退出码 0 表示全部通过。
# 用法：bash src/tests/mihomo-suite-load.sh
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d /tmp/mh-suite-load.XXXXXX)"
LIB="${WORK}/lib"
BASE="${WORK}/etc"
CONFIG="${BASE}/config.yaml"
PASS=0
FAIL=0

cleanup() { rm -rf "${WORK}"; }
# 注意：source mh.sh 时 mmb 的 setup_common_traps 会把 EXIT 钩子改写成 mmb_cleanup，
# 所以载入完成后要重新挂回 cleanup，否则临时目录会留在 /tmp 里。
trap cleanup EXIT

ok() { PASS=$((PASS + 1)); printf '[ok]   %s\n' "$*"; }
no() { FAIL=$((FAIL + 1)); printf '[FAIL] %s\n' "$*"; }
skip() { printf '[skip] %s\n' "$*"; }
# check <说明> <命令...>：命令返回 0 记通过，否则记失败（不因 set -e 中断整个脚本）。
check() {
  local label="$1"
  shift
  if "$@" >/dev/null 2>&1; then ok "${label}"; else no "${label}"; fi
}

echo "== 0. 安装形态（临时 LIB_DIR=${LIB}） =="
mkdir -p "${LIB}" "${BASE}" "${WORK}/bin"
for f in "${ROOT}"/lib-mihomo/*.sh; do
  install -m 0644 "$f" "${LIB}/$(basename "$f")"
done
# mihomo 复用 lib-common 的共享上报核心（安装形态平铺为 LIB_DIR/sub-report.sh）
install -m 0644 "${ROOT}/lib-common/sub-report.sh" "${LIB}/sub-report.sh"
install -m 0755 "${ROOT}/mh.sh" "${WORK}/mh.sh"

check 'lib-mihomo 20 个模块 + 共享 sub-report 共 21 个 .sh' test "$(find "${LIB}" -maxdepth 1 -name '*.sh' | wc -l)" -eq 21
check '没有 lib-common 子目录（模块已平铺）' test ! -d "${LIB}/lib-common"
check 'mh.sh 可执行' test -x "${WORK}/mh.sh"
check '入口不读 upstream.env（mmb 没有 metadata/upstream-mihomo.env）' \
  bash -c '! grep -q "upstream" "'"${WORK}"'/mh.sh"'

echo "== 1. 内核（有真 mihomo 就用它校验配置，没有就用桩） =="
KERNEL="${MIHOMO_BIN:-}"
if [ -z "${KERNEL}" ] && [ -x /tmp/mh/mihomo ]; then
  KERNEL=/tmp/mh/mihomo
fi
if [ -z "${KERNEL}" ] && command -v mihomo >/dev/null 2>&1; then
  KERNEL="$(command -v mihomo)"
fi
STUB=0
if [ -z "${KERNEL}" ] || [ ! -x "${KERNEL}" ]; then
  KERNEL="${WORK}/bin/mihomo"
  printf '#!/bin/sh\nexit 0\n' >"${KERNEL}"
  chmod 755 "${KERNEL}"
  STUB=1
fi
if [ "${STUB}" = "0" ]; then
  printf '       使用内核：%s（%s）\n' "${KERNEL}" "$("${KERNEL}" -v 2>/dev/null | head -n1 || printf '版本未知')"
else
  printf '       未找到 mihomo，使用桩内核：%s\n' "${KERNEL}"
fi

echo "== 2. MMB_TEST_MODE=1 source mh.sh =="
export LIB_DIR="${LIB}" BASE_DIR="${BASE}" MIHOMO_BIN="${KERNEL}" MMB_SERVICE_KIND=unknown MMB_TEST_MODE=1
LOAD_ERR="${WORK}/load.err"
if . "${WORK}/mh.sh" 2>"${LOAD_ERR}"; then
  ok 'source mh.sh 返回 0'
else
  no 'source mh.sh 返回 0'
  sed -n '1,20p' "${LOAD_ERR}" || true
fi
trap cleanup EXIT # mmb 的 setup_common_traps 覆盖过 EXIT，这里重新挂回

if grep -q '缺少模块' "${LOAD_ERR}" 2>/dev/null; then
  no '无 missing module'
  sed -n '1,20p' "${LOAD_ERR}" || true
else
  ok '无 missing module'
fi

# 每个模块的代表函数（= 该模块文件的首个顶层函数），确认 20 个模块都真的被 source 过。
MODULE_SIGS=(
  argo:argo_port cert:cert_safe_name cli-add:cli_usage cli:cli_main
  env:mmb_module_path fmt:fmt_bytes install:install_arch io:print_info
  links:link_node_name menu:menu_banner network:port_in_use node-add:node_env_key
  node-cmd:node_require node-spec:proto_default_port render:render_yaml_q
  service:service_init_kind settings:settings_init storage:mmb_dirs sub:sub_backend
  tune:tune_bbr_enabled
)
for entry in "${MODULE_SIGS[@]}"; do
  mod="${entry%%:*}"
  fn="${entry##*:}"
  if declare -F "${fn}" >/dev/null 2>&1; then
    ok "模块 ${mod}.sh 已加载（${fn}）"
  else
    no "模块 ${mod}.sh 未加载（缺 ${fn}）"
  fi
done

echo "== 3. 模块解析与 MH_MODULES =="
P="$(mmb_module_path argo 2>/dev/null || true)"
if [ "${P}" = "${LIB}/argo.sh" ]; then
  ok "mmb_module_path 回落到 LIB_DIR（${P}）"
else
  no "mmb_module_path 未回落到 LIB_DIR（得到：${P:-空}）"
fi
if mmb_module_path nosuch_module >/dev/null 2>&1; then
  no '缺失模块应返回非 0'
else
  ok '缺失模块返回非 0'
fi
if grep -qE 'SOURCE_ROOT\}/lib-common/' "${LIB}/env.sh"; then
  no 'env.sh 仍引用 lib-common 路径'
else
  ok 'env.sh 不再引用 lib-common 路径'
fi
MISS=""
for m in "${MH_MODULES[@]}"; do
  [ -f "${LIB}/${m}.sh" ] || MISS="${MISS} ${m}"
done
if [ -z "${MISS}" ] && [ "$(printf '%s\n' "${MH_MODULES[@]}" | wc -l)" -eq 20 ]; then
  ok 'MH_MODULES 覆盖 lib-mihomo 全部 20 个模块'
else
  no "MH_MODULES 与 lib-mihomo 不一致（缺失：${MISS:-无}）"
fi
if [ "$(printf '%s\n' "${MMB_MODULES[@]}" | wc -l)" -eq 20 ] && [ "${MMB_MODULES[0]}" = "env" ]; then
  ok 'MMB_MODULES 顺序未改动（20 项，首项 env）'
else
  no 'MMB_MODULES 顺序被改动'
fi

echo "== 4. mmb help（MMB_TEST_MODE 清空后走真实 cli_main） =="
if env -u MMB_TEST_MODE bash "${WORK}/mh.sh" help >"${WORK}/help.txt" 2>&1; then
  ok 'mmb help 退出码 0'
else
  no 'mmb help 退出码 0'
  sed -n '1,20p' "${WORK}/help.txt" || true
fi
if grep -q '用法' "${WORK}/help.txt"; then
  ok "mmb help 有输出（$(grep -c '' "${WORK}/help.txt") 行，含「用法」）"
else
  no 'mmb help 输出里没有「用法」'
fi

echo "== 5. 添加节点并渲染 config.yaml =="
if env -u MMB_TEST_MODE bash "${WORK}/mh.sh" add --protocols socks5,hy2 \
  --ports socks5=31080,hy2=31081 --socks-user loadtest --socks-pass 'p@ss-load' \
  --name loadtest --server-ip 1.2.3.4 --up-mbps 300 --down-mbps 500 \
  >"${WORK}/add.log" 2>&1; then
  ok 'mmb add 添加 socks5+hy2 节点成功'
else
  no 'mmb add 添加 socks5+hy2 节点成功'
  sed -n '1,20p' "${WORK}/add.log" || true
fi
if [ -s "${CONFIG}" ]; then
  ok "渲染出 config.yaml（$(grep -c '' "${CONFIG}") 行，$(wc -c <"${CONFIG}" | tr -d ' ') 字节）"
else
  no '未渲染出 config.yaml'
fi
check 'socks5 端口 31080 写入配置' grep -q 'port: 31080' "${CONFIG}"
check 'hy2 端口 31081 写入配置' grep -q 'port: 31081' "${CONFIG}"
check 'hy2 带宽写入配置' grep -q "up: '300 Mbps'" "${CONFIG}"
check '有保底 MATCH,DIRECT' grep -q 'MATCH,DIRECT' "${CONFIG}"
check 'nodes.json 记了 2 个节点' bash -c '[ "$(jq "length" "'"${BASE}"'/nodes.json")" = "2" ]'
check 'secrets.json 生成' test -s "${BASE}/secrets.json"

echo "== 6. 开发态（SOURCE_ROOT 分支：src/lib-mihomo/ 直接生效） =="
cat >"${WORK}/dev-check.sh" <<'DEVEOF'
#!/usr/bin/env bash
. "$1/mh.sh" >/dev/null 2>&1 || { echo "LOAD_FAIL"; exit 1; }
printf '%s|%s\n' "${SOURCE_ROOT:-}" "$(mmb_module_path argo)"
DEVEOF
DEV="$(LIB_DIR="${LIB}" BASE_DIR="${BASE}" MMB_TEST_MODE=1 bash "${WORK}/dev-check.sh" "${ROOT}" 2>/dev/null || true)"
if [ "${DEV}" = "${ROOT}|${ROOT}/lib-mihomo/argo.sh" ]; then
  ok "开发态 SOURCE_ROOT=${ROOT}，模块取自 lib-mihomo/"
else
  no "开发态 SOURCE_ROOT 分支未生效（得到：${DEV:-空}）"
fi

echo "== 7. mmb 子命令接线 =="
check 'mmb list 已接线' grep -q '^  list | ls) node_list ;;' "${ROOT}/lib-mihomo/cli.sh"
check 'mmb show 已接线' grep -q '^  show) node_show' "${ROOT}/lib-mihomo/cli.sh"
check 'mmb edit 已接线' grep -q '^  edit) node_edit_field' "${ROOT}/lib-mihomo/cli.sh"
check 'mmb rotate 已接线' grep -q '^  rotate) node_rotate' "${ROOT}/lib-mihomo/cli.sh"
check 'mmb rm 已接线' grep -q '^  rm | remove | del) node_remove_cmd' "${ROOT}/lib-mihomo/cli.sh"
check 'mmb apply 已接线' grep -q '^  apply) node_apply ;;' "${ROOT}/lib-mihomo/cli.sh"
check 'usage 列出 mmb list/show/rm' bash -c 'for w in "mmb list" "mmb show" "mmb rm"; do grep -q "$w" "'"${ROOT}"'/lib-mihomo/cli-add.sh" || exit 1; done'

echo "== 8. 内核自检 =="
if [ "${STUB}" = "0" ]; then
  if "${KERNEL}" -t -d "${BASE}" -f "${CONFIG}" >"${WORK}/kernel.log" 2>&1; then
    ok 'mihomo -t 校验通过'
  else
    no 'mihomo -t 校验失败'
    sed -n '1,20p' "${WORK}/kernel.log" || true
  fi
else
  skip '未找到 mihomo 内核，跳过 -t 校验'
fi

echo "== 9. Snell v5/v6 =="
SN="${WORK}/snell"
export WORK LIB KERNEL SN
check_fail() {
  local label="$1"
  shift
  if "$@" >/dev/null 2>&1; then no "${label}"; else ok "${label}"; fi
}

check 'mihomo Snell v5 的短 PSK 可接受并渲染' bash -c '
  set -Eeuo pipefail
  export BASE_DIR="${SN}/v5" LIB_DIR="${LIB}" MIHOMO_BIN="${KERNEL}" MMB_TEST_MODE=1
  . "${WORK}/mh.sh" >/dev/null 2>&1
  storage_init
  MMB_SNELL_VER=5 MMB_SNELL_PSK=p5psk MMB_PROTOCOLS=snell MMB_PORTS=snell=24501 node_add_many snell >/dev/null
  render_config
  grep -q "version: 5" "${BASE_DIR}/config.yaml"
  ! grep -q "^    mode:" "${BASE_DIR}/config.yaml"
'
check_fail 'mihomo Snell v5 拒绝 unshaped mode' bash -c '
  set -Eeuo pipefail
  export BASE_DIR="${SN}/v5bad" LIB_DIR="${LIB}" MIHOMO_BIN="${KERNEL}" MMB_TEST_MODE=1
  . "${WORK}/mh.sh" >/dev/null 2>&1
  storage_init
  MMB_SNELL_VER=5 MMB_SNELL_PSK=p5psk MMB_SNELL_MODE=unshaped MMB_PROTOCOLS=snell MMB_PORTS=snell=24502 node_add_many snell >/dev/null
'
check_fail 'mihomo Snell v6 拒绝 9 字节 PSK（3 个汉字）' bash -c '
  set -Eeuo pipefail
  export BASE_DIR="${SN}/v6short" LIB_DIR="${LIB}" MIHOMO_BIN="${KERNEL}" MMB_TEST_MODE=1
  . "${WORK}/mh.sh" >/dev/null 2>&1
  storage_init
  MMB_SNELL_VER=6 MMB_SNELL_PSK="中中中" MMB_PROTOCOLS=snell MMB_PORTS=snell=24503 node_add_many snell >/dev/null
'
check 'mihomo Snell v6 接受 12 字节 PSK（4 个汉字）' bash -c '
  set -Eeuo pipefail
  export BASE_DIR="${SN}/v6cn" LIB_DIR="${LIB}" MIHOMO_BIN="${KERNEL}" MMB_TEST_MODE=1
  . "${WORK}/mh.sh" >/dev/null 2>&1
  storage_init
  MMB_SNELL_VER=6 MMB_SNELL_PSK="中中中中" MMB_PROTOCOLS=snell MMB_PORTS=snell=24504 node_add_many snell >/dev/null
  render_config
  grep -q "version: 6" "${BASE_DIR}/config.yaml"
'
check_fail 'mihomo Snell v6 拒绝 256 字节 PSK' bash -c '
  set -Eeuo pipefail
  export BASE_DIR="${SN}/v6long" LIB_DIR="${LIB}" MIHOMO_BIN="${KERNEL}" MMB_TEST_MODE=1
  . "${WORK}/mh.sh" >/dev/null 2>&1
  storage_init
  psk="$(printf "%0256d" 0 | tr "0" "a")"
  MMB_SNELL_VER=6 MMB_SNELL_PSK="${psk}" MMB_PROTOCOLS=snell MMB_PORTS=snell=24505 node_add_many snell >/dev/null
'
check 'mihomo Snell v6 unshaped mode 渲染并可通过内核校验' bash -c '
  set -Eeuo pipefail
  export BASE_DIR="${SN}/v6mode" LIB_DIR="${LIB}" MIHOMO_BIN="${KERNEL}" MMB_TEST_MODE=1
  . "${WORK}/mh.sh" >/dev/null 2>&1
  storage_init
  export MMB_SNELL_MODE=unshaped
  MMB_SNELL_VER=6 MMB_SNELL_PSK="abcdefghijkl" MMB_PROTOCOLS=snell MMB_PORTS=snell=24506 node_add_many snell >/dev/null
  render_config
  grep -q "^    mode: .unshaped." "${BASE_DIR}/config.yaml"
  "${KERNEL}" -t -d "${BASE_DIR}" -f "${BASE_DIR}/config.yaml" >/dev/null 2>&1
'
check 'mihomo Snell node_show 显示真实 v5 版本' bash -c '
  set -Eeuo pipefail
  export BASE_DIR="${SN}/v5show" LIB_DIR="${LIB}" MIHOMO_BIN="${KERNEL}" MMB_TEST_MODE=1
  . "${WORK}/mh.sh" >/dev/null 2>&1
  storage_init
  MMB_SNELL_VER=5 MMB_SNELL_PSK=p5psk MMB_PROTOCOLS=snell MMB_PORTS=snell=24507 node_add_many snell >/dev/null
  out="$(node_show snell)"
  case "$out" in *v5*) exit 0 ;; *) exit 1 ;; esac
'

echo
printf '通过 %s 项 / 失败 %s 项\n' "${PASS}" "${FAIL}"
[ "${FAIL}" -eq 0 ] || exit 1
