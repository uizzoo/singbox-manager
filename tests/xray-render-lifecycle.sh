#!/usr/bin/env bash
# Local, deterministic regressions. No production paths, network, or user secrets.
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BASE_DIR="$(mktemp -d /tmp/xm-render-regression.XXXXXX)"
trap 'rm -rf "${BASE_DIR:?}"' EXIT
LIB_DIR="$BASE_DIR/lib" CERT_DIR="$BASE_DIR/certs" LOG_DIR="$BASE_DIR/logs" RUNTIME_DIR="$BASE_DIR/runtime"
NODES_FILE="$BASE_DIR/nodes.json" SECRETS_FILE="$BASE_DIR/secrets.json" CONFIG_FILE="$BASE_DIR/config.json" SETTING_FILE="$BASE_DIR/settings.json"
XRAY_BIN="${XRAY_BIN:-/tmp/argo-e2e/bin/xray}"
SOURCE_ROOT="$ROOT"
source "$ROOT/lib-xray/env.sh"
source "$(xm_module_path storage)"
source "$ROOT/lib-xray/render.sh"
print_err() { echo "$*" >&2; }
print_warn() { echo "$*" >&2; }
print_info() { :; }
print_ok() { :; }
manager_env_or_setting() { printf '%s' "$2"; }
render_aux_configs() { :; }
XRAY_BIN="${XRAY_BIN:-/tmp/argo-e2e/bin/xray}"
init_storage
render_config
jq -e '.inbounds == []' "$CONFIG_FILE" >/dev/null
[ -x "$XRAY_BIN" ] || { echo "Required real Xray binary missing: $XRAY_BIN" >&2; exit 1; }
"$XRAY_BIN" run -test -c "$CONFIG_FILE" >/dev/null
printf 'PASS fresh empty storage renders valid empty inbound list
'
# Explicitly reject corrupt node records, not silently deploy missing protocols.
printf '%s
' '{"broken":{}}' >"$NODES_FILE"
if render_config 2>"$BASE_DIR/error"; then echo 'corrupt node unexpectedly accepted' >&2; exit 1; fi
jq -e '.inbounds == []' "$CONFIG_FILE" >/dev/null
printf 'PASS malformed record rejected without replacing last valid config
'
# A failed metadata read must not be silently converted to 25 empty fields.
printf '%s
' '{"broken":{"protocol":"hy2","port":21094}}' >"$NODES_FILE"
printf '%s
' 'not-json' >"$SECRETS_FILE"
if render_config 2>"$BASE_DIR/error"; then echo 'invalid secrets unexpectedly accepted' >&2; exit 1; fi
[[ "$(<"$BASE_DIR/error")" == *'读取节点/凭据元数据失败'* ]]
jq -e '.inbounds == []' "$CONFIG_FILE" >/dev/null
printf '%s
' 'PASS metadata parse failure propagates and preserves last valid config'
printf '%s
' '{}' >"$SECRETS_FILE"
# Source real lifecycle, stub only init-system/external side effects.
source "$ROOT/lib-xray/service.sh"
TRACE="$BASE_DIR/order"
XRAY_BIN=/bin/true
rotate_log_file() { :; }
warn_if_bindv6only() { :; }
go_mem_limit_value() { :; }
nginx_stop() { :; }
socks5_whitelist_apply() { :; }
start_aux_services() { echo aux-start >>"$TRACE"; }
service_state() { echo running; }
systemd_available() { return 0; }
openrc_available() { return 1; }
systemctl() { echo "systemctl-$1" >>"$TRACE"; }
SERVICE_NAME=xray-test WATCHDOG_TIMER_NAME=watchdog-test
start_service
expected=$'systemctl-daemon-reload
systemctl-restart
systemctl-enable
aux-start'
[ "$(<"$TRACE")" = "$expected" ]
: >"$TRACE"
systemd_available() { return 1; }
openrc_available() { return 0; }
stop_service() { echo xray-stop >>"$TRACE"; }
rc-service() { echo xray-restart >>"$TRACE"; }
start_service
expected=$'xray-stop
xray-restart
aux-start'
[ "$(<"$TRACE")" = "$expected" ]
printf 'PASS systemd/OpenRC restarts Xray without nginx dependency
'
# Independent named tunnels and old shared PID generation cleanup.
source "$ROOT/lib-xray/argo.sh"
printf '%s
' '{"a":{"protocol":"vless-ws-argo","port":8001,"argo_mode":"token","endpoint_domain":"a.example"},"b":{"protocol":"vless-xhttp-argo","port":8002,"argo_mode":"token","endpoint_domain":"b.example"}}' >"$NODES_FILE"
printf '%s
' '{"a":{"argo_token":"LOCAL-FAKE-TOKEN-A"},"b":{"argo_token":"LOCAL-FAKE-TOKEN-B"}}' >"$SECRETS_FILE"
: >"$TRACE"
stop_argo_node() { echo "stop-$1" >>"$TRACE"; rm -f "$BASE_DIR/runtime/$1.pid"; }
start_argo_node() { echo "start-$1" >>"$TRACE"; echo "$1-pid" >"$BASE_DIR/runtime/$1.pid"; }
restart_all_argo_nodes
[ "$(<"$TRACE")" = $'stop-a
stop-b
start-a
start-b' ]
! cmp -s "$BASE_DIR/runtime/a.pid" "$BASE_DIR/runtime/b.pid"
printf 'PASS distinct tokens start independent tunnels after cleanup
'
