#!/usr/bin/env bash
set -eEuo pipefail

# 一致性门禁：版本号单一来源 + install.sh 内嵌校验值与可复现 bundle 一致
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "${ROOT_DIR}"

fail() {
  echo "一致性校验失败：$1" >&2
  exit 1
}

version_file="$(sed 's/^v//' VERSION | tr -d '\r\n')"
version_sb="$(grep -m1 '^SCRIPT_VERSION=' sb.sh | cut -d'"' -f2)"
version_xm="$(grep -m1 '^SCRIPT_VERSION=' xm.sh | cut -d'"' -f2)"
version_mtp="$(grep -m1 '^SCRIPT_VERSION=' mtp.sh | cut -d'"' -f2)"
version_mh="$(grep -m1 '^SCRIPT_VERSION=' mh.sh | cut -d'"' -f2)"
version_install="$(grep -m1 '^PROJECT_VERSION=' install.sh | sed 's/.*v//; s/"$//' | tr -d '\r\n')"

[ "${version_file}" = "${version_xm}" ] || fail "VERSION(${version_file}) 与 xm.sh SCRIPT_VERSION(${version_xm}) 不一致"
[ "${version_file}" = "${version_sb}" ] || fail "VERSION(${version_file}) 与 sb.sh SCRIPT_VERSION(${version_sb}) 不一致"
[ "${version_file}" = "${version_mtp}" ] || fail "VERSION(${version_file}) 与 mtp.sh SCRIPT_VERSION(${version_mtp}) 不一致"
[ "${version_file}" = "${version_mh}" ] || fail "VERSION(${version_file}) 与 mh.sh SCRIPT_VERSION(${version_mh}) 不一致"
[ "${version_file}" = "${version_install}" ] || fail "VERSION(${version_file}) 与 install.sh PROJECT_VERSION(${version_install}) 不一致"

# DL 默认域名必须全仓一致：任一处漂移到旧节点，老机器（无 dl-base）update
# 会从旧节点拿到与预期哈希不符的发布包。install.sh 为准，其余逐一对齐，
# 且必须是合法主机名（与各脚本运行期的 DL 域名校验同一字符集）。
# 只认字面量赋值 DL_BASE/DL_HOST/host="<hostname>"（回退默认值那一行）。
dl_literal_defaults() {
  grep -Eo '^[[:space:]]*(DL_BASE|DL_HOST|host)="[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*"$' "$1" |
    cut -d'"' -f2 || true
}
dl_default_install="$(dl_literal_defaults install.sh | head -n 1)"
[ -n "${dl_default_install}" ] || fail "install.sh 未找到合法的 DL 默认域名字面量"
check_dl_default() {
  local file="$1" got found=0
  while IFS= read -r got; do
    [ -n "${got}" ] || continue
    found=1
    [ "${got}" = "${dl_default_install}" ] ||
      fail "${file} DL 默认域名(${got}) 与 install.sh(${dl_default_install}) 不一致"
  done <<EOF
$(dl_literal_defaults "${file}")
EOF
  [ "${found}" = 1 ] || fail "${file} 未找到 DL 默认域名"
}
check_dl_default install.sh
check_dl_default lib/install.sh
check_dl_default lib-xray/install.sh
check_dl_default lib-common/io.sh
check_dl_default mtp.sh
# 菜单里写死的安装命令走 GitHub 主源（CF 域名仅回退，不再作为菜单命令入口）
for menu_file in lib/menu.sh lib-xray/menu.sh; do
  grep -qF "https://github.com/uizzoo/singbox-manager/releases/latest/download/install.sh" "${menu_file}" ||
    fail "${menu_file} 安装命令应指向 GitHub Release 主源"
done

