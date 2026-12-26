#!/usr/bin/env python3
"""No host services/signals/packages: fake filesystem + mocked package managers.
Run: python3 tests/dependency-uninstall-isolated.py
"""
from pathlib import Path
import hashlib
import importlib.util
import re
import unittest

SOURCE = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('uninstall_fixture', SOURCE / 'tests/uninstall-isolated.py')
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

MOCKS = r'''
print_warn() { printf 'WARN %s\n' "$*" >>"$TRACE"; }
print_info() { printf 'INFO %s\n' "$*" >>"$TRACE"; }
# /tmp itself is outside the fake filesystem, do not treat its mode as fixture mode.
stat() { if [[ "$1 $2" = "-c %u" ]]; then printf "0\n"; elif [[ "$1 $2 $3" = "-c %a /tmp" ]]; then printf "755\n"; else command stat "$@"; fi; }
dependency_pm() { printf '%s' "$PM"; }
dpkg-query() {
  [[ "$1" != -S ]] || { [[ "$PACKAGE_OWNS" = 1 ]]; return; }
  [[ "$1" = -W ]] || return 99
  [[ "$PKG_QUERY_FAIL" = 0 ]] || return 1
  [[ "$INSTALLED" = 1 ]] && printf 'nginx installed\nnginx-common installed\n' || true
}
apt-get() {
  printf 'apt-get %s\n' "$*" >>"$TRACE"
  if [[ "$1" = -s ]]; then
    [[ "$PLAN_FAIL" = 0 ]] || return 1
    printf 'Remv nginx [1.2]\nRemv nginx-common [1.2]\n'
    [[ "$EXTRA" = 0 ]] || printf 'Remv unrelated-website [1.0]\n'
    return 0
  fi
  [[ "$TRANSACTION_FAIL" = 0 ]] || return 1
  [[ "$KEEP_BINARY" = 0 ]] && rm -f "$ROOT/usr/local/bin/nginx" || true
}
apk() {
  printf 'apk %s\n' "$*" >>"$TRACE"
  if [[ "$1" = info ]]; then
    [[ "${2:-}" != --who-owns ]] || { [[ "$PACKAGE_OWNS" = 1 ]]; return; }
    [[ "$PKG_QUERY_FAIL" = 0 ]] || return 1
    [[ "$INSTALLED" = 1 ]] && printf 'nginx\nnginx-common\n' || true
    return 0
  fi
  if [[ " $* " = *' --simulate '* ]]; then
    [[ "$PLAN_FAIL" = 0 ]] || return 1
    printf '(1/2) Purging nginx (1.2)\n(2/2) Purging nginx-common (1.2)\n'
    [[ "$EXTRA" = 0 ]] || printf '(3/3) Purging unrelated-website (1.0)\n'
    return 0
  fi
  [[ "$TRANSACTION_FAIL" = 0 ]] || return 1
  [[ "$KEEP_BINARY" = 0 ]] && rm -f "$ROOT/usr/local/bin/nginx" || true
}
rpm() {
  printf 'rpm %s\n' "$*" >>"$TRACE"
  case "$1" in
    -qf) [[ "$PACKAGE_OWNS" = 1 ]] ;;
    -qa) [[ "$PKG_QUERY_FAIL" = 0 ]] || return 1; [[ "$INSTALLED" = 1 ]] && printf 'nginx\nnginx-common\n' || true ;;
    -e) [[ "$EXTRA" = 0 && "$PLAN_FAIL" = 0 ]] ;;
    *) return 99 ;;
  esac
}
dnf() {
  printf 'dnf %s\n' "$*" >>"$TRACE"
  [[ "$TRANSACTION_FAIL" = 0 ]] || return 1
  [[ "$KEEP_BINARY" = 0 ]] && rm -f "$ROOT/usr/local/bin/nginx" || true
}
yum() { printf 'yum %s\n' "$*" >>"$TRACE"; dnf "$@"; }
PM=apt INSTALLED=1 PKG_QUERY_FAIL=0 EXTRA=0 PLAN_FAIL=0 TRANSACTION_FAIL=0 PACKAGE_OWNS=0 KEEP_BINARY=0
'''

