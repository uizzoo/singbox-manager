#!/usr/bin/env python3
"""Isolated uninstall regression tests. No host service calls, signals or deletes.

Run: python3 tests/uninstall-isolated.py
Only the uninstall section is loaded. Literal installation and /proc paths are
mapped to a private TemporaryDirectory; destructive commands enforce that root.
No production test-root override is introduced.
"""
from pathlib import Path
import os
import subprocess
import tempfile
import unittest

SOURCE = Path(__file__).resolve().parents[1]

MOCKS = r'''
set -euo pipefail
print_err() { printf 'ERR %s\n' "$*" >>"$TRACE"; }
print_ok() { printf 'OK %s\n' "$*" >>"$TRACE"; }
confirm_yes() { return 0; }
command_exists() { command -v "$1" >/dev/null; }
systemd_available() { [[ "$INIT" = systemd ]]; }
openrc_available() { [[ "$INIT" = openrc ]]; }
stat() { if [[ "$1 $2" = '-c %u' ]]; then printf '0\n'; else command stat "$@"; fi; }
readlink() { [[ " $* " != *' -m '* ]] || { echo 'readlink -m forbidden' >&2; return 99; }; command readlink "$@"; }
rm() {
  printf 'rm %s\n' "$*" >>"$TRACE"
  local arg
  for arg in "$@"; do
    [[ "$arg" = -* ]] && continue
    [[ "$arg" = "$ROOT/"* ]] || { echo "UNSAFE RM $arg" >&2; return 99; }
  done
  [[ "$FAIL_RM" = 0 ]] || return 1
  command rm "$@"
}
sleep() { :; }
kill() {
  printf 'kill %s\n' "$*" >>"$TRACE"
  [[ "$1" = -TERM && "$2" = 4242 ]] || return 99
  case "$PROCESS_MODE" in
    exit) command rm -rf "$ROOT/proc/4242" ;;
    reuse) printf '4242 (other) S 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 999\n' >"$ROOT/proc/4242/stat" ;;
    fail) return 1 ;;
  esac
}
systemctl() {
  printf 'systemctl %s\n' "$*" >>"$TRACE"
  if [[ "$1" = show ]]; then
    local file="$ROOT/etc/systemd/system/$5"
    case "$3" in
      LoadState) [[ ! -f "$file" ]] && echo not-found || echo loaded ;;
      FragmentPath) echo "$file" ;;
      DropInPaths) printf '%s' "$DROPINS" ;;
      ActiveState) [[ "$ACTIVE" = 0 ]] && echo inactive || echo active ;;
      *) return 99 ;;
    esac
    return 0
  fi
  [[ "$FAIL_SYSTEMCTL" != "$1" ]] || return 1
  if [[ "$1" = stop && "$2" = "$SERVICE_NAME.service" ]]; then ACTIVE=0; fi
}
rc-service() {
  printf 'rc-service %s\n' "$*" >>"$TRACE"
  [[ "$FAIL_RC" = 0 ]] || return 1
  [[ "$2" != status ]] || return 1
}
rc-update() { printf 'rc-update %s\n' "$*" >>"$TRACE"; [[ "$FAIL_RC_UPDATE" = 0 ]]; }
crontab() {
  printf 'crontab %s\n' "$*" >>"$TRACE"
  if [[ "$1" = -l ]]; then
    [[ "$FAIL_CRON_READ" = 0 ]] || { echo 'permission denied'; return 1; }
    command cat "$ROOT/cron"
  else
    [[ "$FAIL_CRON_WRITE" = 0 ]] || return 1
    command cat >"$ROOT/cron"
  fi
}
release_lock() {
  printf 'unlock\n' >>"$TRACE"
  if [[ -n "${LOCK_FD:-}" ]]; then flock -u "$LOCK_FD"; eval "exec ${LOCK_FD}>&-"; fi
  LOCK_HELD=false
}
INIT=none ACTIVE=0 FAIL_SYSTEMCTL='' FAIL_RC=0 FAIL_RC_UPDATE=0
FAIL_CRON_READ=0 FAIL_CRON_WRITE=0 FAIL_RM=0 PROCESS_MODE=exit DROPINS=''
PROJECT_NAME=test LOCK_HELD=false LOCK_FD='' LOCK_TIMEOUT=1
'''.replace('\\u00024', '$')


