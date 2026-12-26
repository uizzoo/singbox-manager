#!/usr/bin/env python3
"""Embed a validated release into the distribution Worker; never deploy."""
import base64
import hashlib
import pathlib
import re
import subprocess

root = pathlib.Path(__file__).resolve().parent.parent
version = (root / 'VERSION').read_text().strip()
if not re.fullmatch(r'v[0-9]+\.[0-9]+\.[0-9]+', version):
    raise SystemExit('Invalid VERSION')
# This also rebuilds in an isolated tree and checks the pinned bundle hash.
subprocess.run(['bash', str(root / 'scripts/check-version.sh')], cwd=root, check=True)
package = f'singbox-manager-{version}.tar.gz'
archive = (root / 'dist' / package).read_bytes()
installer = (root / 'install.sh').read_bytes()
sha = hashlib.sha256(archive).hexdigest()
pinned = re.search(rb'^PACKAGE_SHA256="([a-f0-9]{64})"$', installer, re.M)
if not pinned or pinned[1].decode() != sha:
    raise SystemExit('Existing dist does not match pinned validated bundle')
install_sha = hashlib.sha256(installer).hexdigest() + '  install.sh\n'
worker_path = root / 'sbm-dl-worker.js'
source = worker_path.read_text()
values = {
    'INSTALL_SH_B64': installer,
    'INSTALL_SHA_B64': install_sha.encode(),
    'TARBALL_B64': archive,
    'TARBALL_SHA_B64': sha.encode(),
}
for name, data in values.items():
    replacement = f'const {name} = "{base64.b64encode(data).decode()}";'
    source, count = re.subn(r'^const ' + name + r' = "[^"]*";', lambda _: replacement, source, flags=re.M)
    if count != 1:
        raise SystemExit(f'Expected exactly one {name}, got {count}')
source, count = re.subn(r'^const PKG_NAME = "[^"]*";', f'const PKG_NAME = "{package}";', source, flags=re.M)
if count != 1:
    raise SystemExit('Missing/duplicate PKG_NAME')
source = re.sub(r'^// sbm-dl:.*$', f'// sbm-dl: static distribution worker // {version}', source, count=1, flags=re.M)
worker_path.write_text(source)
(root / 'install.sh.sha256').write_text(install_sha)
subprocess.run(['node', '--check', str(worker_path)], check=True)
subprocess.run(['node', str(root / 'tests/worker-version-routing.mjs')], check=True)
print(f'Prepared {version}; package SHA256={sha}')
