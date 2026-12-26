#!/usr/bin/env bash
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BASE_DIR="$(mktemp -d /tmp/xm-upstream-parity.XXXXXX)"
trap 'rm -rf "${BASE_DIR:?}"' EXIT
LIB_DIR="$BASE_DIR/lib" CERT_DIR="$BASE_DIR/certs" LOG_DIR="$BASE_DIR/logs" RUNTIME_DIR="$BASE_DIR/runtime"
NODES_FILE="$BASE_DIR/nodes.json" SECRETS_FILE="$BASE_DIR/secrets.json" CONFIG_FILE="$BASE_DIR/config.json" SETTING_FILE="$BASE_DIR/settings.json"
mkdir -p "$CERT_DIR"; : >"$CERT_DIR/cert"; : >"$CERT_DIR/key"
source "$ROOT/lib-common/storage.sh"
source "$ROOT/lib-common/io.sh"
source "$ROOT/lib-common/fmt.sh"
source "$ROOT/lib-xray/render.sh"
source "$ROOT/lib-xray/links.sh"
print_err(){ printf '%s\n' "$*" >&2; }; print_warn(){ :; }
manager_env_or_setting(){ printf '%s' "${2}"; }
get_public_ip(){ printf '203.0.113.9'; }
render_aux_configs(){ :; }
init_storage
jq -n --arg cf "$CERT_DIR/cert" --arg kf "$CERT_DIR/key" '{r:{protocol:"vless-xhttp-reality",name:"现实 XHTTP",port:18443,ws_path:"/xr",reality_server:"r.example",private_key:"priv",public_key:"pub",short_id:"abcd"},c:{protocol:"vless-xhttp-cdn",name:"CDN",port:19443,ws_path:"/xc",preferred_domain:"edge.example",cdn_sni:"origin.example",certificate_path:$cf,key_path:$kf,cdn_port:9443},a:{protocol:"vless-xhttp-argo",name:"Argo",port:20443,ws_path:"/xa",endpoint_domain:"tunnel.example",argo_mode:"temp"}}' >"$NODES_FILE"
printf '%s\n' '{"r":{"uuid":"11111111-1111-4111-8111-111111111111","private_key":"priv","argo_token":""},"c":{"uuid":"22222222-2222-4222-8222-222222222222"},"a":{"uuid":"33333333-3333-4333-8333-333333333333"}}' >"$SECRETS_FILE"
export XM_XHTTP_MODE=stream-up XM_XHTTP_SC_MIN_POSTS_INTERVAL_MS=17 XM_XHTTP_SC_MAX_EACH_POST_BYTES=2048 XM_XHTTP_SC_MAX_BUFFERED_POSTS=4
render_config
# Intentional upstream difference: only TEMP XHTTP inbound host is empty, so a
# rotating endpoint cannot stale it; outbound link Host/SNI remain the endpoint.
jq -e '
  ([.inbounds[]|select(.tag=="r")|.streamSettings.xhttpSettings|(.mode=="stream-up" and .host=="r.example" and .path=="/xr" and .scMinPostsIntervalMs==17 and .scMaxEachPostBytes==2048 and .scMaxBufferedPosts==4)]|all) and
  ([.inbounds[]|select(.tag=="c")|.streamSettings.xhttpSettings|(.mode=="stream-up" and .host=="origin.example" and .path=="/xc" and .scMinPostsIntervalMs==17)]|all) and
  ([.inbounds[]|select(.tag=="a")|(.listen=="127.0.0.1" and .streamSettings.xhttpSettings.host=="" and .streamSettings.xhttpSettings.path=="/xa")]|all)
' "$CONFIG_FILE" >/dev/null
link="$(build_share_link r 203.0.113.9)"
[[ "$link" == *'mode=stream-up'* && "$link" == *'extra=%7B%22scMinPostsIntervalMs%22%3A17'* && "$link" == *'#现实%20XHTTP'* ]]
cdn_link="$(build_share_link c 203.0.113.9)"
argo_link="$(build_share_link a 203.0.113.9)"
[[ "$cdn_link" == *'@edge.example:9443?'* && "$cdn_link" == *'sni=origin.example'* && "$cdn_link" == *'host=origin.example'* ]]
[[ "$argo_link" == *'@tunnel.example:443?'* && "$argo_link" == *'sni=tunnel.example'* && "$argo_link" == *'host=tunnel.example'* ]]
# Link generation follows the committed config even when process overrides differ.
unset XM_XHTTP_MODE XM_XHTTP_SC_MIN_POSTS_INTERVAL_MS XM_XHTTP_SC_MAX_EACH_POST_BYTES XM_XHTTP_SC_MAX_BUFFERED_POSTS
link="$(build_share_link r 203.0.113.9)"
[[ "$link" == *'mode=stream-up'* && "$link" == *'extra=%7B%22scMinPostsIntervalMs%22%3A17'* ]]
jq -n --argjson inbound '{"tag":"r","streamSettings":{"network":"xhttp","xhttpSettings":{"path":"/p","host":"h","mode":"auto"}}}' '{inbounds:[$inbound]}' >"$CONFIG_FILE"
export XM_XHTTP_MODE=auto XM_XHTTP_SC_MIN_POSTS_INTERVAL_MS=bad XM_XHTTP_SC_MAX_EACH_POST_BYTES=1 XM_XHTTP_SC_MAX_BUFFERED_POSTS=2048
[[ "$(xhttp_settings_json /p h direct)" == *'"scMinPostsIntervalMs":30'* ]]
[[ "$(xhttp_settings_json /p h direct)" == *'"scMaxEachPostBytes":1024'* ]]
[[ "$(xhttp_settings_json /p h direct)" == *'"scMaxBufferedPosts":1024'* ]]
# TUIC is a single sidecar; reject a second record before replacing the last valid config.
jq -n '{t1:{protocol:"tuic-v5",name:"one",port:21443},t2:{protocol:"tuic-v5",name:"two",port:21444}}' >"$NODES_FILE"
cp "$CONFIG_FILE" "$BASE_DIR/last-valid.json"
if render_config 2>"$BASE_DIR/tuic-error"; then
  echo 'Expected multiple TUIC nodes to be rejected' >&2
  exit 1
fi
grep -q 'TUIC v5 目前只支持一个 sidecar 节点' "$BASE_DIR/tuic-error"
cmp -s "$BASE_DIR/last-valid.json" "$CONFIG_FILE"
jq 'del(.t2)' "$NODES_FILE" >"$BASE_DIR/nodes-one.json"
mv "$BASE_DIR/nodes-one.json" "$NODES_FILE"
xray_validate_topology

echo 'PASS upstream XHTTP settings and config-derived links; TUIC singleton preserves config'