class Fixture(module.Fixture):
    def __init__(self, manager='xray-manager'):
        super().__init__(manager)
        text = (SOURCE / 'lib-common/dependency-ownership.sh').read_text()
        # One substitution pass avoids remapping prefixes inside replacements.
        text = re.sub(r'(?<![a-zA-Z0-9_/])/(?:usr/local|usr/share|usr/lib|lib/systemd|etc|var|root/\.cloudflared|home|proc)(?=/|\b)',
                      lambda m: str(self.root) + m.group(), text)
        self.helpers += '\n' + text + '\n' + MOCKS

    def receipt(self, dep, pm='apt'):
        directory = self.root / 'usr/local/etc/singbox-manager-dependencies'
        directory.mkdir(exist_ok=True)
        directory.chmod(0o700)
        if dep == 'nginx':
            result = self.run(action='dependency_nginx_baseline')
            assert result.returncode == 0, result.stderr
            baseline = result.stdout.strip()
            packages = 'nginx nginx-common'
        else:
            baseline, packages, pm = '-', '-', 'download'
        binary = self.bin / dep
        receipt = directory / dep
        receipt.write_text('\n'.join(['SBM-dependency-v1', self.manager, str(binary),
                                     hashlib.sha256(binary.read_bytes()).hexdigest(), pm, packages, baseline]) + '\n')
        receipt.chmod(0o600)
        return receipt

