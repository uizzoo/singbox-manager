#!/usr/bin/env bash
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d /tmp/xm-argo-policy.XXXXXX)"
trap 'rm -rf "${tmp:?}"' EXIT
source "${ROOT}/lib-xray/argo.sh"
source "${ROOT}/lib-xray/node-add.sh"
source "${ROOT}/lib-xray/node-auto.sh"

print_err() { printf '%s\n' "$*" >&2; }
print_ok() { :; }
print_warn() { :; }
ensure_singbox_ready() { :; }
prompt_port() { printf '8001'; }
prompt_with_default() { printf '%s' "$2"; }
prompt_optional_value() { printf ''; }
prompt_nonempty() { printf '%s' "$1" | grep -qi token && printf 'tunnel-token' || printf 'tunnel.example'; }
PROMPT_CHOICE_COUNT=0
prompt_choice() {
  case "$1" in
    传输*) printf '%s' "$MANUAL_TRANSPORT" ;;
    隧道模式*) printf '%s' "$MANUAL_MODE" ;;
    *) return 1 ;;
  esac
}
generate_uuid() { printf 'uuid'; }
generate_tag() { printf 'tag-%s' "$1"; }
generate_hex() { printf 'abcd'; }
random_ws_path() { printf '/ws'; }
acquire_lock() { :; }
release_lock() { :; }
save_node_bundle() { printf '%s\n' "$2" >>"${tmp}/manual-saved.jsonl"; }
render_config() { :; }
reload_service() { :; }
start_argo_node() { :; }
stop_argo_node() { :; }
rollback_new_node() { :; }
sanitize_permissions() { :; }
sub_auto_after_change() { :; }

MANUAL_TRANSPORT=xhttp MANUAL_MODE=temp PROMPT_CHOICE_COUNT=0
export MANUAL_TRANSPORT MANUAL_MODE PROMPT_CHOICE_COUNT
add_vless_argo
jq -e '.protocol == "vless-xhttp-argo" and .argo_mode == "temp"' "${tmp}/manual-saved.jsonl" >/dev/null
echo 'PASS manual temp XHTTP allowed'

MANUAL_TRANSPORT=xhttp MANUAL_MODE=token PROMPT_CHOICE_COUNT=0
export MANUAL_TRANSPORT MANUAL_MODE PROMPT_CHOICE_COUNT
add_vless_argo
jq -e '.protocol == "vless-xhttp-argo" and .argo_mode == "token"' "${tmp}/manual-saved.jsonl" >/dev/null
echo 'PASS manual named-tunnel XHTTP allowed'
: >"${tmp}/manual-saved.jsonl"
MANUAL_TRANSPORT=ws MANUAL_MODE=temp PROMPT_CHOICE_COUNT=0
export MANUAL_TRANSPORT MANUAL_MODE PROMPT_CHOICE_COUNT
add_vless_argo
jq -e '.protocol == "vless-ws-argo" and .argo_mode == "temp"' "${tmp}/manual-saved.jsonl" >/dev/null
echo 'PASS manual temp WS allowed'

ENV_ARGO_CDN_HOST=cdn.example ENV_CDN_HOST=cdn.example ENV_ARGO_TRANSPORTS=xhttp ENV_ARGO_CDN_PORT=443
ENV_UUID=uuid ENV_NAME=policy
export ENV_ARGO_CDN_HOST ENV_CDN_HOST ENV_ARGO_TRANSPORTS ENV_ARGO_CDN_PORT ENV_UUID ENV_NAME
AUTO_MODE=temp AUTO_SAVE_COUNT=0
export AUTO_MODE AUTO_SAVE_COUNT
env_var() {
  case "$1" in
    argo_mode) printf '%s' "$AUTO_MODE" ;;
    argo_token) printf 'tunnel-token' ;;
    endpoint_domain) printf 'tunnel.example' ;;
    xhttp_path) printf '/xhttp' ;;
    ws_path) printf '/ws' ;;
    grpc_service) printf 'grpc' ;;
    *) printf '' ;;
  esac
}
auto_node_name() { printf '%s-%s' "${ENV_NAME}" "$1"; }
auto_save_node() { AUTO_SAVE_COUNT=$((AUTO_SAVE_COUNT + 1)); printf '%s\n' "$2" >>"${tmp}/auto-saved.jsonl"; }

auto_add_argo 8001 xhttp
jq -e '.protocol == "vless-xhttp-argo" and .argo_mode == "temp"' "${tmp}/auto-saved.jsonl" >/dev/null
echo 'PASS automatic temp XHTTP allowed'
AUTO_MODE=token
export AUTO_MODE
auto_add_argo 8001 xhttp
jq -e '.protocol == "vless-xhttp-argo" and .argo_mode == "token" and .endpoint_domain == "tunnel.example"' "${tmp}/auto-saved.jsonl" >/dev/null
echo 'PASS automatic named-tunnel XHTTP allowed'
AUTO_MODE=temp ENV_ARGO_TRANSPORTS=ws
export AUTO_MODE ENV_ARGO_TRANSPORTS
auto_add_argo 8002 ws
jq -e '.protocol == "vless-ws-argo" and .argo_mode == "temp"' "${tmp}/auto-saved.jsonl" >/dev/null
echo 'PASS automatic temp WS allowed'

source "$ROOT/lib-xray/node-spec.sh"
source "$ROOT/lib-common/settings.sh"

# Port collisions reject before an auto rep can stop or wipe existing nodes.
if auto_validate_spec_ports $'vless-ws-cdn 443\nvless-xhttp-cdn 443\n'; then echo 'FAIL duplicate CDN ports accepted' >&2; exit 1; fi
echo 'PASS duplicate CDN ports rejected in preflight'
auto_validate_spec_ports $'vless-ws-cdn 443\nvless-xhttp-cdn 8443\n'
echo 'PASS distinct CDN origin ports allowed'

# Multi-transport token requests are rejected before init_storage.
env_var() { case "$1" in argo) printf vlpt ;; argo_mode) printf token ;; argo_transport) printf ws,xhttp ;; *) printf '' ;; esac; }
init_storage() { echo touched >>"$tmp/effects"; }
print_info() { :; }
if auto_install rep; then echo 'FAIL multi-token Argo rep accepted' >&2; exit 1; fi
[ ! -e "$tmp/effects" ]
echo 'PASS multi-token Argo rejected before effects'

