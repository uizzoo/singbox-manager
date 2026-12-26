#!/usr/bin/env bash
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BASE_DIR="$(mktemp -d /tmp/xm-temp-independent.XXXXXX)"
trap 'rm -rf "${BASE_DIR:?}"' EXIT
NODES_FILE="$BASE_DIR/nodes.json" SECRETS_FILE="$BASE_DIR/secrets.json"
mkdir -p "$BASE_DIR/logs" "$BASE_DIR/runtime"
SOURCE_ROOT="$ROOT"
source "$ROOT/lib-xray/env.sh"
source "$(xm_module_path storage)"
source "$ROOT/lib-xray/render.sh"
source "$ROOT/lib-xray/service.sh"
source "$ROOT/lib-xray/argo.sh"
CLOUDFLARED_BIN=/bin/true
print_err() { echo "$*" >&2; }
print_warn() { :; }
print_info() { :; }
kill_pid_file() { rm -f "$1"; }
argo_edge_ip_version() { echo 4; }
nohup() { printf '%s\n' "$*"; }
wait_for_trycloudflare_domain_verified() {
  local name="${1##*/}"
  printf '%s.trycloudflare.com\n' "${name%%.*}"
}
printf '%s\n' '{"a":{"protocol":"vless-ws-argo","port":8001,"argo_mode":"temp"},"b":{"protocol":"vless-xhttp-argo","port":8002,"argo_mode":"temp"}}' >"$NODES_FILE"
printf '{}\n' >"$SECRETS_FILE"
restart_all_argo_nodes
wait
jq -e '.a.endpoint_domain=="a.trycloudflare.com" and .b.endpoint_domain=="b.trycloudflare.com"' "$NODES_FILE" >/dev/null
grep -q -- '--url http://127.0.0.1:8001' "$BASE_DIR/logs/a.cloudflared.log"
grep -q -- '--url http://127.0.0.1:8002' "$BASE_DIR/logs/b.cloudflared.log"
! cmp -s "$BASE_DIR/runtime/a.pid" "$BASE_DIR/runtime/b.pid"
echo 'PASS WS/XHTTP temp tunnels keep separate direct URLs, domains and PIDs'
