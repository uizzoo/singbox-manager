#!/usr/bin/env python3
"""Bounded direct-only XHTTP test using a real shell renderer.

--validate-only renders and runs Xray -test without listeners or network.
--run-live explicitly authorizes ONE temporary Quick Tunnel. No nginx/VPS/service
changes. The imported Harness supplies fixture, restricted relay, client, request
hash assertions and process cleanup. Artifacts are retained in a printed temp dir.
"""
import argparse
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import signal
import socket
import subprocess
import sys
import time
from urllib.parse import urlsplit

HERE = Path(__file__).resolve().parent
HARNESS_PATH = HERE / "xray-argo-live-e2e.py"
PRODUCTION_RENDERER = HERE.parent / "lib-xray" / "render.sh"
DEFAULT_UPSTREAM = Path("/tmp/famintt-xray-reference.mPZHq8")


def load_harness():
    spec = importlib.util.spec_from_file_location("xray_argo_live_e2e", HARNESS_PATH)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def parse_args():
    p = argparse.ArgumentParser(description=__doc__)
    operation = p.add_mutually_exclusive_group(required=True)
    operation.add_argument("--run-live", action="store_true")
    operation.add_argument("--validate-only", action="store_true")
    source = p.add_mutually_exclusive_group()
    source.add_argument("--production-renderer", action="store_true",
                        help="use current src/lib-xray/render.sh (not packaged dist)")
    source.add_argument("--upstream", type=Path, default=DEFAULT_UPSTREAM)
    p.add_argument("--xray", default="/tmp/argo-e2e/bin/xray")
    p.add_argument("--cloudflared", default="/tmp/argo-e2e/bin/cloudflared")
    p.add_argument("--curl", default="curl")
    p.add_argument("--egress", default="http://127.0.0.1:7890")
    p.add_argument("--fixture-host", default="127.0.0.1", choices=["127.0.0.1"])
    p.add_argument("--fixture-port", type=int, default=18085)
    p.add_argument("--relay-port", type=int, default=18086)
    p.add_argument("--xray-port", type=int, default=18082)
    p.add_argument("--socks-port", type=int, default=18081)
    p.add_argument("--bytes", type=int, default=262144)
    p.add_argument("--ready-timeout", type=int, default=60)
    p.add_argument("--request-timeout", type=int, default=75)
    p.add_argument("--stream-seconds", type=int, default=32)
    a = p.parse_args()
    if not (15 <= a.ready_timeout <= 120 and 4096 <= a.bytes <= 1048576
            and 31 <= a.stream_seconds <= 60
            and a.stream_seconds + 15 <= a.request_timeout <= 90):
        p.error("bounds: ready-timeout 15..120, bytes 4096..1048576, stream-seconds 31..60; request-timeout stream+15..90")
    ports = [a.fixture_port, a.relay_port, a.xray_port, a.socks_port]
    if len(set(ports)) != 4 or not all(1024 <= port <= 65535 for port in ports):
        p.error("four distinct unprivileged ports required")
    proxy = urlsplit(a.egress)
    if proxy.scheme != "http" or not proxy.hostname or not proxy.port or proxy.username or proxy.password:
        p.error("egress must be an unauthenticated http://host:port URL")
    a.egress_config = {"tag": "egress", "protocol": "http", "settings": {
        "servers": [{"address": proxy.hostname, "port": proxy.port}]}}
    for field in (["xray"] if a.validate_only else ["xray", "cloudflared", "curl"]):
        found = shutil.which(getattr(a, field))
        if not found:
            p.error("missing executable: " + getattr(a, field))
        setattr(a, field, str(Path(found).resolve()))
    a.source = PRODUCTION_RENDERER if a.production_renderer else a.upstream.resolve() / "xm.sh"
    if not a.source.is_file():
        p.error("missing renderer entrypoint: " + str(a.source))
    a.curl_egress = a.egress
    a.alpn = "both"
    a.fingerprint = "chrome"
    a.connector_protocol = "http2"
    a.edge_ip_version = "4"
    a.payload_bytes = a.bytes
    return a


