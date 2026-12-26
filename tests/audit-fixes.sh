#!/usr/bin/env bash
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)/src"
TMP="$(mktemp -d /tmp/sbm-audit.XXXXXX)"
trap 'rm -rf -- "$TMP"' EXIT
FAIL=0
ok(){ echo "PASS $1"; }
fail(){ echo "FAIL $1" >&2; FAIL=1; }
mkdir -p "$TMP/bin"
cat >"$TMP/bin/ss" <<'EOF'
#!/bin/sh
printf "udp UNCONN 0 0 127.0.0.1:23456 0.0.0.0:* users:((\"test\",pid=1,fd=3))\n"
EOF
chmod +x "$TMP/bin/ss"
if PATH="$TMP/bin:$PATH" bash -c 'source "$1/lib-mihomo/env.sh"; source "$1/lib-mihomo/network.sh"; port_in_use 23456' _ "$ROOT" >/dev/null 2>&1; then ok "mihomo port_in_use recognizes UDP listener"; else fail "mihomo port_in_use UDP"; fi
if PATH="$TMP/bin:$PATH" bash -c 'source "$1/lib-mihomo/env.sh"; source "$1/lib-mihomo/network.sh"; ! port_in_use 23457' _ "$ROOT" >/dev/null 2>&1; then ok "mihomo port_in_use ignores other port"; else fail "mihomo port_in_use other"; fi
if PATH="$TMP/bin:$PATH" bash -c 'source "$1/lib-mihomo/env.sh"; source "$1/lib-mihomo/network.sh"; port_owner 23456 | grep -q "pid=1"' _ "$ROOT" >/dev/null 2>&1; then ok "mihomo port_owner parses netid columns"; else fail "mihomo port_owner"; fi
if PATH="$TMP/bin:$PATH" bash -c 'command_exists(){ command -v "$1" >/dev/null 2>&1; }; source "$1/lib-common/network.sh"; snapshot_system_ports; system_has_port 23456' _ "$ROOT" >/dev/null 2>&1; then ok "common system port snapshot reads netid layout"; else fail "common system port snapshot"; fi
mkdir -p "$TMP/bin2"
cat >"$TMP/bin2/ss" <<'EOF'
#!/bin/sh
printf 'udp UNCONN 0 0 0.0.0.0:31080 0.0.0.0:* users:(("mihomo",pid=123,fd=4))\n'
EOF
chmod +x "$TMP/bin2/ss"
if PATH="$TMP/bin2:$PATH" bash -c 'source "$1/lib-mihomo/env.sh"; source "$1/lib-mihomo/node-cmd.sh"; storage_init(){ :; }; settings_init(){ :; }; service_status_text(){ echo x; }; node_count(){ echo 0; }; print_title(){ :; }; print_kv(){ echo "$1=$2"; }; MIHOMO_BIN=/nonexistent/mihomo node_status' _ "$ROOT" 2>/dev/null | grep -q '监听=0.0.0.0:31080'; then ok "mihomo node_status matches process basename and UDP"; else fail "mihomo node_status ports"; fi
for f in lib/cli-add.sh lib-xray/cli-add.sh; do
  if CALLS="$TMP/calls-${f//\//-}" bash -c 'port_available(){ echo "$1" >>"$CALLS"; return 1; }; source "$1"; random_free_port' _ "$ROOT/$f" >/dev/null 2>&1 && [ -s "$TMP/calls-${f//\//-}" ]; then ok "$f random_free_port uses port_available"; else fail "$f random_free_port"; fi
done
# auto-install presence-aware subscription settings
if grep -q 'for _key in sub_domain sub_token sub_machine' "$ROOT/lib/node-auto.sh" && grep -q 'for _key in sub_domain sub_token sub_machine' "$ROOT/lib-xray/node-auto.sh"; then ok "auto install preserves omitted subscription settings"; else fail "auto install presence check"; fi
# collection grouping helper (common shared core, including mihomo adapter)
run_coll() {
  local script="$1" mode="$2"
  mkdir -p "$TMP/$mode"
  MODE="$mode" STATE="$TMP/$mode" SCRIPT="$ROOT/$script" bash -c '
    set -eEuo pipefail
    source "$SCRIPT"
    print_warn(){ echo "WARN $*" >&2; }
    url_encode(){ printf "%s" "$1"; }
    manager_env_or_setting(){
      case "$1" in
        sub_backend) printf https://ss.example ;;
        sub_collection) printf mygroup ;;
        *) printf "%s" "${2:-}" ;;
      esac
    }
    sub_http(){
      local method="$1" url="$2" header="$3" out="$4" body="${5:-}"
      printf "%s %s\n" "$method" "$url" >>"$STATE/calls"
      case "$MODE:$method" in
        existing:GET) printf "{\"status\":\"success\",\"data\":{\"name\":\"mygroup\",\"subscriptions\":[\"other\"]}}" >"$out"; printf 200 ;;
        existing:PATCH) cp "$body" "$STATE/payload"; printf "{\"status\":\"success\",\"data\":{\"name\":\"mygroup\"}}" >"$out"; printf 200 ;;
        missing:GET) printf "{\"status\":\"failed\",\"error\":{\"code\":\"RESOURCE_NOT_FOUND\",\"message\":\"no\"}}" >"$out"; printf 404 ;;
        missing:POST) cp "$body" "$STATE/payload"; printf "{\"status\":\"success\",\"data\":{\"name\":\"mygroup\"}}" >"$out"; printf 201 ;;
        member:GET) printf "{\"status\":\"success\",\"data\":{\"name\":\"mygroup\",\"subscriptions\":[\"me\",\"other\"]}}" >"$out"; printf 200 ;;
        *) printf "{}" >"$out"; printf 400 ;;
      esac
    }
    sub_collection_upsert me "$STATE/header" "$STATE"
  '
}
for script in lib-common/sub-report.sh lib-mihomo/sub.sh; do
  for mode in existing missing member; do
    if run_coll "$script" "$mode" >"$TMP/$mode.out" 2>"$TMP/$mode.err"; then ok "$script collection $mode"; else fail "$script collection $mode: $(cat "$TMP/$mode.err")"; fi
  done
  if [ -f "$TMP/existing/payload" ] && jq -e '(.subscriptions | sort) == (["me","other"] | sort)' "$TMP/existing/payload" >/dev/null; then ok "$script collection merges members"; else fail "$script collection merge payload"; fi
done
exit "$FAIL"
