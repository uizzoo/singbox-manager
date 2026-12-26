#!/usr/bin/env python3
"""Offline source/flat-install parity and explicit kernel-namespace regressions."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
COMMON = ("io", "network", "tune", "sub", "cert", "fmt", "settings", "storage")
KERNELS = (("sb", "lib", "sbm", "SBM", "singbox-manager"),
           ("xm", "lib-xray", "xm", "XM", "xray-manager"))


class CommonModules(unittest.TestCase):
    def shell(self, script, base):
        env = dict(os.environ, BASE_DIR=str(base / "state"), LIB_DIR=str(base / "flat"),
                   INSTALL_BIN=str(base / "entry"), SBM_TEST_MODE="1", XM_TEST_MODE="1")
        for key in ("SOURCE_ROOT", "NET_TUNE_SYSCTL_FILE", "MANAGER_ENV_PREFIX", "MANAGER_SLUG"):
            env.pop(key, None)
        result = subprocess.run(["bash", "-c", "set -eEuo pipefail\n" + script],
                                env=env, text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result.stdout

    def test_common_only_and_flattened_entrypoints(self):
        for entry, directory, command, prefix, slug in KERNELS:
            with self.subTest(kernel=entry), tempfile.TemporaryDirectory() as tmp:
                base = Path(tmp)
                for module in COMMON:
                    self.assertFalse((ROOT / directory / (module + ".sh")).exists())
                source = f'source "{ROOT}/{entry}.sh"\n'
                self.shell(source + f'''
shopt -s extdebug
for m in {' '.join(COMMON)}; do
  [ "$({command}_module_path "$m")" = "{ROOT}/lib-common/$m.sh" ]
done
[[ "$(declare -F download_file)" == *"{ROOT}/lib-common/io.sh" ]]
[[ "$(declare -F sub_auto_after_change)" == *"{ROOT}/lib-common/sub.sh" ]]
[ "$MANAGER_ENV_PREFIX" = "{prefix}" ]
[ "$NET_TUNE_SYSCTL_FILE" = "/etc/sysctl.d/99-{slug}-net-tune.conf" ]
sync_project_assets_from_source
''', base)
                for module in COMMON:
                    self.assertEqual((base / "flat" / (module + ".sh")).read_bytes(),
                                     (ROOT / "lib-common" / (module + ".sh")).read_bytes())
                self.shell(f'''source "{base}/entry"
[ -z "$SOURCE_ROOT" ]
[ "$MANAGER_ENV_PREFIX" = "{prefix}" ]
[ "$NET_TUNE_SYSCTL_FILE" = "/etc/sysctl.d/99-{slug}-net-tune.conf" ]
shopt -s extdebug
[[ "$(declare -F download_file)" == *"{base}/flat/io.sh" ]]
[[ "$(declare -F sub_auto_after_change)" == *"{base}/flat/sub.sh" ]]
for m in {' '.join(COMMON)}; do
  [ "$({command}_module_path "$m")" = "{base}/flat/$m.sh" ]
done
''', base)

    def test_standalone_modules_namespace_and_protocols(self):
        # Standalone module consumers source their kernel env + declared dependencies,
        # not the full CLI. Both namespaces coexist, and identity is never inferred.
        for entry, directory, command, prefix, slug in KERNELS:
            with self.subTest(kernel=entry), tempfile.TemporaryDirectory() as tmp:
                base = Path(tmp)
                other = "XM" if prefix == "SBM" else "SBM"
                own = "anytls socks5 vless-xudp vless-ws-tls vless-argo" if prefix == "SBM" else "vless-xhttp-reality vless-grpc-reality vless-ws-cdn vless-xhttp-cdn vless-grpc-cdn vless-ws-argo vless-xhttp-argo vless-grpc-argo"
                wrong = "vless-ws-cdn" if prefix == "SBM" else "anytls"
                self.shell(f'''
MANAGER_ENV_PREFIX={other}
SOURCE_ROOT="{ROOT}"
source "{ROOT}/{directory}/env.sh"
for m in io fmt storage settings network tune sub; do source "$({command}_module_path "$m")"; done
[ "$MANAGER_ENV_PREFIX" = "{prefix}" ]
for protocol in vless-reality {own}; do tcp_probeable_protocol "$protocol"; done
! tcp_probeable_protocol {wrong}
! tcp_probeable_protocol hy2
! tcp_probeable_protocol tuic-v5
udp_probeable_protocol hy2
udp_probeable_protocol tuic-v5
! tcp_probeable_protocol unknown
{prefix}_PROBE_TIMEOUT_S=7 {other}_PROBE_TIMEOUT_S=91
[ "$(manager_env_value PROBE_TIMEOUT_S 2)" = 7 ]
unset {prefix}_PROBE_TIMEOUT_S
[ "$(manager_env_value PROBE_TIMEOUT_S 2)" = 2 ]
{prefix}_PROBE_TIMEOUT_S=''
[ "$(manager_env_value PROBE_TIMEOUT_S 2)" = 2 ]
{prefix}_IP_PROBE_PARALLEL=8 {other}_IP_PROBE_PARALLEL=9
check_override() {{ [ "$(manager_env_value IP_PROBE_PARALLEL)" = 0 ]; [ "${other}_IP_PROBE_PARALLEL" = 9 ]; }}
manager_with_env IP_PROBE_PARALLEL 0 check_override
[ "$(manager_env_value IP_PROBE_PARALLEL)" = 8 ]
# Both apply paths must stop before any system mutation in their own test mode.
{prefix}_TEST_MODE=1 {other}_TEST_MODE=0
net_tune_requested() {{ return 0; }}
id() {{ echo 0; }}
command_exists() {{ return 0; }}
net_tune_values() {{ echo unexpected >>"{base}/effects"; }}
ensure_bbr_module() {{ echo unexpected >>"{base}/effects"; }}
apply_sysctls() {{ echo unexpected >>"{base}/effects"; }}
apply_fq_qdisc() {{ echo unexpected >>"{base}/effects"; }}
apply_net_tune_mtu() {{ echo unexpected >>"{base}/effects"; }}
apply_network_tune
reapply_net_tune_qdisc
[ ! -e "{base}/effects" ]
''', base)

    def test_subscription_scoped_overrides_and_callback(self):
        for entry, directory, command, prefix, slug in KERNELS:
            with self.subTest(kernel=entry), tempfile.TemporaryDirectory() as tmp:
                base = Path(tmp)
                other = "XM" if prefix == "SBM" else "SBM"
                self.shell(f'''source "{ROOT}/{entry}.sh"
init_storage
{prefix}_IP_PROBE_PARALLEL=8 {other}_IP_PROBE_PARALLEL=9
get_public_ip() {{
  [ "$(manager_env_value IP_PROBE_PARALLEL)" = 0 ] || return 1
  [ "${other}_IP_PROBE_PARALLEL" = 9 ] || return 1
  echo 203.0.113.7
}}
iter_node_tags() {{ echo sample; }}
build_share_link() {{ [ "$2" = 203.0.113.7 ] && echo vless://offline-fixture; }}
sub_build_file
[ "$(manager_env_value IP_PROBE_PARALLEL)" = 8 ]
[ "$(base64 -d "$(sub_file)")" = vless://offline-fixture ]
{prefix}_ARGO_SKIP_DNS_VERIFY=0 {other}_ARGO_SKIP_DNS_VERIFY=9
CLOUDFLARED_BIN=/bin/true
nohup() {{ :; }}
wait_for_trycloudflare_domain_verified() {{
  [ "$(manager_env_value ARGO_SKIP_DNS_VERIFY)" = 1 ] || return 1
  [ "${other}_ARGO_SKIP_DNS_VERIFY" = 9 ] || return 1
  echo offline.trycloudflare.com
}}
sub_tunnel_start
wait
[ "$(manager_env_value ARGO_SKIP_DNS_VERIFY)" = 0 ]
sub_enabled() {{ return 0; }}
ensure_sub() {{ echo called >>"{base}/callback"; }}
sub_auto_after_change
[ "$(<"{base}/callback")" = called ]
sub_enabled() {{ return 1; }}
sub_auto_after_change
[ "$(<"{base}/callback")" = called ]
''', base)


if __name__ == "__main__":
    unittest.main()
