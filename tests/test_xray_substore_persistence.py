#!/usr/bin/env python3
"""Offline Xray auto-install persistence across clean CLI processes."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]

# Keep production auto_install, settings/storage, sub_start, resolvers and report
# verification. Stub unrelated installation/node/service work and HTTP transport.
HARNESS = r'''
set -eEuo pipefail
source "$TEST_ROOT/xm.sh"
trap - ERR
ensure_singbox_ready() { :; }
ensure_aux_cores_for_env() { :; }
apply_network_tune() { :; }
auto_try_port() { :; }
auto_add_reality() { :; }
render_config() { :; }
reload_service() { :; }
stop_service() { :; }
restart_all_argo_nodes() { :; }
cleanup_unused_cloudflared() { :; }
print_node_list() { :; }
sub_build_file() {
  mkdir -p "$(sub_dir)"
  printf '%s\n' 'vless://test@203.0.113.1:443?type=tcp#Fixture' >"$(substore_links_file)"
}
# No network: verify the resolved backend, authorization and subscription name
# on every request, then emulate a persistent local Sub-Store subscription.
sub_http() {
  local method="$1" url="$2" header="$3" response="$4"
  local expected_base expected_token expected_name expected_header expected_url
  expected_base="$(jq -r '.base' "$BASE_DIR/expected.json")"
  expected_token="$(jq -r '.sub_token' "$BASE_DIR/expected.json")"
  expected_name="$(jq -r '.sub_shared_name' "$BASE_DIR/expected.json")"
  expected_header='Content-Type: application/json'
  if [ -n "$expected_token" ]; then
    expected_header+=$'\n'"Authorization: Bearer $expected_token"
  fi
  expected_url="$expected_base/api/sub/$(url_encode "$expected_name")"
  [ "$method" != POST ] || expected_url="$expected_base/api/subs"
  case "$url" in
    "$expected_base/api/collection/"*|"$expected_base/api/collections")
      if [ "$method" = GET ]; then
        printf '%s' '{"status":"failed","error":{"code":"RESOURCE_NOT_FOUND"}}' >"$response"
        printf 404
      else
        printf '%s' '{"status":"success","data":{}}' >"$response"
        printf 201
      fi
      return
      ;;
  esac
  local hline missing=""
  while IFS= read -r hline; do
    if [ -z "$hline" ]; then continue; fi
    grep -qxF "$hline" "$header" || missing=1
  done <<< "$expected_header"
  if [ "$url" != "$expected_url" ] || [ -n "$missing" ]; then
    printf 'request mismatch\n' >"$BASE_DIR/request-error"
    return 1
  fi
  printf '%s\n' "$method" >>"$BASE_DIR/requests"
  if [ "$method" = GET ] && [ ! -f "$BASE_DIR/remote.json" ]; then
    printf '%s' '{"status":"failed","error":{"code":"SUBSCRIPTION_NOT_FOUND"}}' >"$response"
    printf 404
    return
  fi
  if [ "$method" != GET ]; then
    jq -e --arg name "$expected_name" '.name == $name and .source == "local"' "$5" >/dev/null || return 1
    cp -- "$5" "$BASE_DIR/remote.json"
  fi
  jq '{status:"success",data:.}' "$BASE_DIR/remote.json" >"$response"
  printf 200
}
if [ "$TEST_ACTION" = upload ]; then
  sub_enabled
  [ "$(sub_mode)" = substore ]
  [ "$(substore_target)" = "$(jq -r '.sub_target' "$BASE_DIR/expected.json")" ]
  [ "$(substore_collection)" = "$(jq -r '.sub_collection' "$BASE_DIR/expected.json")" ]
  [ "$(sub_machine)" = fixture-machine ]
  [ "$(manager_env_or_setting sub_shared '')" = 1 ]
  sub_start
else
  auto_install "$TEST_ACTION"
fi
'''


class XraySubstorePersistence(unittest.TestCase):
    def invoke(self, base, action, overrides=None):
        # Start from an allowlist: no inherited one-shot subscription/node env,
        # exported Bash functions, shell startup files, or manager overrides.
        env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": str(base),
               "LANG": "C.UTF-8", "TEST_ROOT": str(ROOT), "TEST_ACTION": action,
               "XM_TEST_MODE": "1", "BASE_DIR": str(base),
               "LIB_DIR": str(base / "lib"), "INSTALL_BIN": str(base / "xm"),
               "XRAY_BIN": "/bin/true", "vlrt": "18443"}
        env.update(overrides or {})
        result = subprocess.run(["bash", "-c", HARNESS], env=env,
                                capture_output=True, text=True, timeout=60)
        output = result.stdout + result.stderr
        # Do not echo output/expected settings on failure: tokens stay private.
        for token in self.tokens:
            self.assertTrue(token not in output, "credential printed by auto-install")
        self.assertEqual(result.returncode, 0, "isolated Xray invocation failed")
        self.assertFalse((base / "request-error").exists(), "wrong backend/auth/name")
        methods = (base / "requests").read_text().splitlines()
        self.assertEqual(methods[-3:], ["GET", "POST" if len(methods) == 3 else "PATCH", "GET"])
        self.assertEqual(len(methods), self.calls * 3)

    def check_settings(self, base, expected):
        saved = json.loads((base / "settings.json").read_text())
        for key, value in expected.items():
            if key != "base":
                self.assertTrue(saved.get(key) == value, f"persisted {key} mismatch")
        self.assertEqual(saved["sub_mode"], "substore")
        self.assertEqual(saved["sub_enabled"], "1")
        self.assertEqual((base / "settings.json").stat().st_mode & 0o777, 0o600)
        self.assertTrue((base / "sub/last-uploaded.txt").is_file())
        self.assertEqual((base / "sub/url").read_text().strip(),
                         expected["base"] + "/download/Shared%20fixture?target=ClashMeta")

    def test_install_reload_update_and_preserve(self):
        with tempfile.TemporaryDirectory(prefix="xm-substore-persistence-") as tmp:
            base = Path(tmp)
            # Quotes, backslashes and shell syntax must be data, not executable.
            first_token = 'first-"quote"-\\backslash-$(touch ' + str(base / "injected") + ')'
            next_token = 'replacement-"quote"-\\backslash'
            self.tokens = (first_token, next_token)
            expected = {"sub_domain": "https://first.invalid/backend/",
                        "sub_token": first_token, "sub_machine": "Fixture Machine",
                        "sub_collection": 'Collection "quoted"', "sub_target": "ClashMeta",
                        "sub_shared": "1", "sub_shared_name": "Shared fixture",
                        "base": "https://first.invalid/backend"}
            self.calls = 0

            def run(action, overrides=None):
                (base / "expected.json").write_text(json.dumps(expected))
                self.calls += 1
                self.invoke(base, action, overrides)
                self.check_settings(base, expected)
                self.assertFalse((base / "injected").exists(), "shell input executed")

            initial = {k: v for k, v in expected.items() if k != "base"}
            # Exercise production env_var normalization without corrupting JSON.
            initial["sub_token"] = " \t" + first_token + "\r\n "
            initial.update(sub="1", sub_mode="substore")
            run("ins", initial)
            run("upload")  # New shell: none of the install subscription env survives.

            expected.update(sub_domain="https://second.invalid/new-api/",
                            sub_token=next_token, base="https://second.invalid/new-api")
            run("rep", {"sub_mode": "substore", "sub_domain": expected["sub_domain"],
                        "sub_token": next_token})
            run("upload")
            run("rep", {"sub_mode": "substore"})  # Every unspecified field survives.
            run("rep")  # Omitted mode must also preserve existing Sub-Store config.
            run("upload")

            # Explicit empty is different from absent: clear stale authorization.
            expected["sub_token"] = ""
            run("rep", {"sub_mode": "substore", "sub_token": ""})
            run("upload")


if __name__ == "__main__":
    unittest.main()
