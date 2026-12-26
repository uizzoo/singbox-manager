#!/usr/bin/env bash
# Deterministic interleaving fixture: never contact a real tunnel or VPS.
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BASE_DIR="$(mktemp -d /tmp/xm-argo-delete.XXXXXX)"
trap 'rm -rf "${BASE_DIR:?}"' EXIT
NODES_FILE="$BASE_DIR/nodes.json" SECRETS_FILE="$BASE_DIR/secrets.json"
mkdir -p "$BASE_DIR/logs" "$BASE_DIR/runtime"
SOURCE_ROOT="$ROOT"
source "$ROOT/lib-xray/env.sh"
source "$(xm_module_path storage)"
source "$ROOT/lib-xray/render.sh"
source "$ROOT/lib-xray/argo.sh"
CLOUDFLARED_BIN=/bin/true
print_warn() { :; }
print_info() { :; }
print_err() { echo "$*" >&2; }
kill_pid_file() { :; }
write_pid_file() { printf '%s\n' "$2" >"$1"; }
argo_edge_ip_version() { echo '4'; }
mux_cdn_enabled() { return 1; }
printf '{}\n' >"$SECRETS_FILE"
seed() { printf '%s\n' '{"gone":{"protocol":"vless-xhttp-argo","port":8001,"argo_mode":"temp"}}' >"$NODES_FILE"; }
# Delete synchronously in the wait hook: no scheduler race or guessed concurrency.
wait_for_trycloudflare_domain_verified() {
  json_delete_record "$NODES_FILE" gone
  if [ "$CASE" = success ]; then echo offline.trycloudflare.com; return 0; fi
  return 1
}
for CASE in success failure; do
  seed
  start_argo_node gone >/dev/null 2>"$BASE_DIR/error" || true
  if ! jq -e 'has("gone")|not' "$NODES_FILE" >/dev/null; then
    echo "FAIL $CASE completion resurrected deleted tag: $(jq -c . "$NODES_FILE")" >&2
    exit 1
  fi
  echo "PASS $CASE completion does not resurrect deleted tag"
done
printf '{}\n' >"$NODES_FILE"
CASE=failure
start_argo_node gone >/dev/null 2>"$BASE_DIR/error" || true
jq -e 'length==0' "$NODES_FILE" >/dev/null
echo 'PASS stale start for absent tag leaves empty node table'
# Preserve the malformed record for diagnosis; do not silently wipe or repair it.
printf '%s\n' '{"gone":{"endpoint_domain":"stale.example"}}' >"$NODES_FILE"
if start_argo_node gone >/dev/null 2>"$BASE_DIR/error"; then
  echo 'FAIL incomplete node accepted' >&2; exit 1
fi
jq -e '.gone == {"endpoint_domain":"stale.example"}' "$NODES_FILE" >/dev/null
echo 'PASS incomplete node rejected and preserved'
# Independent restart snapshots tags, then stops all old tunnels before starting.
# Delete the second node during that stop pass; real start must not resurrect it.
printf '%s\n' '{"a":{"protocol":"vless-xhttp-argo","port":8001,"argo_mode":"temp"},"b":{"protocol":"vless-ws-argo","port":8002,"argo_mode":"temp"}}' >"$NODES_FILE"
stop_argo_node() {
  if [ "$1" = b ]; then json_delete_record "$NODES_FILE" b; fi
}
wait_for_trycloudflare_domain_verified() { echo offline.trycloudflare.com; }
if restart_all_argo_nodes 2>"$BASE_DIR/error"; then
  echo 'FAIL stale independent node start was treated as success' >&2; exit 1
fi
jq -e 'has("b")|not' "$NODES_FILE" >/dev/null
[ ! -f "$BASE_DIR/runtime/b.pid" ]
echo 'PASS independent restart refuses deleted node without PID alias'
