#!/usr/bin/env bash
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BASE_DIR="$(mktemp -d /tmp/xm-independent-topology.XXXXXX)"
trap 'rm -rf "${BASE_DIR:?}"' EXIT
LIB_DIR="$BASE_DIR/lib" CERT_DIR="$BASE_DIR/certs" LOG_DIR="$BASE_DIR/logs" RUNTIME_DIR="$BASE_DIR/runtime"
NODES_FILE="$BASE_DIR/nodes.json" SECRETS_FILE="$BASE_DIR/secrets.json" CONFIG_FILE="$BASE_DIR/config.json" SETTING_FILE="$BASE_DIR/settings.json"
mkdir -p "$BASE_DIR/certs"
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$BASE_DIR/certs/test.key" -out "$BASE_DIR/certs/test.crt" -subj /CN=test.example -days 1 >/dev/null 2>&1
SOURCE_ROOT="$ROOT"
source "$ROOT/lib-xray/env.sh"
source "$(xm_module_path storage)"
source "$ROOT/lib-xray/render.sh"
print_err() { printf '%s\n' "$*" >&2; }
print_warn() { :; }
manager_env_or_setting() { printf '%s' "$2"; }
render_aux_configs() { :; }
XRAY_BIN=/tmp/argo-e2e/bin/xray
[ -x "$XRAY_BIN" ] || { echo "Required real Xray binary missing: $XRAY_BIN" >&2; exit 1; }
init_storage
export BASE_DIR
jq -n '{w:{protocol:"vless-ws-cdn",port:18443,ws_path:"/w",certificate_path:(env.BASE_DIR+"/certs/test.crt"),key_path:(env.BASE_DIR+"/certs/test.key")},x:{protocol:"vless-xhttp-cdn",port:19443,ws_path:"/x",certificate_path:(env.BASE_DIR+"/certs/test.crt"),key_path:(env.BASE_DIR+"/certs/test.key")},a:{protocol:"vless-ws-argo",port:8001,argo_mode:"temp"},b:{protocol:"vless-xhttp-argo",port:8002,argo_mode:"temp"}}' >"$NODES_FILE"
printf '%s\n' '{"w":{"uuid":"11111111-1111-4111-8111-111111111111"},"x":{"uuid":"22222222-2222-4222-8222-222222222222"},"a":{"uuid":"33333333-3333-4333-8333-333333333333"},"b":{"uuid":"44444444-4444-4444-8444-444444444444"}}' >"$SECRETS_FILE"
render_config
jq -e '[.inbounds[] | select((.tag=="w" and .port==18443 and .listen=="0.0.0.0") or (.tag=="x" and .port==19443 and .listen=="0.0.0.0") or (.tag=="a" and .port==8001 and .listen=="127.0.0.1") or (.tag=="b" and .port==8002 and .listen=="127.0.0.1"))] | length==4' "$CONFIG_FILE" >/dev/null
"$XRAY_BIN" run -test -c "$CONFIG_FILE" >/dev/null
echo 'PASS independent CDN and Argo topology'
cp "$CONFIG_FILE" "$BASE_DIR/valid.json"
jq '.b.port=8001' "$NODES_FILE" >"$BASE_DIR/duplicate.json"
mv "$BASE_DIR/duplicate.json" "$NODES_FILE"
if render_config 2>"$BASE_DIR/error"; then echo 'FAIL duplicate port accepted' >&2; exit 1; fi
cmp "$CONFIG_FILE" "$BASE_DIR/valid.json"
grep -q '节点端口冲突' "$BASE_DIR/error"
echo 'PASS duplicate ports rejected with previous config preserved'