class Fixture:
    def __init__(self, manager):
        self.tmp = tempfile.TemporaryDirectory(prefix='uninstall-isolated-')
        self.root = Path(self.tmp.name)
        self.manager = manager
        self.xray = manager == 'xray-manager'
        self.core = 'xray' if self.xray else 'sing-box'
        self.cli = 'xm' if self.xray else 'sbm'
        self.module = 'lib-xray' if self.xray else 'lib'
        self.base = self.root / 'usr/local/etc' / manager
        self.lib = self.root / 'usr/local/lib' / manager
        self.bin = self.root / 'usr/local/bin'
        for p in [self.base / 'runtime', self.base / 'logs', self.lib,
                  self.bin, self.root / 'etc/systemd/system', self.root / 'etc/init.d',
                  self.root / 'proc/self']:
            p.mkdir(parents=True, exist_ok=True)
        for p in [self.base / 'config.json', self.base / '.lock', self.root / 'proc/self/stat',
                  self.root / 'proc/self/mountinfo', self.root / 'cron', self.root / 'trace']:
            p.write_text('')
        self.lib.joinpath('env.sh').write_text('fixture\n')
        for name in [self.core, 'cloudflared', 'tuic-server', 'hysteria', 'python3', 'darkhttpd', 'nginx']:
            p = self.bin / name
            p.write_text('#!/bin/sh\nexit 99\n')
            p.chmod(0o755)
        self.bin.joinpath(self.cli).write_text('if ! '+('xm' if self.xray else 'sbm')+'_load_all; then\n')
        self.sibling = self.root / 'usr/local/etc/sibling-manager'
        self.sibling.mkdir()
        self.sibling.joinpath('keep').write_text('keep')
        original = (SOURCE / self.module / 'install.sh').read_text()
        self.helpers = self.map(original[original.index('# Uninstall deliberately'):])
        self.variables = '\n'.join(f'{k}={str(v)!r}' for k, v in {
            'ROOT': self.root, 'TRACE': self.root / 'trace', 'BASE_DIR': self.base,
            'LIB_DIR': self.lib, 'INSTALL_BIN': self.bin / self.cli,
            'CONFIG_FILE': self.base / 'config.json', 'RUNTIME_DIR': self.base / 'runtime',
            'PID_FILE': self.base / 'runtime' / (self.core+'.pid'),
            'LOCK_FILE': self.base / '.lock', 'LOCK_DIR_FALLBACK': self.base / '.lock.d',
            'WATCHDOG_TARGET': self.base / 'watchdog.sh', 'SERVICE_NAME': manager,
            'WATCHDOG_SERVICE_NAME': manager+'-watchdog', 'WATCHDOG_TIMER_NAME': manager+'-watchdog.timer',
            'SYSTEMD_SERVICE_FILE': self.root / 'etc/systemd/system' / (manager+'.service'),
            'SYSTEMD_WATCHDOG_SERVICE_FILE': self.root / 'etc/systemd/system' / (manager+'-watchdog.service'),
            'SYSTEMD_WATCHDOG_TIMER_FILE': self.root / 'etc/systemd/system' / (manager+'-watchdog.timer'),
            'OPENRC_SERVICE_FILE': self.root / 'etc/init.d' / manager,
            'SINGBOX_BIN': self.bin / self.core, 'XRAY_BIN': self.bin / self.core,
            'TUIC_BIN': self.bin / 'tuic-server', 'HYSTERIA_BIN': self.bin / 'hysteria',
            'CLOUDFLARED_BIN': self.bin / 'cloudflared',
            'TUIC_PID_FILE': self.base / 'runtime/tuic.pid',
            'HYSTERIA_PID_FILE': self.base / 'runtime/hysteria.pid',
        }.items())

    def map(self, text):
        # Replace longer prefixes first. /proc is always fake, including self.
        for prefix in ['/usr/local', '/etc/systemd', '/etc/init.d', '/proc']:
            text = text.replace(prefix, str(self.root)+prefix)
        return text.replace('"$EUID" = 0', '"$TEST_EUID" = 0')

    def run(self, before='', action='uninstall_project'):
        script = self.variables + '\nTEST_EUID=0\n' + MOCKS + '\n' + self.helpers + '\n' + before + '\n' + action + '\n'
        p = self.root / 'run.sh'
        p.write_text(script)
        return subprocess.run(['bash', '--noprofile', '--norc', str(p)], text=True,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env={**os.environ, 'PATH': str(self.bin)+':'+os.environ['PATH']}, timeout=10)

    @property
    def trace(self):
        return (self.root / 'trace').read_text()

    def process(self, binary=None, args=None, pidfile=None):
        p = self.root / 'proc/4242'
        p.mkdir(exist_ok=True)
        (p / 'fd').mkdir(exist_ok=True)
        binary = binary or self.bin / self.core
        (p / 'exe').symlink_to(binary)
        (p / 'stat').write_text('4242 (fixture) S '+'0 '*18+'123\n')
        (p / 'cmdline').write_bytes(b'\0'.join(str(a).encode() for a in (args or [binary, 'run', '-c', self.base / 'config.json']))+b'\0')
        (pidfile or self.base / 'runtime' / (self.core+'.pid')).write_text('4242\n')
        return p

    def systemd(self):
        unit = self.root / 'etc/systemd/system'
        (unit / (self.manager+'.service')).write_text(f'ExecStart={self.bin/self.core} run -c {self.base}/config.json\n')
        (unit / (self.manager+'-watchdog.service')).write_text(f'ExecStart={self.base}/watchdog.sh\n')
        (unit / (self.manager+'-watchdog.timer')).write_text(f'Unit={self.manager}-watchdog.service\n')

    def close(self):
        self.tmp.cleanup()