# 两内核独立清单均须覆盖模块；lib-common 安装时平铺到各自库目录。
for module_dir in lib lib-xray; do
  manifest=SBM_MODULES
  [ "$module_dir" != lib-xray ] || manifest=XM_MODULES
  modules="$(sed -n "s/^$manifest=(\(.*\))$/\1/p" "$module_dir/env.sh")"
  [[ "$modules" =~ ^[a-zA-Z0-9_\ -]+$ ]] || fail "$module_dir 模块清单无效"
  read -r -a module_arr <<<"$modules"
  [ "${module_arr[0]:-}" = env ] || fail "$manifest 首个模块必须为 env"
  seen=" "
  for m in "${module_arr[@]}"; do
    [[ "$seen" != *" $m "* ]] || fail "$manifest 存在重复模块：$m"
    seen+="$m "
    if [ -f "$module_dir/$m.sh" ] && [ -f "lib-common/$m.sh" ]; then
      cmp -s "$module_dir/$m.sh" "lib-common/$m.sh" || fail "公共模块与 $module_dir 同名但内容不同：$m"
    fi
    [ -f "$module_dir/$m.sh" ] || [ -f "lib-common/$m.sh" ] || fail "$manifest 缺少模块：$m"
  done

# mihomo 套件（mmb 并入）：清单 MMB_MODULES / 目录 lib-mihomo。
# 它自带 fmt/io/network/settings/storage/tune 与 lib-common 同名但内容不同，故单独校验。
[ -f mh.sh ] || fail "缺少 mh.sh"
[ -f lib-mihomo/env.sh ] || fail "缺少 lib-mihomo/env.sh"
mh_modules="$(sed -n "s/^MMB_MODULES=(\(.*\))$/\1/p" lib-mihomo/env.sh)"
[[ "$mh_modules" =~ ^[a-zA-Z0-9_\ -]+$ ]] || fail "lib-mihomo 模块清单无效"
read -r -a mh_arr <<<"$mh_modules"
[ "${mh_arr[0]:-}" = env ] || fail "MMB_MODULES 首个模块必须为 env"
mh_seen=" "
for m in "${mh_arr[@]}"; do
  [[ "$mh_seen" != *" $m "* ]] || fail "MMB_MODULES 存在重复模块：$m"
  mh_seen+="$m "
  [ -f "lib-mihomo/$m.sh" ] || fail "lib-mihomo 缺少模块：$m"
done
for f in lib-mihomo/*.sh; do
  [ -f "$f" ] || continue
  b="${f##*/}"; b="${b%.sh}"
  [[ "$mh_seen" == *" $b "* ]] || fail "$f 未在 MMB_MODULES 中声明"
  bash -n "$f" || fail "$f 语法错误"
done
  [[ "$seen" == *" sub-report "* ]] || fail "$manifest 缺少 sub-report"
  for f in "$module_dir"/*.sh lib-common/*.sh; do
    [ -f "$f" ] || continue
    b="${f##*/}"; b="${b%.sh}"
    [[ "$seen" == *" $b "* ]] || fail "$f 未在 $manifest 中声明"
    bash -n "$f" || fail "$f 语法错误"
  done
done

# README / interface 的安装入口必须指向 releases/latest，不得钉死版本号，
# 防止用户照文档装到旧版（v0.2.11 事故）
if grep -qE 'releases/download/v[0-9]+\.[0-9]+\.[0-9]+' README.md; then
  fail "README.md 出现钉死版本号的下载链接，请改用 releases/latest/download/"
fi
if [ -f interface/index.html ]; then
  grep -qF "https://github.com/uizzoo/singbox-manager/releases/latest/download/install.sh" interface/index.html ||
    fail "interface RELEASE_BASE 应指向 GitHub Release 主源"
  grep -qF "https://dl.hand.cc.cd" interface/index.html ||
    fail "interface 应保留 dl.hand.cc.cd 作为 CF 备用直链"
fi

