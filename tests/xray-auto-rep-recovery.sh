#!/usr/bin/env bash
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d /tmp/xm-rep-recovery.XXXXXX)"
trap 'rm -rf "${tmp:?}"' EXIT
source "$ROOT/lib-xray/node-auto.sh"
source "$ROOT/lib-xray/node-spec.sh"
source "$ROOT/lib-xray/render.sh"
NODES_FILE="$tmp/nodes.json" SECRETS_FILE="$tmp/secrets.json"
XRAY_BIN=/bin/true
DEFAULT_REALITY_SERVER=example.com DEFAULT_TLS_SERVER=example.com DEFAULT_CDN_DOMAIN=example.com
print_warn() { :; }; print_info() { :; }; print_ok() { :; }; print_err() { printf "%s\n" "$*" >&2; }
init_storage() { :; }
env_var() { case "$1" in wspt) printf 8443 ;; xwpt) printf "%s" "${TEST_XWPT:-8444}" ;; vless_mux) printf 1 ;; esac; }
ensure_singbox_ready() { echo ready >>"$tmp/events"; xray_validate_topology || return 1; [ "${READY_FAIL:-0}" = 0 ]; }
ensure_aux_cores_for_env() { :; }; apply_network_tune() { :; }
acquire_lock() { echo lock >>"$tmp/events"; }; release_lock() { :; }
backup_state() { echo backup >>"$tmp/events"; cp "$NODES_FILE" "$tmp/backup.json"; printf "%s" "$tmp"; }
restore_latest_backup() { echo restore >>"$tmp/events"; cp "$tmp/backup.json" "$NODES_FILE"; }
iter_node_tags() { jq -r 'keys[]' "$NODES_FILE"; }
stop_argo_node() { echo stop-argo >>"$tmp/events"; }
stop_service() { echo stop >>"$tmp/events"; }
wipe_records() { echo wipe >>"$tmp/events"; printf "{}" >"$NODES_FILE"; }
tls_sni_auto() { printf example.com; }; env_domain_or_default() { printf example.com; }; manager_env_or_setting() { :; }
auto_try_port() { return 0; }
auto_add_cdn() { jq --arg tag "$1" --argjson port "$2" '. + {($tag):{protocol:$tag,port:$port}}' "$NODES_FILE" >"$tmp/new.json"; cp "$tmp/new.json" "$NODES_FILE"; }
cleanup_orphan_certs() { :; }; render_config() { xray_validate_topology; }; reload_service() { echo reload >>"$tmp/events"; }
restart_all_argo_nodes() { :; }; cleanup_unused_cloudflared() { :; }; sub_enabled() { return 1; }; sanitize_permissions() { :; }; print_node_list() { :; }; sub_url_file() { printf "%s" "$tmp/no-url"; }
legacy() {
  printf '{"old-ws":{"protocol":"vless-ws-cdn","port":443},"old-xh":{"protocol":"vless-xhttp-cdn","port":443}}' >"$NODES_FILE"
  printf "{}" >"$SECRETS_FILE"
  cp "$NODES_FILE" "$tmp/original.json"
  : >"$tmp/events"
}
legacy
auto_install rep
jq -e '.["vless-ws-cdn"].port == 8443 and .["vless-xhttp-cdn"].port == 8444' "$NODES_FILE" >/dev/null
[ "$(head -n 2 "$tmp/events" | tail -n 1)" = backup ]
[ "$(tail -n 2 "$tmp/events" | head -n 1)" = ready ]
[ "$(tail -n 1 "$tmp/events")" = reload ]
cmp "$tmp/backup.json" "$tmp/original.json"
echo 'PASS installed-core rep repairs legacy topology with distinct ports even vless_mux=1'
legacy
if auto_install ins; then echo 'FAIL ins accepted legacy topology'; exit 1; fi
cmp "$NODES_FILE" "$tmp/original.json"
[ "$(wc -l <"$tmp/events")" -eq 1 ]
echo 'PASS ins rejects legacy topology without stop or wipe'
legacy
XRAY_BIN="$tmp/absent-core"
if auto_install rep; then echo 'FAIL missing-core rep accepted legacy topology'; exit 1; fi
cmp "$NODES_FILE" "$tmp/original.json"
[ "$(wc -l <"$tmp/events")" -eq 1 ]
echo 'PASS missing-core rep leaves invalid legacy state intact'
legacy
XRAY_BIN=/bin/true READY_FAIL=1
if auto_install rep; then echo 'FAIL failed delayed readiness accepted'; exit 1; fi
cmp "$NODES_FILE" "$tmp/original.json"
[ "$(tail -n 1 "$tmp/events")" = restore ]
echo 'PASS delayed readiness failure restores backed-up records'
legacy
READY_FAIL=0 TEST_XWPT=8443
if (auto_install rep); then echo 'FAIL colliding rep accepted'; exit 1; fi
cmp "$NODES_FILE" "$tmp/original.json"
[ ! -s "$tmp/events" ]
echo 'PASS duplicate ports reject before backup or destructive rep'
