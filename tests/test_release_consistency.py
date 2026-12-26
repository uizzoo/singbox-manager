#!/usr/bin/env python3
"""Offline regressions: every candidate, installation target and build lives in tmp."""
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
INSTALLERS = ("install.sh", "lib/install.sh", "lib-xray/install.sh")


def function(path, name):
    text = (ROOT / path).read_text()
    match = re.search(r"^" + name + r"\(\) \{\n.*?^\}", text, re.M | re.S)
    assert match, name
    return match.group(0)


class ReleaseConsistency(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="sbm-release-test-")
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name)
        self.tree = self.base / "singbox-manager-v1.11.7"
        for d in ("lib", "lib-xray", "lib-common", "lib-mihomo", "metadata", "scripts"):
            (self.tree / d).mkdir(parents=True)
        (self.tree / "VERSION").write_text("v1.11.7\n")
        for entry in ("sb.sh", "xm.sh", "mtp.sh", "mh.sh"):
            (self.tree / entry).write_text('#!/bin/bash\nSCRIPT_VERSION="1.11.7"\n')
        for d, manifest in (("lib", "SBM_MODULES"), ("lib-xray", "XM_MODULES"), ("lib-mihomo", "MMB_MODULES")):
            (self.tree / d / "env.sh").write_text(f"{manifest}=(env sub-report)\n")
        # mihomo 套件自带与 lib-common 同名的模块，不做同名同内容比对；只要求清单内文件齐全
        for module in ("sub-report",):
            (self.tree / "lib-mihomo" / f"{module}.sh").write_text("# fixture\n")
        for file in ("lib-common/sub-report.sh", "metadata/upstream.env", "metadata/upstream-xray.env", "scripts/watchdog.sh", "scripts/watchdog-xray.sh"):
            (self.tree / file).write_text("# fixture\n")
        self.target = self.base / "installed"
        self.target.mkdir()
        (self.target / "sentinel").write_text("unchanged")

    def shell(self, script):
        env = dict(os.environ, TMPDIR=str(self.base), SBM_DL_HOST="test.invalid")
        return subprocess.run(["bash", "-c", "set -euo pipefail\n" + script], cwd=self.base, env=env, text=True, capture_output=True)

    def validate(self, success):
        for path in INSTALLERS:
            with self.subTest(path=path):
                r = self.shell(function(path, "validate_release_tree") + f'\nvalidate_release_tree "{self.tree}" v1.11.7')
                self.assertEqual(r.returncode == 0, success, r.stdout + r.stderr)

    def test_valid_dual_kernel_common_flattened_layout(self):
        self.validate(True)

    def test_wrong_bundle_version(self):
        (self.tree / "VERSION").write_text("v1.11.0\n")
        self.validate(False)

    def test_each_entry_version_must_match(self):
        for entry in ("sb.sh", "xm.sh", "mtp.sh", "mh.sh"):
            p = self.tree / entry
            original = p.read_text()
            p.write_text(original.replace("1.11.7", "1.11.0"))
            self.validate(False)
            p.write_text(original)

    def test_missing_shared_sub_report(self):
        (self.tree / "lib-common/sub-report.sh").unlink()
        self.validate(False)

    def test_each_kernel_manifest_missing_module(self):
        for directory in ("lib", "lib-xray"):
            p = self.tree / directory / "env.sh"
            original = p.read_text()
            p.write_text(original.replace("sub-report)", "sub-report absent)"))
            self.validate(False)
            p.write_text(original)

    def test_missing_metadata_and_watchdog(self):
        for name in ("metadata/upstream-xray.env", "scripts/watchdog-xray.sh"):
            p = self.tree / name
            original = p.read_text()
            p.unlink()
            self.validate(False)
            p.write_text(original)

    def test_identical_shared_copies_are_compatible(self):
        shutil.copy2(self.tree / "lib-common/sub-report.sh", self.tree / "lib/sub-report.sh")
        self.validate(True)

    def test_duplicate_shared_name(self):
        (self.tree / "lib/sub-report.sh").write_text("# shadow\n")
        self.validate(False)

    def test_manifest_is_not_executed(self):
        (self.tree / "lib/env.sh").write_text(f'SBM_MODULES=(env $(touch "{self.base}/executed"))\n')
        self.validate(False)
        self.assertFalse((self.base / "executed").exists())

    def test_duplicate_manifest_and_missing_sub_report_declaration(self):
        p = self.tree / "lib-xray/env.sh"
        for value in ("XM_MODULES=(env env sub-report)\n", "XM_MODULES=(env)\n"):
            p.write_text(value)
            self.validate(False)

    def test_syntax_error_other_kernel(self):
        p = self.tree / "lib-xray/env.sh"
        p.write_text(p.read_text() + "if then\n")
        self.validate(False)

    def test_fixed_hash_cannot_be_overridden_by_dynamic_endpoint(self):
        bundle = self.base / "bundle"
        bundle.write_text("wrong bundle")
        actual = hashlib.sha256(bundle.read_bytes()).hexdigest()
        code = function("install.sh", "sha256_file") + "\n" + function("install.sh", "verify_bundle")
        code += f'\ncurl() {{ echo {actual}; }}\nPACKAGE_SHA256={"0" * 64}\nverify_bundle "{bundle}"'
        self.assertNotEqual(self.shell(code).returncode, 0)
        self.assertEqual(self.shell(code.replace("0" * 64, actual)).returncode, 0)

    def archive(self):
        archive = self.base / "bundle.tar.gz"
        with tarfile.open(archive, "w:gz") as tar:
            tar.add(self.tree, arcname=self.tree.name)
        return archive

    def update(self, path, *, fallback_tag=None, checksum=None, tag="v1.11.7"):
        archive = self.archive()
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        checksums = self.base / "checksums.txt"
        checksums.write_text((checksum or digest) + "  singbox-manager-v1.11.7.tar.gz\n")
        installer = self.base / "fallback.sh"
        installer.write_text(f'PROJECT_VERSION="{fallback_tag or tag}"\nPACKAGE_SHA256="{digest}"\n')
        code = function(path, "validate_release_tree") + "\n" + function(path, "install_release_bundle")
        code += f'''
REPO_OWNER=test REPO_NAME=test DL_BASE_URL=https://test.invalid
LIB_DIR="{self.target}/lib" BASE_DIR="{self.target}/etc" INSTALL_BIN="{self.target}/entry"
UPSTREAM_ENV="$LIB_DIR/upstream.env" WATCHDOG_TARGET="$BASE_DIR/watchdog.sh"
print_warn() {{ :; }}
print_err() {{ echo "$*" >&2; }}
sanitize_permissions() {{ :; }}
install_atomic() {{ command install -m "$3" "$1" "$2"; }}
sha256_matches() {{ [ "$(sha256sum "$1" | cut -d' ' -f1)" = "$2" ]; }}
download_file() {{ {'return 1' if fallback_tag else f'cp "{checksums}" "$2"'}; }}
download_file_multi() {{
  case "$1" in
    */install.sh) cp "{installer}" "$1" ;;
    *) cp "{archive}" "$1" ;;
  esac
}}
install_release_bundle "{tag}"
'''
        return self.shell(code)

    def test_updaters_write_flat_common_on_success(self):
        for path in INSTALLERS[1:]:
            r = self.update(path)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertTrue((self.target / "lib/sub-report.sh").is_file())

    def test_updaters_reject_wrong_bundle_before_writes(self):
        (self.tree / "VERSION").write_text("v1.11.0\n")
        for path in INSTALLERS[1:]:
            self.assertNotEqual(self.update(path).returncode, 0)
        self.assertEqual(list(self.target.iterdir()), [self.target / "sentinel"])

    def test_updaters_reject_missing_other_kernel_module_before_writes(self):
        (self.tree / "lib-xray/env.sh").write_text("XM_MODULES=(env sub-report missing)\n")
        for path in INSTALLERS[1:]:
            self.assertNotEqual(self.update(path).returncode, 0)
        self.assertEqual(list(self.target.iterdir()), [self.target / "sentinel"])

    def test_updaters_bind_fallback_installer_version(self):
        for path in INSTALLERS[1:]:
            self.assertNotEqual(self.update(path, fallback_tag="v1.11.0").returncode, 0)
        self.assertEqual(list(self.target.iterdir()), [self.target / "sentinel"])
        for path in INSTALLERS[1:]:
            self.assertEqual(self.update(path, fallback_tag="v1.11.7").returncode, 0)

    def test_updaters_reject_malformed_digest_and_tag(self):
        for path in INSTALLERS[1:]:
            for args in ({"checksum": "bad"}, {"checksum": "0" * 64}, {"tag": "../latest"}):
                self.assertNotEqual(self.update(path, **args).returncode, 0)
        self.assertEqual(list(self.target.iterdir()), [self.target / "sentinel"])

    def test_bootstrap_rejects_before_any_install(self):
        (self.tree / "lib-common/sub-report.sh").unlink()
        archive = self.archive()
        code = function("install.sh", "validate_release_tree") + "\n" + function("install.sh", "install_bundle")
        code += f'\nPROJECT_VERSION=v1.11.7\ninstall() {{ touch "{self.base}/write-attempt"; return 99; }}\ninstall_bundle "{archive}"'
        self.assertNotEqual(self.shell(code).returncode, 0)
        self.assertFalse((self.base / "write-attempt").exists())

    def test_bootstrap_wrong_version_does_not_write(self):
        (self.tree / "VERSION").write_text("v1.11.0\n")
        archive = self.archive()
        code = function("install.sh", "validate_release_tree") + "\n" + function("install.sh", "install_bundle")
        code += f'\nPROJECT_VERSION=v1.11.7\ninstall() {{ touch "{self.base}/write-attempt"; return 99; }}\ninstall_bundle "{archive}"'
        self.assertNotEqual(self.shell(code).returncode, 0)
        self.assertFalse((self.base / "write-attempt").exists())

    def test_symlink_rejected(self):
        (self.tree / "lib/alias.sh").symlink_to("env.sh")
        self.validate(False)

    def test_source_sync_rejects_before_storage_or_install(self):
        (self.tree / "VERSION").write_text("v1.11.0\n")
        for path in INSTALLERS[1:]:
            code = function(path, "validate_release_tree") + "\n" + function(path, "sync_project_assets_from_source")
            code += f'\nSOURCE_ROOT="{self.tree}" SCRIPT_VERSION=1.11.7\ninit_storage() {{ touch "{self.base}/write-attempt"; }}\nsync_project_assets_from_source'
            self.assertNotEqual(self.shell(code).returncode, 0)
        self.assertFalse((self.base / "write-attempt").exists())

    def test_preflight_copies_are_identical(self):
        copies = [function(p, "validate_release_tree") for p in INSTALLERS]
        self.assertEqual(copies[0], copies[1])
        self.assertEqual(copies[0], copies[2])

    def test_check_version_preserves_dist_success_and_failure(self):
        project = self.base / "source"
        project.mkdir()
        for name in ("sb.sh", "xm.sh", "mtp.sh", "mh.sh", "VERSION", "README.md", "install.sh"):
            shutil.copy2(ROOT / name, project / name)
        for name in ("lib", "lib-xray", "lib-common", "lib-mihomo", "metadata", "scripts"):
            shutil.copytree(ROOT / name, project / name)
        # Build only in this isolated fixture, never the real dist.
        r = self.shell(f'bash "{project}/scripts/build-release-bundle.sh"')
        self.assertEqual(r.returncode, 0, r.stderr)
        archive = next((project / "dist").glob("*.tar.gz"))
        digest = hashlib.sha256(archive.read_bytes()).hexdigest()
        installer = project / "install.sh"
        installer.write_text(re.sub(r'^PACKAGE_SHA256=".*"$', f'PACKAGE_SHA256="{digest}"', installer.read_text(), flags=re.M))
        # check-version.sh also verifies install.sh.sha256 against install.sh;
        # regenerate it for the rewritten fixture installer.
        installer_digest = hashlib.sha256(installer.read_bytes()).hexdigest()
        (project / "install.sh.sha256").write_text(f"{installer_digest}  install.sh\n")
        (project / "dist/keep.me").write_text("existing artifact")
        before = {str(p.relative_to(project)): p.read_bytes() for p in (project / "dist").rglob("*") if p.is_file()}
        for failure in (None, "hash", "xm", "module"):
            if failure == "hash":
                installer.write_text(installer.read_text().replace(digest, "0" * 64))
            elif failure == "xm":
                (project / "xm.sh").write_text(re.sub(r'^SCRIPT_VERSION=".*"$', 'SCRIPT_VERSION="0.0.0-test-mismatch"', (project / "xm.sh").read_text(), flags=re.M))
            elif failure == "module":
                shutil.copy2(ROOT / "xm.sh", project / "xm.sh")
                (project / "lib-xray/core.sh").unlink()
            r = self.shell(f'bash "{project}/scripts/check-version.sh"')
            self.assertEqual(r.returncode == 0, failure is None, r.stderr)
            if failure == "xm":
                self.assertIn("xm.sh SCRIPT_VERSION", r.stderr)
            after = {str(p.relative_to(project)): p.read_bytes() for p in (project / "dist").rglob("*") if p.is_file()}
            self.assertEqual(before, after)


if __name__ == "__main__":
    unittest.main(verbosity=2)
