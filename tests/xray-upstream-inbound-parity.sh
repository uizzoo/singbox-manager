#!/usr/bin/env bash
set -eEuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REF="${XRAY_UPSTREAM_RENDER:-/tmp/famintt-xray-reference.mPZHq8/lib/render.sh}"
[[ -f "$REF" ]] || { printf 'Set XRAY_UPSTREAM_RENDER to the upstream lib/render.sh file\n' >&2; exit 1; }
BASE_DIR="$(mktemp -d /tmp/xm-inbound-parity.XXXXXX)"
trap 'rm -rf "${BASE_DIR:?}"' EXIT
NODES_FILE="$BASE_DIR/nodes.json" SECRETS_FILE="$BASE_DIR/secrets.json"
source "$ROOT/lib-common/storage.sh"
source "$ROOT/lib-common/io.sh"
source "$ROOT/lib-common/fmt.sh"
source "$ROOT/lib-xray/render.sh"
print_err(){ printf '%s\n' "$*" >&2; }; print_warn(){ :; }
jq -n '
  {wr:{protocol:"vless-reality",name:"Reality",port:14001,reality_server:"reality.example",private_key:"priv",short_id:"a1"},
   xr:{protocol:"vless-xhttp-reality",name:"XHTTP reality",port:14002,reality_server:"reality.example",private_key:"priv",short_id:"a2",ws_path:"/xr"},
   gr:{protocol:"vless-grpc-reality",name:"gRPC reality",port:14003,reality_server:"reality.example",private_key:"priv",short_id:"a3",ws_path:"/gr"},
   wc:{protocol:"vless-ws-cdn",name:"WS CDN",port:14004,cdn_sni:"origin.example",certificate_path:"/cert",key_path:"/key",ws_path:"/wc"},
   xc:{protocol:"vless-xhttp-cdn",name:"XHTTP CDN",port:14005,cdn_sni:"origin.example",certificate_path:"/cert",key_path:"/key",ws_path:"/xc"},
   gc:{protocol:"vless-grpc-cdn",name:"gRPC CDN",port:14006,cdn_sni:"origin.example",certificate_path:"/cert",key_path:"/key",ws_path:"/gc"},
   wa:{protocol:"vless-ws-argo",name:"WS Argo",port:14007,argo_mode:"temp",endpoint_domain:"wa.example",ws_path:"/wa"},
   xa:{protocol:"vless-xhttp-argo",name:"XHTTP Argo",port:14008,argo_mode:"temp",endpoint_domain:"xa.example",ws_path:"/xa"},
   ga:{protocol:"vless-grpc-argo",name:"gRPC Argo",port:14009,argo_mode:"temp",endpoint_domain:"ga.example",ws_path:"/ga"}}
' >"$NODES_FILE"

jq -n '{wr:{uuid:"11111111-1111-4111-8111-111111111111"},xr:{uuid:"22222222-2222-4222-8222-222222222222"},gr:{uuid:"33333333-3333-4333-8333-333333333333"},wc:{uuid:"44444444-4444-4444-8444-444444444444"},xc:{uuid:"55555555-5555-4555-8555-555555555555"},gc:{uuid:"66666666-6666-4666-8666-666666666666"},wa:{uuid:"77777777-7777-4777-8777-777777777777"},xa:{uuid:"88888888-8888-4888-8888-888888888888"},ga:{uuid:"99999999-9999-4999-8999-999999999999"}}' >"$SECRETS_FILE"
export XM_XHTTP_MODE=auto
for tag in wr xr gr wc xc gc wa xa ga; do
  actual="$(render_inbound_for_tag "$tag" | jq -S 'if .listen=="127.0.0.1" then .listen="0.0.0.0" else . end | del(.sniffing)')"
  expected="$( ( source "$REF"; render_inbound_for_tag "$tag" ) | jq -S 'del(.sniffing)')"
  # Intentional production difference: TEMP XHTTP must survive endpoint rotation
  # without rerendering. Do not normalize named, CDN or Reality host checks.
  if [ "$tag" = "xa" ]; then
    jq -e ' .streamSettings.xhttpSettings.host == "" ' <<<"$actual" >/dev/null
    expected="$(jq -S '.streamSettings.xhttpSettings.host = ""' <<<"$expected")"
  fi
  [[ "$actual" == "$expected" ]] || { printf 'Mismatch for %s\nactual: %s\nexpected: %s\n' "$tag" "$actual" "$expected" >&2; exit 1; }
done
echo 'PASS upstream VLESS inbound JSON parity (intentional differences: Argo loopback, sniffing, TEMP XHTTP empty host)'
