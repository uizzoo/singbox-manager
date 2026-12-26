#!/usr/bin/env bash
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BASE_DIR="$(mktemp -d /tmp/xm-auto-argo-e2e.XXXXXX)"
cleanup() { wait || true; rm -rf -- "${BASE_DIR:?}"; }
trap cleanup EXIT
export BASE_DIR LIB_DIR="$BASE_DIR/lib" CONFIG_FILE="$BASE_DIR/config.json"
export NODES_FILE="$BASE_DIR/nodes.json" SECRETS_FILE="$BASE_DIR/secrets.json"
export SETTING_FILE="$BASE_DIR/settings.json" CERT_DIR="$BASE_DIR/certs"
export LOG_DIR="$BASE_DIR/logs" RUNTIME_DIR="$BASE_DIR/runtime"
export XRAY_BIN=/bin/true CLOUDFLARED_BIN="$BASE_DIR/cloudflared"
export TRACE_FILE="$BASE_DIR/cloudflared.args" REPORT_MERGED="$BASE_DIR/report-merged"
export XM_TEST_MODE=1 name='Dual' uuid='11111111-1111-4111-8111-111111111111'
export argo=vlpt argo_transport=ws,xhttp argo_pt=18441 direct_host=203.0.113.10
export sub=1 sub_mode=substore sub_domain=http://substore.invalid sub_machine='Dual local'
export XM_SUB_MACHINE='Dual local'
mkdir -p "$BASE_DIR" "$LOG_DIR" "$RUNTIME_DIR"
cat >"$CLOUDFLARED_BIN" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$TRACE_FILE"
sleep 1
MOCK
chmod 700 "$CLOUDFLARED_BIN"
# Source the same entrypoint and complete module graph used by the CLI.
# shellcheck disable=SC1090
source "$ROOT/xm.sh"
# xm.sh installs an EXIT trap of its own; restore isolated fixture cleanup.
trap cleanup EXIT
# Stub only installer/service/network/port-probe side effects.
ensure_singbox_ready() { return 0; }
ensure_aux_cores_for_env() { return 0; }
apply_network_tune() { return 0; }
auto_try_port() { return 0; }
reload_service() { return 0; }
start_service() { return 0; }
stop_service() { return 0; }
# Keep production restart_all_argo_nodes/start_argo_node; only fake DNS verification.
kill_pid_file() { rm -f -- "$1"; }
argo_edge_ip_version() { printf '4'; }
wait_for_trycloudflare_domain_verified() {
  local tag="$(basename "$1" .cloudflared.log)"
  printf '%s.trycloudflare.com' "$tag"
}
# Exercise the production report callback while replacing its HTTP transport only.
REPORT_CALLS="$BASE_DIR/report-calls"
sub_http() {
  local method="$1" _url="$2" _header="$3" response="$4"
  if [ "$method" = GET ]; then
    printf "GET\n" >>"$REPORT_CALLS"
    if [ ! -f "$REPORT_MERGED" ]; then
      printf '%s' '{"status":"failed","error":{"code":"SUBSCRIPTION_NOT_FOUND","message":"mock"}}' >"$response"
      printf 404
    else
      jq -n --arg name "dual-local" --rawfile content "$REPORT_MERGED" \
        '{status:"success",data:{name:$name,source:"local",content:$content}}' >"$response"
      printf 200
    fi
  else
    printf '%s' '{"status":"success","data":{"name":"dual-local","source":"local","content":"accepted"}}' >"$response"
    printf 201
  fi
}
sub_http_write() {
  local method="$1" _url="$2" _read_url="$3" _header="$4" response="$5" _payload="$6" merged="$7" name="$8"
  cp -- "$merged" "$REPORT_MERGED"
  jq -n --arg name "$name" --rawfile content "$merged" \
    '{status:"success",data:{name:$name,source:"local",content:$content}}' >"$response"
  printf 201
}
auto_install ins
wait
jq -e '
  [to_entries[] | select(.value.protocol == "vless-ws-argo")] as $ws |
  [to_entries[] | select(.value.protocol == "vless-xhttp-argo")] as $xh |
  ($ws|length)==1 and ($xh|length)==1 and
  $ws[0].value.port == 18441 and $xh[0].value.port == 18442 and
  $ws[0].value.name == "Dual-Argo-ws" and $xh[0].value.name == "Dual-Argo-xhttp" and
  $ws[0].value.endpoint_domain == ($ws[0].key + ".trycloudflare.com") and
  $xh[0].value.endpoint_domain == ($xh[0].key + ".trycloudflare.com")
' "$NODES_FILE" >/dev/null
mapfile -t ARGO_TAGS < <(jq -r 'to_entries[] | select(.value.protocol | endswith("-argo")) | .key' "$NODES_FILE")
[ "${#ARGO_TAGS[@]}" -eq 2 ]
[ -s "$TRACE_FILE" ]
grep -F -- '--url http://127.0.0.1:18441' "$TRACE_FILE" >/dev/null
grep -F -- '--url http://127.0.0.1:18442' "$TRACE_FILE" >/dev/null
[ -s "$RUNTIME_DIR/${ARGO_TAGS[0]}.pid" ]
[ -s "$RUNTIME_DIR/${ARGO_TAGS[1]}.pid" ]
! cmp -s "$RUNTIME_DIR/${ARGO_TAGS[0]}.pid" "$RUNTIME_DIR/${ARGO_TAGS[1]}.pid"
printf 'PASS auto_install creates independently named WS/XHTTP nodes and tunnel URLs, domains, PIDs\n'
sub_build_file
LINKS_FILE="$(sub_links_file)"
[ "$(wc -l <"$LINKS_FILE")" -eq 2 ]
grep -F 'type=ws' "$LINKS_FILE" >/dev/null
grep -F 'type=xhttp' "$LINKS_FILE" >/dev/null
printf 'PASS subscription links contain WS and XHTTP VLESS URIs\n'
[ "$(wc -l <"$REPORT_CALLS")" -ge 2 ]
grep -F 'type=ws' "$REPORT_MERGED" >/dev/null
grep -F 'type=xhttp' "$REPORT_MERGED" >/dev/null
[ -s "$(substore_last_uploaded_file)" ]
printf 'PASS production Sub-Store report callback uploaded and verified both links\n'
