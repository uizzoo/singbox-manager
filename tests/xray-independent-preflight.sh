#!/usr/bin/env bash
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BASE_DIR="$(mktemp -d /tmp/xm-preflight.XXXXXX)"
trap 'rm -rf "${BASE_DIR:?}"' EXIT
NODES_FILE="$BASE_DIR/nodes.json" SECRETS_FILE="$BASE_DIR/secrets.json"
CONFIG_FILE="$BASE_DIR/config.json"
SOURCE_ROOT="$ROOT"
source "$ROOT/lib-xray/env.sh"
source "$(xm_module_path storage)"
source "$ROOT/lib-xray/render.sh"
source "$ROOT/lib-xray/service.sh"
source "$ROOT/lib-xray/argo.sh"
print_err() { echo "$*" >&2; }
print_warn() { :; }
print_info() { :; }
XRAY_BIN=/bin/true
CLOUDFLARED_BIN=/bin/true
TRACE="$BASE_DIR/effects"
stop_service() { echo stop >>"$TRACE"; }
stop_argo_node() { echo stop-argo >>"$TRACE"; }
rotate_log_file() { echo rotate >>"$TRACE"; }
install_cloudflared_bin() { echo install >>"$TRACE"; }
nginx_stop() { echo nginx >>"$TRACE"; }
printf '{}\n' >"$CONFIG_FILE"
seed() {
  printf '%s\n' '{"a":{"protocol":"vless-ws-argo","port":8001,"argo_mode":"token","endpoint_domain":"a.example"},"b":{"protocol":"vless-xhttp-argo","port":8002,"argo_mode":"token","endpoint_domain":"b.example"}}' >"$NODES_FILE"
  printf '%s\n' '{"a":{"argo_token":"SECRET-A"},"b":{"argo_token":"SECRET-B"}}' >"$SECRETS_FILE"
}
for kind in duplicate-port duplicate-token duplicate-host malformed-nodes malformed-secrets missing-token; do
  seed
  case "$kind" in
    duplicate-port) json_update "$NODES_FILE" '.b.port=8001' ;;
    duplicate-token) json_set_field "$SECRETS_FILE" b argo_token SECRET-A ;;
    duplicate-host) json_set_field "$NODES_FILE" b endpoint_domain A.Example. ;;
    malformed-nodes) printf 'not-json\n' >"$NODES_FILE" ;;
    malformed-secrets) printf '[]\n' >"$SECRETS_FILE" ;;
    missing-token) json_set_field "$SECRETS_FILE" b argo_token "" ;;
  esac
  cp "$CONFIG_FILE" "$BASE_DIR/before"
  for action in render_config start_service reload_service restart_all_argo_nodes "start_argo_node a"; do
    : >"$TRACE"
    if $action >"$BASE_DIR/out" 2>"$BASE_DIR/error"; then echo "FAIL $kind accepted by $action" >&2; exit 1; fi
    [ ! -s "$TRACE" ]
    cmp "$CONFIG_FILE" "$BASE_DIR/before"
    ! grep -q SECRET "$BASE_DIR/error"
  done
  echo "PASS $kind rejected before render/service/tunnel effects"
done
seed
xray_validate_topology
echo 'PASS distinct tokens and hostnames accepted'