# 只在隔离副本中构建，成功/失败均不改写或删除已有 dist。
check_tmp="$(mktemp -d)"
trap 'rm -rf -- "${check_tmp:?}"' EXIT
build_root="${check_tmp}/source"
mkdir -p "$build_root/scripts"
cp -R sb.sh xm.sh mtp.sh mh.sh VERSION README.md lib lib-xray lib-common lib-mihomo metadata "$build_root/"
cp scripts/build-release-bundle.sh scripts/watchdog.sh scripts/watchdog-xray.sh "$build_root/scripts/"
bash "$build_root/scripts/build-release-bundle.sh" >/dev/null
build_dist="$build_root/dist"
bundle_name="singbox-manager-v${version_file}.tar.gz"
[ -f "${build_dist}/${bundle_name}" ] || fail "构建产物缺失：dist/${bundle_name}"

actual="$(sha256sum "${build_dist}/${bundle_name}" | awk '{print $1}')"
pinned="$(grep -m1 '^PACKAGE_SHA256=' install.sh | grep -o '[a-f0-9]\{64\}')"
install_actual="$(sha256sum install.sh | awk '{print $1}')"
install_pinned="$(awk '{print $1}' install.sh.sha256)"
[ "${install_actual}" = "${install_pinned}" ] || fail "install.sh.sha256(${install_pinned}) 与 install.sh(${install_actual}) 不一致，请运行 python3 scripts/build-cf-dist.py"
[ -n "${pinned}" ] || fail "install.sh 未找到 PACKAGE_SHA256"
[ "${actual}" = "${pinned}" ] || fail "install.sh 内嵌校验值(${pinned}) 与实际 bundle(${actual}) 不一致（注：Git-for-Windows/MSYS 对含 shebang 的脚本强制可执行位，WSL /mnt/* DrvFs 同样伪造 0777 权限且 chmod 不生效，此类主机本地构建的 lib/README 恒为 0755，无法与 Linux 构建字节对齐——属宿主限制；请在 Linux 原生文件系统或 ubuntu CI 构建）"

# checksums.txt 必须是 "hash␣␣文件名" 归一化格式（无 * 二进制标记）
expected_line="${actual}  ${bundle_name}"
line="$(tr -d '\r' <"${build_dist}/checksums.txt")"
[ "${line}" = "${expected_line}" ] || fail "checksums.txt 格式异常：${line}"

# worker.js 必须与 index.html 保持同步再生成
# 注意：Windows 商店的 python3 假别名能被 command -v 找到但执行即失败，按可执行性探测
py=""
if command -v python3 >/dev/null 2>&1 && python3 -c "pass" >/dev/null 2>&1; then
  py="python3"
elif command -v python >/dev/null 2>&1 && python -c "pass" >/dev/null 2>&1; then
  py="python"
fi
[ -n "${py}" ] || fail "需要 python 以校验 worker.js 同步性"

# worker.js 必须与 index.html 保持同步：在临时目录中重建一份再逐字节对比
if [ -f interface/index.html ] && [ -f interface/worker.js ]; then
  tmp_iface="${check_tmp}/interface"
  mkdir -p "${tmp_iface}"
  cp interface/index.html interface/build.py interface/worker-header.js VERSION "${tmp_iface}/"
  (cd "${tmp_iface}" && "$py" build.py >/dev/null)
  if ! diff -q interface/worker.js "${tmp_iface}/worker.js" >/dev/null; then
    rm -rf "${tmp_iface}"
    fail "interface/worker.js 与 index.html 不同步，请运行 python interface/build.py"
  fi
  rm -rf "${tmp_iface}"
fi

raw_hash="$(gzip -dc "${build_dist}/${bundle_name}" | sha256sum | awk '{print $1}')"
echo "一致性校验通过：v${version_file} / ${actual:0:12}..."
echo "可复现性：tar=$(tar --version | head -n1 | sed -E 's/.*\) ([0-9.]+).*/\1/') gzip=$(gzip --version | head -n1 | awk '{print $2}') 未压缩tar=${raw_hash}"