def render_inbound(a, h):
    """Source the actual renderer; never synthesize or patch its inbound."""
    state = h.work / "renderer-state"
    state.mkdir(mode=0o700)
    env = {k: v for k, v in h.env.items() if not k.startswith("XM_XHTTP_")
           and k not in ("BASH_ENV", "ENV")}
    env.update(BASE_DIR=str(state), LIB_DIR=str(state / "lib"), XRAY_BIN=a.xray,
               XM_TEST_MODE="1", SOURCE=str(a.source), TAG="live-xhttp")
    node = {"live-xhttp": {"protocol": "vless-xhttp-argo", "name": "live-xhttp",
            "port": a.xray_port, "endpoint_domain": h.domain,
            "argo_mode": "temp", "ws_path": "/xh"}}
    secret = {"live-xhttp": {"uuid": h.ident}}
    if a.production_renderer:
        nodes, secrets = state / "nodes.json", state / "secrets.json"
        nodes.write_text(json.dumps(node))
        secrets.write_text(json.dumps(secret))
        env.update(NODES_FILE=str(nodes), SECRETS_FILE=str(secrets))
        setup = 'source "$SOURCE"; render_inbound_for_tag "$TAG"'
        source_files = [a.source]
        commit = None
    else:
        env.update(NODE_JSON=json.dumps(node), SECRET_JSON=json.dumps(secret))
        setup = ('source "$SOURCE"; init_storage; printf "%s\n" "$NODE_JSON" >"$NODES_FILE"; '
                 'printf "%s\n" "$SECRET_JSON" >"$SECRETS_FILE"; render_inbound_for_tag "$TAG"')
        source_files = [a.source, a.upstream / "lib" / "render.sh"]
        rev = subprocess.run(["git", "rev-parse", "HEAD"], cwd=a.upstream,
                             capture_output=True, text=True, timeout=5)
        commit = rev.stdout.strip() if rev.returncode == 0 else None
    result = subprocess.run(["bash", "-c", setup], cwd=a.source.parent, env=env,
                            capture_output=True, text=True, timeout=20)
    (h.work / "render.stderr").write_text(result.stderr)
    if result.returncode:
        raise RuntimeError("RENDER_FAILED: " + (result.stderr + result.stdout)[-2000:])
    inbound = json.loads(result.stdout)
    stream = inbound["streamSettings"]
    assert inbound["port"] == a.xray_port and inbound["protocol"] == "vless"
    assert stream["network"] == "xhttp" and stream["security"] == "none"
    # Intentional difference: production TEMP inbound host is rotation-independent.
    # Upstream still pins the domain; clients retain endpoint SNI/Host in both cases.
    inbound_host = "" if a.production_renderer else h.domain
    assert stream["xhttpSettings"] == {"path": "/xh", "host": inbound_host, "mode": "auto"}
    if a.production_renderer:
        assert inbound["listen"] == "127.0.0.1"
    h.config("rendered-inbound", inbound)
    h.emit("renderer", source=str(a.source), source_commit=commit,
           source_sha256={str(f): hashlib.sha256(f.read_bytes()).hexdigest() for f in source_files},
           generated=inbound, configuration_source="production" if a.production_renderer else "upstream")
    return inbound


def server_config(a, h):
    inbound = render_inbound(a, h)
    # Only outbound is test-specific: relay accepts exactly the local fixture.
    config = {"log": {"loglevel": "debug"}, "inbounds": [inbound], "outbounds": [
        {"protocol": "socks", "settings": {"servers": [{"address": "127.0.0.1", "port": a.relay_port}]}}]}
    path = h.config("rendered-server", config)
    checked = subprocess.run([a.xray, "run", "-test", "-c", path], env=h.env,
                             capture_output=True, text=True, timeout=15)
    (h.work / "xray-config-check.log").write_text(checked.stdout + checked.stderr)
    h.emit("config_validation", passed=checked.returncode == 0, config=path,
           exit=checked.returncode, text=checked.stdout + checked.stderr)
    if checked.returncode:
        raise RuntimeError("XRAY_CONFIG_REJECTED")
    return path