class UninstallTests(unittest.TestCase):
    def each(self, fn):
        for manager in ['singbox-manager', 'xray-manager']:
            with self.subTest(manager=manager):
                f = Fixture(manager)
                try:
                    fn(f)
                finally:
                    f.close()

    def assert_success(self, f, result):
        self.assertEqual(result.returncode, 0, result.stderr+'\n'+f.trace)
        self.assertFalse(f.base.exists())
        self.assertFalse(f.lib.exists())
        self.assertFalse((f.bin / f.cli).exists())
        self.assertTrue((f.sibling / 'keep').exists())
        for binary in [f.core, 'cloudflared', 'tuic-server', 'hysteria', 'nginx']:
            self.assertTrue((f.bin / binary).exists(), binary)
        self.assertIn('OK ', f.trace)

    def assert_failure(self, f, result, untouched=True):
        self.assertNotEqual(result.returncode, 0, f.trace)
        self.assertNotIn('OK ', f.trace)
        self.assertTrue(f.base.exists())
        if untouched:
            self.assertNotIn('rm ', f.trace)

    def test_no_init_success_shared_files_preserved(self):
        self.each(lambda f: self.assert_success(f, f.run()))

    def test_all_unsafe_configured_paths_rejected(self):
        def check(f):
            for value in ['', '/', '/etc', '/usr', '/tmp', str(f.base)+'/..', str(f.base)+'-sibling']:
                r = f.run('BASE_DIR='+repr(value))
                self.assert_failure(f, r)
        self.each(check)

    def test_symlink_base_rejected(self):
        def check(f):
            for child in [f.base / 'runtime', f.base / 'logs']:
                child.rmdir()
            for child in list(f.base.iterdir()):
                child.unlink()
            f.base.rmdir()
            f.base.symlink_to(f.sibling, target_is_directory=True)
            self.assert_failure(f, f.run())
            self.assertTrue((f.sibling / 'keep').exists())
        self.each(check)

    def test_mount_under_base_rejected(self):
        def check(f):
            (f.root / 'proc/self/mountinfo').write_text(f'1 2 0:1 / {f.base}/mounted rw - tmpfs tmpfs rw\n')
            self.assert_failure(f, f.run())
        self.each(check)

    def test_malformed_pid_rejected(self):
        def check(f):
            (f.base / 'runtime' / (f.core+'.pid')).write_text('1\n')
            self.assert_failure(f, f.run())
        self.each(check)

    def test_foreign_binary_pid_not_signalled(self):
        def check(f):
            f.process(binary=f.bin / 'nginx')
            self.assert_failure(f, f.run())
            self.assertNotIn('kill ', f.trace)
        self.each(check)

    def test_sibling_config_pid_not_signalled(self):
        def check(f):
            f.process(args=[f.bin / f.core, 'run', '-c', str(f.base)+'/config.json.other'])
            self.assert_failure(f, f.run())
            self.assertNotIn('kill ', f.trace)
        self.each(check)

    def test_systemd_stop_precedes_signals(self):
        def check(f):
            f.systemd(); f.process()
            self.assert_success(f, f.run('INIT=systemd'))
            self.assertLess(f.trace.index('systemctl stop '+f.manager+'.service'), f.trace.index('kill -TERM'))
        self.each(check)

    def test_systemd_stop_failure_prevents_signals_and_removal(self):
        def check(f):
            f.systemd(); f.process()
            self.assert_failure(f, f.run('INIT=systemd FAIL_SYSTEMCTL=stop'))
            self.assertNotIn('kill ', f.trace)
        self.each(check)

    def test_systemd_disable_failure(self):
        def check(f):
            f.systemd()
            self.assert_failure(f, f.run('INIT=systemd FAIL_SYSTEMCTL=disable'))
        self.each(check)

    def test_systemd_dropin_refused(self):
        def check(f):
            f.systemd()
            self.assert_failure(f, f.run('INIT=systemd DROPINS=foreign.conf'))
            self.assertNotIn('systemctl stop ', f.trace)
        self.each(check)

    def test_systemd_reload_failure_no_false_success(self):
        def check(f):
            f.systemd()
            self.assert_failure(f, f.run('INIT=systemd FAIL_SYSTEMCTL=daemon-reload'), untouched=False)
        self.each(check)

    def test_resistant_process_preserves_pid_and_files(self):
        def check(f):
            f.process()
            self.assert_failure(f, f.run('PROCESS_MODE=stay'))
            self.assertTrue((f.base / 'runtime' / (f.core+'.pid')).exists())
            self.assertEqual(f.trace.count('kill '), 1)
        self.each(check)

    def test_reused_pid_never_sigkilled(self):
        def check(f):
            f.process()
            self.assert_failure(f, f.run('PROCESS_MODE=reuse'))
            self.assertEqual(f.trace.count('kill '), 1)
            self.assertFalse(any(line.split()[:2] == ['kill', '-9'] for line in f.trace.splitlines()), f.trace)
        self.each(check)

    def test_http_exact_directory_required(self):
        def check(f):
            f.process(binary=f.bin / 'python3', args=['python3', '-m', 'http.server', '8000', '--bind', '127.0.0.1', '--directory', str(f.base)+'/sub-sibling'], pidfile=f.base/'runtime/sub-http.pid')
            self.assert_failure(f, f.run())
            self.assertNotIn('kill ', f.trace)
        self.each(check)

    def test_http_owned_process_stops(self):
        def check(f):
            f.process(binary=f.bin / 'python3', args=['python3', '-m', 'http.server', '8000', '--bind', '127.0.0.1', '--directory', f.base/'sub'], pidfile=f.base/'runtime/sub-http.pid')
            self.assert_success(f, f.run())
        self.each(check)

    def test_cloud_requires_owned_log(self):
        def check(f):
            p = f.process(binary=f.bin/'cloudflared', args=['cloudflared', 'tunnel', '--no-autoupdate'], pidfile=f.base/'runtime/node.pid')
            (p/'fd/1').symlink_to(f.sibling/'foreign.cloudflared.log')
            self.assert_failure(f, f.run())
            self.assertNotIn('kill ', f.trace)
        self.each(check)

    def test_cloud_owned_log_stops(self):
        def check(f):
            p = f.process(binary=f.bin/'cloudflared', args=['cloudflared', 'tunnel', '--no-autoupdate'], pidfile=f.base/'runtime/node.pid')
            (p/'fd/1').symlink_to(f.base/'logs/node.cloudflared.log')
            self.assert_success(f, f.run())
        self.each(check)

    def test_orphan_reference_aborts(self):
        def check(f):
            f.process()
            (f.base/'runtime'/ (f.core+'.pid')).unlink()
            self.assert_failure(f, f.run())
            self.assertNotIn('kill ', f.trace)
        self.each(check)

    def test_cron_exact_entry_only(self):
        def check(f):
            (f.root/'cron').write_text(f'* * * * * {f.base}/watchdog.sh >/dev/null 2>&1\n0 1 * * * echo unrelated\n')
            self.assert_success(f, f.run())
            self.assertEqual((f.root/'cron').read_text(), '0 1 * * * echo unrelated\n')
        self.each(check)

    def test_cron_ambiguous_entry_and_read_failure(self):
        def check(f):
            (f.root/'cron').write_text(f'* * * * * {f.base}/watchdog.sh-sibling\n')
            self.assert_failure(f, f.run())
            self.assert_failure(f, f.run('FAIL_CRON_READ=1'))
        self.each(check)

    def test_rm_failure_no_false_success(self):
        self.each(lambda f: self.assert_failure(f, f.run('FAIL_RM=1'), untouched=False))

    def test_openrc_success(self):
        def check(f):
            (f.root/'etc/init.d'/f.manager).write_text(f'command="{f.bin/f.core}"\ncommand_args="run -c {f.base}/config.json"\n')
            f.process()
            self.assert_success(f, f.run('INIT=openrc'))
            self.assertLess(f.trace.index('rc-service '+f.manager+' stop'), f.trace.index('kill -TERM'))
        self.each(check)

    def test_openrc_stop_failure(self):
        def check(f):
            (f.root/'etc/init.d'/f.manager).write_text(f'command="{f.bin/f.core}"\ncommand_args="run -c {f.base}/config.json"\n')
            self.assert_failure(f, f.run('INIT=openrc FAIL_RC=1'))
        self.each(check)

    def test_nginx_resistant_master_keeps_pid(self):
        f = Fixture('xray-manager')
        try:
            f.process(binary=f.bin/'nginx', args=[f'nginx: master process nginx -c {f.base}/nginx.conf'], pidfile=f.base/'nginx.pid')
            self.assert_failure(f, f.run('PROCESS_MODE=stay'))
            self.assertTrue((f.base/'nginx.pid').exists())
        finally:
            f.close()

    def test_nginx_foreign_config_not_signalled(self):
        f = Fixture('xray-manager')
        try:
            f.process(binary=f.bin/'nginx', args=[f'nginx: master process nginx -c {f.sibling}/nginx.conf'], pidfile=f.base/'nginx.pid')
            self.assert_failure(f, f.run())
            self.assertNotIn('kill ', f.trace)
        finally:
            f.close()

    def test_watchdog_missing_installation_and_tombstone_no_writes(self):
        def check(f):
            script = (SOURCE/'scripts'/('watchdog-xray.sh' if f.xray else 'watchdog.sh')).read_text()
            functions = script[script.index('watchdog_installation_present()'):script.index('\nrequire_root', script.index('watchdog_installation_present()'))]
            for before in ['command rm -f "$CONFIG_FILE"', ': >"$BASE_DIR/.uninstalling"']:
                r = f.run(before, functions+'\nif watchdog_try_acquire_lock; then exit 99; fi\n[[ ! -e "$LOCK_DIR_FALLBACK" ]]')
                self.assertEqual(r.returncode, 0, r.stderr)
            self.assertNotIn('init_storage\nsanitize_permissions\n# 拿不到锁', script)
            self.assertLess(script.index('if ! watchdog_try_acquire_lock; then'), script.rindex('\ninit_storage\n'))
        self.each(check)

    def test_stale_pid_and_supervisor_exited_pid(self):
        def check(f):
            (f.base/'runtime'/ (f.core+'.pid')).write_text('4242\n')
            self.assert_success(f, f.run())
        self.each(check)
        def stopped(f):
            f.process(); f.systemd()
            self.assert_success(f, f.run('INIT=systemd', 'systemctl_original="$(declare -f systemctl)"\neval "${systemctl_original/systemctl ()/systemctl_mock ()}"\nsystemctl() { systemctl_mock "$@" || return; if [[ "$1" = stop && "$2" = "$SERVICE_NAME.service" ]]; then command rm -rf "$ROOT/proc/4242"; fi; }\nuninstall_project'))
            self.assertNotIn('kill ', f.trace)
        self.each(stopped)

    def test_invalid_large_and_multiline_pids(self):
        def check(f):
            for pid in ['0', '-1', '2147483648', '999999999999999999999999999', '4242\n4243']:
                (f.base/'runtime'/ (f.core+'.pid')).write_text(pid+'\n')
                self.assert_failure(f, f.run())
        self.each(check)

    def test_conflicting_config_args_refused(self):
        def check(f):
            f.process(args=[f.bin/f.core, 'run', '-c', f.base/'config.json', '-c', f.sibling/'config.json'])
            self.assert_failure(f, f.run())
            self.assertNotIn('kill ',f.trace)
        self.each(check)

    def test_zombie_refused_without_signal(self):
        def check(f):
            p=f.process()
            (p/'stat').write_text('4242 (fixture) Z '+'0 '*18+'123\n')
            self.assert_failure(f, f.run())
            self.assertNotIn('kill ', f.trace)
        self.each(check)

    def test_duplicate_cloud_pid_signalled_once(self):
        def check(f):
            p=f.process(binary=f.bin/'cloudflared', args=['cloudflared','tunnel'], pidfile=f.base/'runtime/node.pid')
            (p/'fd/1').symlink_to(f.base/'logs/node.cloudflared.log')
            (f.base/'runtime/node-alias.pid').write_text('4242\n')
            self.assert_success(f, f.run())
            self.assertEqual(f.trace.count('kill '), 1)
        self.each(check)

    def test_watchdog_removed_while_network_wait_never_continues(self):
        def check(f):
            script=(SOURCE/'scripts'/('watchdog-xray.sh' if f.xray else 'watchdog.sh')).read_text()
            functions=script[script.index('watchdog_installation_present()'):script.index('\nrequire_root',script.index('watchdog_installation_present()'))]
            ensure=script[script.index('ensure_argo_nodes() {'):script.index('\n# 5.4',script.index('ensure_argo_nodes() {'))]
            protocol='vless-ws-argo' if f.xray else 'vless-argo'
            action=functions+'\n'+ensure+f'\nnode_meta_bulk() {{ printf "node\\t{protocol}\\t1234\\ttemp\\n"; }}\n'+r'''
NODES_FILE="$BASE_DIR/nodes.json"
: >"$NODES_FILE"
read_pid_file() { return 1; }
read_restart_count() { echo 0; }
node_value() { echo 0; }
print_warn() { :; }
start_temp_tunnel() { : >"$BASE_DIR/.uninstalling"; return 0; }
bump_restart_count() { echo BAD_WRITE >>"$TRACE"; }
watchdog_try_acquire_lock
ensure_argo_nodes
echo BAD_CONTINUE >>"$TRACE"
'''
            r=f.run(action=action)
            self.assertEqual(r.returncode,0,r.stderr)
            self.assertNotIn('BAD_',f.trace)
            self.assertNotRegex(script,r'(?m)^\s*(if ! )?try_acquire_lock(?:\s|;)')
        self.each(check)

    def test_watchdog_tombstone_prevents_temp_spawn_and_log_write(self):
        def check(f):
            script=(SOURCE/'scripts'/('watchdog-xray.sh' if f.xray else 'watchdog.sh')).read_text()
            functions=script[script.index('watchdog_installation_present()'):script.index('\nrequire_root',script.index('watchdog_installation_present()'))]
            start=script[script.index('start_temp_tunnel() {'):script.index('start_token_tunnel() {')]
            action=functions+'\n'+start+r'''
LOG_DIR="$BASE_DIR/logs"
node_value() { echo 1234; }
print_warn() { :; }
nohup() { echo BAD_SPAWN >>"$TRACE"; }
: >"$BASE_DIR/.uninstalling"
if start_temp_tunnel node; then exit 99; fi
[[ ! -e "$LOG_DIR/node.cloudflared.log" ]]
'''
            r=f.run(action=action)
            self.assertEqual(r.returncode,0,r.stderr)
            self.assertNotIn('BAD_',f.trace)
        self.each(check)


if __name__ == '__main__':
    unittest.main(verbosity=2)