class DependencyTests(unittest.TestCase):
    def setUp(self):
        self.f = Fixture()
    def tearDown(self):
        self.f.close()
    def run_ok(self, before='', action='dependency_uninstall'):
        p = self.f.run(before, action)
        self.assertEqual(p.returncode, 0, p.stderr + '\n' + self.f.trace)
        return p
    def test_owned_cloud_removed_both_managers(self):
        for manager in ['singbox-manager', 'xray-manager']:
            f = Fixture(manager)
            try:
                receipt = f.receipt('cloudflared')
                p = f.run(action='uninstall_project')
                self.assertEqual(p.returncode, 0, p.stderr+f.trace)
                self.assertFalse((f.bin/'cloudflared').exists(), f.trace)
                self.assertFalse(receipt.exists())
                self.assertFalse(f.base.exists())
            finally: f.close()
    def test_nginx_all_package_managers(self):
        for pm in ['apt', 'apk', 'dnf', 'yum']:
            f = Fixture()
            try:
                receipt = f.receipt('nginx', pm)
                p = f.run(before='PM='+pm, action='dependency_uninstall_one nginx')
                self.assertEqual(p.returncode, 0, p.stderr+f.trace)
                self.assertFalse((f.bin/'nginx').exists(), f.trace)
                self.assertFalse(receipt.exists())
                self.assertNotIn('autoremove', f.trace)
            finally: f.close()
    def test_extra_package_plan_rejected_all_managers(self):
        for pm in ['apt', 'apk', 'dnf', 'yum']:
            f = Fixture()
            try:
                f.receipt('nginx', pm)
                p = f.run(before='PM='+pm+'; EXTRA=1', action='dependency_uninstall_one nginx')
                self.assertEqual(p.returncode, 0, p.stderr+f.trace)
                self.assertTrue((f.bin/'nginx').exists())
                self.assertIn('包卸载模拟/依赖检查', f.trace)
            finally: f.close()
    def test_sibling_keeps_receipt(self):
        receipt = self.f.receipt('cloudflared')
        (self.f.root/'usr/local/etc/singbox-manager').mkdir()
        self.run_ok()
        self.assertTrue(receipt.exists())
        self.assertTrue((self.f.bin/'cloudflared').exists())
        self.assertIn('另一管理器', self.f.trace)
    def test_legacy_noninteractive_retained(self):
        self.run_ok()
        self.assertTrue((self.f.bin/'cloudflared').exists())
        self.assertTrue((self.f.bin/'nginx').exists())
        self.assertIn('未取得独立交互确认', self.f.trace)
    def test_legacy_confirm_after_checks(self):
        self.run_ok('dependency_legacy_confirm() { echo CONFIRM >>"$TRACE"; return 0; }')
        self.assertFalse((self.f.bin/'cloudflared').exists(), self.f.trace)
        self.assertFalse((self.f.bin/'nginx').exists(), self.f.trace)
    def test_legacy_site_never_prompted(self):
        path = self.f.root/'etc/nginx/sites-enabled'
        path.mkdir(parents=True)
        (path/'third-party').write_text('server { root /srv/website; }')
        self.run_ok('dependency_legacy_confirm() { echo CONFIRM >>"$TRACE"; return 0; }', 'dependency_uninstall_one nginx')
        self.assertTrue((self.f.bin/'nginx').exists())
        self.assertNotIn('CONFIRM', self.f.trace)
        self.assertIn('旧版无站点基线', self.f.trace)
    def test_changed_site_retained(self):
        path=self.f.root/'etc/nginx'; path.mkdir()
        (path/'nginx.conf').write_text('default')
        self.f.receipt('nginx')
        (path/'nginx.conf').write_text('custom website')
        self.run_ok(action='dependency_uninstall_one nginx')
        self.assertTrue((self.f.bin/'nginx').exists())
        self.assertIn('站点配置/网页已变化', self.f.trace)
    def test_external_tunnel_config_retained(self):
        self.f.receipt('cloudflared')
        (self.f.root/'etc/cloudflared').mkdir()
        self.run_ok(action='dependency_uninstall_one cloudflared')
        self.assertTrue((self.f.bin/'cloudflared').exists())
        self.assertIn('外部隧道配置', self.f.trace)
    def test_external_process_retained_without_signal(self):
        self.f.receipt('cloudflared')
        self.f.process(self.f.bin/'cloudflared', ['cloudflared', 'tunnel', 'run'])
        self.run_ok(action='dependency_uninstall_one cloudflared')
        self.assertTrue((self.f.bin/'cloudflared').exists())
        self.assertNotIn('kill ', self.f.trace)
    def test_external_service_retained(self):
        self.f.receipt('cloudflared')
        (self.f.root/'etc/systemd/system/other.service').write_text('ExecStart=/usr/local/bin/cloudflared tunnel')
        self.run_ok(action='dependency_uninstall_one cloudflared')
        self.assertIn('外部服务', self.f.trace)
        self.assertTrue((self.f.bin/'cloudflared').exists())
    def test_binary_changed_retained(self):
        self.f.receipt('cloudflared')
        (self.f.bin/'cloudflared').write_text('foreign update')
        self.run_ok(action='dependency_uninstall_one cloudflared')
        self.assertIn('二进制与安装凭据不符', self.f.trace)
    def test_receipt_symlink_retained(self):
        r=self.f.receipt('cloudflared'); target=self.f.root/'target'; r.rename(target); r.symlink_to(target)
        self.run_ok(action='dependency_uninstall_one cloudflared')
        self.assertTrue((self.f.bin/'cloudflared').exists())
        self.assertIn('凭据损坏', self.f.trace)
    def test_receipt_writable_retained(self):
        self.f.receipt('cloudflared').chmod(0o666)
        self.run_ok(action='dependency_uninstall_one cloudflared')
        self.assertTrue((self.f.bin/'cloudflared').exists())
    def test_package_owned_cloud_retained(self):
        self.f.receipt('cloudflared')
        self.run_ok('PACKAGE_OWNS=1', 'dependency_uninstall_one cloudflared')
        self.assertTrue((self.f.bin/'cloudflared').exists())
        self.assertIn('属于系统包', self.f.trace)
    def test_package_failure_no_false_success(self):
        self.f.receipt('nginx')
        self.run_ok('TRANSACTION_FAIL=1', 'dependency_uninstall_one nginx')
        self.assertNotIn('nginx 已通过', self.f.trace)
        self.assertTrue((self.f.bin/'nginx').exists())
    def test_package_left_binary_no_false_success(self):
        self.f.receipt('nginx')
        self.run_ok('KEEP_BINARY=1', 'dependency_uninstall_one nginx')
        self.assertIn('仍存在可执行文件', self.f.trace)
        self.assertNotIn('nginx 已通过', self.f.trace)
    def test_preexisting_cloud_not_claimed(self):
        p=self.f.run(action='dependency_cloud_claimable')
        self.assertNotEqual(p.returncode, 0)
    def test_new_cloud_claim_and_atomic_receipt(self):
        (self.f.bin/'cloudflared').unlink()
        self.run_ok(action='dependency_cloud_claimable; printf test >"$CLOUDFLARED_BIN"; dependency_receipt_write cloudflared "$CLOUDFLARED_BIN" download - -; dependency_cloud_claimable')
        self.assertTrue((self.f.root/'usr/local/etc/singbox-manager-dependencies/cloudflared').exists())
    def test_nginx_package_query_failure(self):
        self.f.receipt('nginx')
        self.run_ok('PKG_QUERY_FAIL=1', 'dependency_uninstall_one nginx')
        self.assertTrue((self.f.bin/'nginx').exists())
        self.assertIn('无法查询安装包', self.f.trace)

    def test_permissions_probe_failure_retains(self):
        self.f.receipt('cloudflared')
        self.run_ok('stat() { return 1; }', 'dependency_uninstall_one cloudflared')
        self.assertTrue((self.f.bin/'cloudflared').exists())
        self.assertIn('路径/权限', self.f.trace)
    def test_package_probe_failure_without_pipefail(self):
        p=self.f.run('set +o pipefail; PKG_QUERY_FAIL=1', 'dependency_nginx_packages apt')
        self.assertNotEqual(p.returncode, 0)
    def test_lock_contention_retains(self):
        self.f.receipt('cloudflared')
        lock=self.f.root/'usr/local/etc/singbox-manager-dependencies/.transaction'; lock.mkdir()
        self.run_ok()
        self.assertTrue((self.f.bin/'cloudflared').exists())
        self.assertTrue(lock.exists())
        self.assertIn('操作锁已存在', self.f.trace)
    def test_transaction_releases_failure_lock(self):
        p=self.f.run(action='dependency_transaction false')
        self.assertNotEqual(p.returncode, 0)
        self.assertFalse((self.f.root/'usr/local/etc/singbox-manager-dependencies/.transaction').exists())
    def test_receipt_survives_first_manager_last_can_remove(self):
        receipt=self.f.receipt('cloudflared')
        receipt.write_text(receipt.read_text().replace('xray-manager\n', 'singbox-manager\n', 1))
        self.run_ok(action='dependency_uninstall_one cloudflared')
        self.assertFalse((self.f.bin/'cloudflared').exists(), self.f.trace)
    def test_vendor_service_modified_retained(self):
        path=self.f.root/'usr/lib/systemd/system/nginx.service'; path.parent.mkdir(parents=True)
        path.write_text('ExecStart=/usr/sbin/nginx')
        self.f.receipt('nginx')
        path.write_text('ExecStart=/usr/sbin/nginx -c /srv/customer.conf')
        self.run_ok(action='dependency_uninstall_one nginx')
        self.assertTrue((self.f.bin/'nginx').exists())
        self.assertIn('站点配置/网页已变化', self.f.trace)
    def test_active_system_nginx_is_retained(self):
        self.f.receipt('nginx')
        self.f.process(self.f.bin/'nginx', ['nginx', '-g', 'daemon on;'])
        self.run_ok(action='dependency_uninstall_one nginx')
        self.assertTrue((self.f.bin/'nginx').exists())
        self.assertNotIn('kill ', self.f.trace)
        self.assertNotIn('apt-get ', self.f.trace)
    def test_external_service_symlink_detected(self):
        self.f.receipt('cloudflared')
        target=self.f.root/'external.service'; target.write_text('ExecStart=cloudflared tunnel run')
        (self.f.root/'etc/systemd/system/linked.service').symlink_to(target)
        self.run_ok(action='dependency_uninstall_one cloudflared')
        self.assertTrue((self.f.bin/'cloudflared').exists())
        self.assertIn('外部服务', self.f.trace)

    def load_installer(self):
        text=(SOURCE/self.f.module/'install.sh').read_text()
        text=text[text.index('install_cloudflared_candidate() {'):text.index('\ninstall_cloudflared_bin() {')]
        self.f.helpers += '\n'+text+'\n'+r'''
mktemp() { command mktemp "$ROOT/temp.XXXXXX"; }
download_file_multi() { printf 'new downloaded binary' >"$1"; }
install_atomic() { command cp "$1" "$2"; command chmod "$3" "$2"; }
ensure_binary_runs() { return 0; }
cloudflared_runtime_version_ok() { return 0; }
'''
    def test_cloud_installer_new_records_both(self):
        for manager in ['singbox-manager', 'xray-manager']:
            self.f.close(); self.f=Fixture(manager); self.load_installer()
            (self.f.bin/'cloudflared').unlink()
            self.run_ok(action='install_cloudflared_candidate 1 "" runtime fake')
            self.assertTrue((self.f.root/'usr/local/etc/singbox-manager-dependencies/cloudflared').exists())
    def test_cloud_installer_preexisting_not_adopted(self):
        self.load_installer()
        self.run_ok(action='install_cloudflared_candidate 1 "" runtime fake')
        self.assertFalse((self.f.root/'usr/local/etc/singbox-manager-dependencies/cloudflared').exists())
    def test_cloud_installer_owned_updates_receipt(self):
        r=self.f.receipt('cloudflared'); self.load_installer()
        old=r.read_text()
        self.run_ok(action='install_cloudflared_candidate 1 "" runtime fake')
        self.assertNotEqual(r.read_text(), old)
        self.run_ok(action='dependency_uninstall_one cloudflared')
        self.assertFalse((self.f.bin/'cloudflared').exists(), self.f.trace)
    def load_nginx_cleanup(self):
        text = (SOURCE / 'lib-xray/nginx.sh').read_text()
        service = (SOURCE / 'lib-xray/service.sh').read_text()
        reader = service[service.index('read_pid_file() {'):service.index('\npid_matches_binary() {')]
        self.f.helpers += '\n' + self.f.map(reader + '\n' + text) + '\n' + r'''
# All signals target the fixture proc tree, never the host process table.
kill() {
  printf 'kill %s\n' "$*" >>"$TRACE"
  [[ "$2" = 4242 ]] || return 99
  case "$1" in
    -0) [[ -d "$ROOT/proc/4242" ]] ;;
    -QUIT) command rm -rf "$ROOT/proc/4242" ;;
    *) return 99 ;;
  esac
}
'''
    def test_nginx_cleanup_has_no_install_start_or_render_surface(self):
        self.load_nginx_cleanup()
        (self.f.bin / 'nginx').unlink()
        site = self.f.root / 'var/www'
        site.mkdir(parents=True)
        (site / 'customer.html').write_text('site')
        self.run_ok(action='''
for fn in nginx_installed nginx_install nginx_install_locked nginx_start nginx_render_conf nginx_test_conf; do
  if declare -F "$fn" >/dev/null; then exit 81; fi
done
nginx_stop
''')
        self.assertFalse((self.f.bin / 'nginx').exists())
        self.assertFalse((self.f.root / 'usr/local/etc/singbox-manager-dependencies/nginx').exists())
        self.assertEqual((site / 'customer.html').read_text(), 'site')
        self.assertFalse(self.f.trace, self.f.trace)
    def test_nginx_cleanup_stops_only_exact_owned_master(self):
        self.load_nginx_cleanup()
        pidfile = self.f.base / 'nginx.pid'
        process = self.f.process(self.f.bin / 'nginx',
            [f'nginx: master process nginx -c {self.f.base}/nginx.conf'], pidfile)
        binary_before = (self.f.bin / 'nginx').read_bytes()
        self.run_ok(action='nginx_stop')
        self.assertIn('kill -QUIT 4242', self.f.trace)
        self.assertFalse(process.exists())
        self.assertFalse(pidfile.exists())
        self.assertEqual((self.f.bin / 'nginx').read_bytes(), binary_before)
        self.assertNotIn('apt-get ', self.f.trace)
        self.assertNotIn('apk ', self.f.trace)
    def test_nginx_cleanup_retains_system_prefix_collision_and_reused_pid(self):
        for kind in ['system', 'prefix-collision', 'wrong-executable', 'reused-pid']:
            with self.subTest(kind=kind):
                self.f.close()
                self.f = Fixture()
                self.load_nginx_cleanup()
                pidfile = self.f.base / 'nginx.pid'
                title = f'nginx: master process nginx -c {self.f.base}/nginx.conf'
                binary = self.f.bin / 'nginx'
                if kind == 'system':
                    title = 'nginx: master process nginx -c /etc/nginx/nginx.conf'
                elif kind == 'prefix-collision':
                    title += '.other'
                elif kind == 'wrong-executable':
                    binary = self.f.bin / 'cloudflared'
                process = self.f.process(binary, [title], pidfile)
                before = ''
                if kind == 'reused-pid':
                    # Race between the first start-time capture and final check.
                    before = r'''
eval "$(declare -f uninstall_process_owned | sed '1s/uninstall_process_owned/original_owned/')"
uninstall_process_owned() {
  original_owned "$@" || return 1
  printf '4242 (other) S 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 999\n' >"$ROOT/proc/4242/stat"
}
'''
                self.run_ok(before, 'nginx_stop')
                self.assertTrue(process.exists())
                self.assertTrue(pidfile.exists())
                self.assertNotIn('kill -QUIT', self.f.trace)
                self.assertNotIn('kill -TERM', self.f.trace)
                self.assertNotIn('apt-get ', self.f.trace)
                self.assertNotIn('apk ', self.f.trace)

if __name__ == '__main__':
    unittest.main(verbosity=2)
