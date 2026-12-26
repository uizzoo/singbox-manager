#!/usr/bin/env python3
"""把已构建好的 bundle 同步进 CF 分发 worker（build only, never deploy）。

步骤：
1. dist/singbox-manager-<VERSION>.tar.gz 必须已由 scripts/build-release-bundle.sh 产出；
2. 把 VERSION 与包 SHA256 写进 install.sh（幂等），并复制成 dist/install-<VERSION>.sh + .sha256；
3. 把安装器与 bundle 以 base64 内嵌进 sbm-dl-worker.js（INSTALL_SH_B64 / TARBALL_B64 等），
   并同步复制到 dist/sbm-dl-worker.js。

部署仍需人工批准后执行：
  npx wrangler deploy src/sbm-dl-worker.js --name sbm-dl --compatibility-date 2024-09-23
  npx wrangler deploy src/dist/sbm-ui-worker.js --name sbm-ui
"""
import base64
import hashlib
import pathlib
import re
import shutil

root = pathlib.Path(__file__).resolve().parent.parent
version = (root / 'VERSION').read_text().strip()
if not re.fullmatch(r'v[0-9]+\.[0-9]+\.[0-9]+', version):
    raise SystemExit(f'Invalid VERSION: {version!r}')
package = f'singbox-manager-{version}.tar.gz'
archive_path = root / 'dist' / package
if not archive_path.is_file():
    raise SystemExit(f'缺少 bundle：{archive_path}（先跑 bash scripts/build-release-bundle.sh）')
archive = archive_path.read_bytes()
sha = hashlib.sha256(archive).hexdigest()

# --- install.sh：版本 + 包哈希 ---
installer_path = root / 'install.sh'
installer = installer_path.read_text()
installer, n1 = re.subn(r'^PROJECT_VERSION="[^"]*"$', f'PROJECT_VERSION="{version}"', installer, flags=re.M)
installer, n2 = re.subn(r'^PACKAGE_SHA256="[^"]*"$', f'PACKAGE_SHA256="{sha}"', installer, flags=re.M)
if (n1, n2) != (1, 1):
    raise SystemExit(f'install.sh 版本/哈希行定位失败：version={n1} sha={n2}')
installer_path.write_text(installer)

installer_bytes = installer.encode()
install_sha = hashlib.sha256(installer_bytes).hexdigest() + '  install.sh\n'
dist = root / 'dist'
(dist / f'install-{version}.sh').write_bytes(installer_bytes)
(dist / f'install-{version}.sh.sha256').write_text(install_sha)
(root / 'install.sh.sha256').write_text(install_sha)

# --- 分发 worker：内嵌常量 ---
worker_path = root / 'sbm-dl-worker.js'
source = worker_path.read_text()
values = {
    'INSTALL_SH_B64': installer_bytes,
    'INSTALL_SHA_B64': install_sha.encode(),
    'TARBALL_B64': archive,
    'TARBALL_SHA_B64': sha.encode(),
}
for name, data in values.items():
    replacement = f'const {name} = "{base64.b64encode(data).decode()}";'
    source, count = re.subn(r'^const ' + name + r' = "[^"]*";', lambda _m, r=replacement: r, source, flags=re.M)
    if count != 1:
        raise SystemExit(f'worker 常量 {name} 出现 {count} 次（应为 1）')
source, count = re.subn(r'^const PKG_NAME = "[^"]*";', f'const PKG_NAME = "{package}";', source, flags=re.M)
if count != 1:
    raise SystemExit(f'PKG_NAME 出现 {count} 次')
source, count = re.subn(r'^// sbm-dl:.*$', f'// sbm-dl: static distribution worker // {version}', source, count=1, flags=re.M)
if count != 1:
    raise SystemExit('worker 头部版本注释缺失')
worker_path.write_text(source)
shutil.copyfile(worker_path, dist / 'sbm-dl-worker.js')

print(f'synced {version}: bundle={sha[:12]} install={install_sha[:12]}')
print(f'  dist/install-{version}.sh, dist/sbm-dl-worker.js')