def run(a, h):
    h.layer = "render-and-config-validation"
    if a.validate_only:
        h.domain = "offline-validation.trycloudflare.com"
        server_config(a, h)
        h.emit("result", passed=True, scope="offline-config-only", transport_tested=False)
        return
    for port in (a.socks_port, a.xray_port, a.fixture_port, a.relay_port):
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", port))
    for name in ("xray", "cloudflared", "curl"):
        flags = ["--version"] if name == "curl" else ["version"]
        info = subprocess.run([getattr(a, name)] + flags, env=h.env,
                              capture_output=True, text=True, timeout=10)
        h.emit("version", name=name, exit=info.returncode, text=info.stdout + info.stderr)
        if info.returncode:
            raise RuntimeError("VERSION_CHECK_FAILED: " + name)
    h.fixture()
    h.fixture_relay()
    h.layer = "quick-tunnel-registration"
    cloud = h.launch([a.cloudflared, "tunnel", "--config", str(h.cf_config),
                      "--no-autoupdate", "--protocol", "http2", "--edge-ip-version", "4",
                      "--metrics", "127.0.0.1:0", "--url", "http://127.0.0.1:" + str(a.xray_port)],
                     "cloudflared-quick-tunnel")
    log = h.work / "cloudflared-quick-tunnel.log"
    deadline = time.monotonic() + a.ready_timeout
    # One shared budget: log-pending checks and public probes combined <=5.
    # Waiting only reads a local log; never start another tunnel or retry a suite.
    interval = max(3, (a.ready_timeout - 10) / 5)
    server = None
    last_end = time.monotonic() - interval
    reached = False
    for attempt in range(1, 6):
        time.sleep(max(0, interval - (time.monotonic() - last_end)))
        if time.monotonic() >= deadline:
            break
        if cloud.poll() is not None:
            raise RuntimeError("TUNNEL_PROCESS_EXITED")
        text = log.read_text(errors="replace") if log.exists() else ""
        domains = [d for d in re.findall(r"https://([a-z0-9-]+[.]trycloudflare[.]com)", text)
                   if d != "api.trycloudflare.com"]
        if not domains or "Registered tunnel connection" not in text:
            h.emit("readiness", attempt=attempt, max_attempts=5, status="hostname/registration pending")
            last_end = time.monotonic()
            continue
        if server is None:
            h.domain = domains[-1]
            h.layer = "render-and-config-validation"
            path = server_config(a, h)
            h.layer = "origin-listener-start"
            server = h.launch([a.xray, "run", "-c", path], "xray-rendered-server")
            h.ready(server, a.xray_port)
        h.layer = "public-edge-origin-readiness"
        remaining = min(8, deadline - time.monotonic())
        if remaining <= 0:
            break
        probe = subprocess.run([a.curl, "-q", "--noproxy", "", "--proxy", a.egress,
            "--silent", "--show-error", "--max-time", str(remaining), "--output", "/dev/null",
            "--write-out", "%{http_code}", "https://" + h.domain + "/xh/"],
            env=h.env, capture_output=True, text=True, timeout=remaining + 2)
        last_end = time.monotonic()
        h.emit("readiness", attempt=attempt, max_attempts=5, status=probe.stdout,
               curl_exit=probe.returncode, stderr=probe.stderr)
        if probe.returncode == 35:
            h.layer = "public-TLS-through-egress-proxy"
        if probe.returncode == 0 and probe.stdout == "400":
            reached = True
            break
    if not reached:
        raise RuntimeError("READINESS_FAILED: bounded five checks; inspect exact curl/connector/origin evidence")
    h.layer = "xhttp-client-start"
    client = h.client(h.domain, "direct", "auto", path="/xh")
    for kind in ("health", "blob", "upload", "stream"):
        h.layer = "xhttp-end-to-end-" + kind
        h.request("rendered/direct/auto/" + kind, kind)
        time.sleep(3)
    h.stop(client)
    h.layer = "negative-stopped-client"
    h.request("rendered/direct/auto/stopped-client", negative=True)
    h.emit("result", passed=True, scope="live-direct-only", quick_tunnel=h.domain,
           download_sha256=hashlib.sha256(h.download).hexdigest(),
           upload_sha256=hashlib.sha256(h.upload).hexdigest(),
           stream_sha256=hashlib.sha256(h.stream).hexdigest())


def main():
    a = parse_args()
    mod = load_harness()

    class RenderedHarness(mod.Harness):
        def emit(self, event, **values):
            if event == "artifacts":
                values["configuration_source"] = str(a.source) + " render_inbound_for_tag"
            return super().emit(event, **values)

    old_umask = os.umask(0o077)
    signal.signal(signal.SIGTERM, mod.interrupted)
    h = RenderedHarness(a)
    status = 1
    try:
        h.emit("scope", live=a.run_live, production_renderer=a.production_renderer,
               direct_only=True, connector="http2", mode="auto", alpn=["h2", "http/1.1"],
               egress=a.egress, maximum_readiness_attempts=5, minimum_probe_spacing_seconds=3)
        run(a, h)
        status = 0
    except (Exception, KeyboardInterrupt) as exc:
        h.emit("result", passed=False, layer=getattr(h, "layer", "setup"), error=str(exc))
        print("FAIL: " + str(exc), file=sys.stderr)
    finally:
        if not h.close():
            status = 1
        os.umask(old_umask)
    return status


if __name__ == "__main__":
    raise SystemExit(main())
