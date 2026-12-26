#!/usr/bin/env bash
# mihomo 套件并入 sbm 后的安装器契约测试：validate_release_tree 的 lib-mihomo 校验 + mmb_collect_args 映射。
# 只从 install.sh 里抽出两个纯函数来跑，不执行 main()，也不联网。
set -eEuo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
INSTALL_SH="${ROOT_DIR}/src/install.sh"
[ -f "${INSTALL_SH}" ] || { echo "缺少 ${INSTALL_SH}" >&2; exit 1; }

pass=0 fail=0
ok() { pass=$((pass + 1)); printf '[ok]   %s\n' "$1"; }
no() { fail=$((fail + 1)); printf '[FAIL] %s\n' "$1"; }

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

# ---- 抽函数 ----
extract_fn() {
  local name="$1" out="$2"
  awk -v fn="${name}" '
    $0 ~ "^" fn "\\(\\) \\{" { inside = 1 }
    inside { print }
    inside && /^}/ { exit }
  ' "${INSTALL_SH}" >"${out}"
  [ -s "${out}" ] || { echo "抽取 ${name} 失败" >&2; exit 1; }
  bash -n "${out}"
}
extract_fn validate_release_tree "${TMP}/fn-validate.sh"
extract_fn mmb_collect_args "${TMP}/fn-args.sh"
ok "从 install.sh 抽出 validate_release_tree / mmb_collect_args 且语法正确"

# ---- 构造一份真实的发布树 ----
mktree() {
  local dst="$1"
  rm -rf "${dst}"
  mkdir -p "${dst}"
  cp "${ROOT_DIR}"/src/{sb.sh,xm.sh,mtp.sh,mh.sh,VERSION,README.md} "${dst}/" 2>/dev/null || {
    cp "${ROOT_DIR}"/src/sb.sh "${ROOT_DIR}"/src/xm.sh "${ROOT_DIR}"/src/mtp.sh "${ROOT_DIR}"/src/mh.sh "${ROOT_DIR}"/src/VERSION "${dst}/"
    [ -f "${ROOT_DIR}/src/README.md" ] && cp "${ROOT_DIR}/src/README.md" "${dst}/"
  }
  for d in lib lib-xray lib-common lib-mihomo metadata scripts; do
    mkdir -p "${dst}/${d}"
    cp "${ROOT_DIR}/src/${d}"/* "${dst}/${d}/" 2>/dev/null || true
  done
}
GOOD="${TMP}/good"
mktree "${GOOD}"
VERS="$(tr -d '\r\n' <"${GOOD}/VERSION")"
source "${TMP}/fn-validate.sh"
if validate_release_tree "${GOOD}" "${VERS}" >/dev/null 2>"${TMP}/err"; then
  ok "完整发布树通过 validate_release_tree（含 lib-mihomo 清单校验）"
else
  no "完整发布树应通过：$(cat "${TMP}/err")"
fi

BAD1="${TMP}/bad1"; cp -a "${GOOD}" "${BAD1}"; rm -f "${BAD1}/lib-mihomo/render.sh"
if validate_release_tree "${BAD1}" "${VERS}" >/dev/null 2>"${TMP}/err1"; then
  no "缺少 lib-mihomo/render.sh 应被拒绝"
else
  grep -q "lib-mihomo 模块：render" "${TMP}/err1" && ok "缺少 lib-mihomo 模块被拒绝且点名 render" || no "拒绝理由不符：$(cat "${TMP}/err1")"
fi

BAD2="${TMP}/bad2"; cp -a "${GOOD}" "${BAD2}"; printf '#!/usr/bin/env bash\n: \n' >"${BAD2}/lib-mihomo/zzz.sh"
if validate_release_tree "${BAD2}" "${VERS}" >/dev/null 2>"${TMP}/err2"; then
  no "未声明模块 lib-mihomo/zzz.sh 应被拒绝"
else
  grep -q "zzz.sh 未列入 MMB_MODULES" "${TMP}/err2" && ok "未声明模块被拒绝" || no "拒绝理由不符：$(cat "${TMP}/err2")"
fi

BAD3="${TMP}/bad3"; cp -a "${GOOD}" "${BAD3}"; sed -i 's/^SCRIPT_VERSION=.*/SCRIPT_VERSION="9.9.9"/' "${BAD3}/mh.sh"
if validate_release_tree "${BAD3}" "${VERS}" >/dev/null 2>"${TMP}/err3"; then
  no "mh.sh 版本不一致应被拒绝"
else
  grep -q "mh.sh 版本" "${TMP}/err3" && ok "mh.sh 版本不一致被拒绝" || no "拒绝理由不符：$(cat "${TMP}/err3")"
fi

# ---- mmb_collect_args ----
source "${TMP}/fn-args.sh"
( unset MMB_PROTOCOLS; mmb_collect_args; [ "${#MMB_ARGS[@]}" -eq 0 ] ) && ok "未选协议时不生成任何参数" || no "未选协议应得到空参数"
(
  MMB_PROTOCOLS="vless-reality,snell" MMB_PORTS="snell=24450" MMB_NAME="香港01" MMB_UUID="u-1" \
  MMB_EMPTY="" mmb_collect_args
  [ "${MMB_ARGS[*]}" = "add --protocols vless-reality,snell --ports snell=24450 --name 香港01 --uuid u-1" ]
) && ok "环境变量按 mmb CLI 名称逐项映射（空值不透传）" || no "参数映射结果不符：$(printf '%s ' "${MMB_ARGS[@]}")"
(
  MMB_PROTOCOLS="socks5" MMB_CLASH_API=0 mmb_collect_args
  [ "${MMB_ARGS[*]}" = "add --protocols socks5 --no-clash" ]
) && ok "MMB_CLASH_API=0 追加 --no-clash" || no "--no-clash 未追加"
(
  MMB_PROTOCOLS="snell" MMB_SNELL_PSK="abcdefghijkl" MMB_SNELL_MODE="unshaped" MMB_ARGO_PROTOCOL="http2" mmb_collect_args
  all="${MMB_ARGS[*]}"
  case "${all}" in *"--snell-psk abcdefghijkl"*) ;; *) exit 1 ;; esac
  case "${all}" in *"--snell-mode unshaped"*) ;; *) exit 1 ;; esac
  case "${all}" in *"--argo-protocol http2"*) ;; *) exit 1 ;; esac
  exit 0
) && ok "snell / argo 参数名带连字符" || no "snell 或 argo 参数名不符"

printf '%s\n' '---'
printf '通过 %d 项 / 失败 %d 项\n' "${pass}" "${fail}"
[ "${fail}" -eq 0 ]
