#!/usr/bin/env python3
"""Offline real-Xray regression: TEMP endpoint rotation must not stale inbound Host.

Uses production render_config/build_share_link, loopback HTTP probes only, no CF,
DNS, service changes or downloads. HTTP 400 means our deliberately invalid XHTTP
sequence reached transport validation; 404 means Host/path rejection, NOT VLESS
authentication success. Requires bash, jq and --xray (default local e2e binary).
Artifacts (including configs/logs) are retained in the printed temporary directory.
"""
import argparse
import copy
import http.client
import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import time
from contextlib import contextmanager
from urllib.parse import parse_qs, urlsplit

ROOT = Path(__file__).resolve().parents[1]
D1 = "d1-rotation.trycloudflare.com"
D2 = "d2-rotation.trycloudflare.com"
UUID = "11111111-1111-4111-8111-111111111111"
PATH = "/rotation-secret-path"


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


class Regression:
    def __init__(self, xray):
        self.xray = str(Path(xray).resolve())
        self.work = Path(tempfile.mkdtemp(prefix="xm-xhttp-rotation-"))
        print("ARTIFACTS", self.work, flush=True)
        # Do not inherit user tuning/settings, proxy variables or shell startup hooks.
        self.env = {"PATH": os.environ["PATH"], "HOME": str(self.work),
                    "ROOT": str(ROOT), "BASE_DIR": str(self.work),
                    "XRAY_BIN": self.xray, "NODES_FILE": str(self.work / "nodes.json"),
                    "SECRETS_FILE": str(self.work / "secrets.json"),
                    "SETTING_FILE": str(self.work / "settings.json"),
                    "CONFIG_FILE": str(self.work / "config.json")}
        (self.work / "settings.json").write_text("{}")
        (self.work / "secrets.json").write_text(json.dumps({
            "temp": {"uuid": UUID}, "named": {"uuid": UUID, "argo_token": "offline-token"}}))
        self.nodes = {
            "temp": {"protocol": "vless-xhttp-argo", "name": "rotation",
                     "port": free_port(), "argo_mode": "temp", "endpoint_domain": D1, "ws_path": PATH},
            "named": {"protocol": "vless-xhttp-argo", "name": "named",
                      "port": free_port(), "argo_mode": "token", "endpoint_domain": "named.example", "ws_path": PATH}}
        while self.nodes["named"]["port"] == self.nodes["temp"]["port"]:
            self.nodes["named"]["port"] = free_port()
        self.save_nodes()

    def save_nodes(self):
        (self.work / "nodes.json").write_text(json.dumps(self.nodes))

    def shell(self, command):
        setup = '''set -eEuo pipefail
source "$ROOT/lib-common/storage.sh"
source "$ROOT/lib-common/io.sh"
source "$ROOT/lib-common/fmt.sh"
source "$ROOT/lib-common/settings.sh"
source "$ROOT/lib-xray/render.sh"
source "$ROOT/lib-xray/links.sh"
# No sidecar nodes in this fixture; do not invoke unrelated service integration.
render_aux_configs() { :; }
print_err() { printf "%s\n" "$*" >&2; }
print_warn() { printf "%s\n" "$*" >&2; }
'''
        result = subprocess.run(["bash", "-c", setup + command], env=self.env,
                                text=True, capture_output=True, timeout=30)
        assert result.returncode == 0, result.stderr + result.stdout
        return result.stdout

    @contextmanager
    def server(self, label, config):
        file = self.work / (label + ".json")
        file.write_text(json.dumps(config, indent=2))
        check = subprocess.run([self.xray, "run", "-test", "-c", str(file)],
                               env=self.env, capture_output=True, text=True, timeout=15)
        (self.work / (label + "-check.log")).write_text(check.stdout + check.stderr)
        assert check.returncode == 0, check.stdout + check.stderr
        with (self.work / (label + ".log")).open("w") as log:
            proc = subprocess.Popen([self.xray, "run", "-c", str(file)],
                                    env=self.env, stdout=log, stderr=log)
            try:
                deadline = time.monotonic() + 5
                while True:
                    assert proc.poll() is None, "Xray exited: " + str(file)
                    try:
                        with socket.create_connection(("127.0.0.1", config["inbounds"][0]["port"]), timeout=.2):
                            break
                    except OSError:
                        if time.monotonic() >= deadline:
                            raise AssertionError("Xray listener readiness timeout")
                        time.sleep(.05)
                yield
            finally:
                proc.terminate()
                try:
                    proc.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait(timeout=5)

    def probe(self, port, host, path=PATH):
        conn = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
        try:
            # Valid path, but invalid sequence: reaches XHTTP validation, never VLESS.
            conn.request("POST", path + "/test-session/not-a-sequence", body=b"", headers={"Host": host})
            response = conn.getresponse()
            response.read()
            return response.status
        finally:
            conn.close()

    def link(self, endpoint, target=None):
        link = self.shell('build_share_link temp 127.0.0.1').strip()
        parsed = urlsplit(link)
        query = parse_qs(parsed.query)
        assert parsed.hostname == (target or endpoint), link
        assert parsed.username == UUID and parsed.port == 443, link
        for key, value in {"sni": endpoint, "host": endpoint, "path": PATH,
                           "security": "tls", "type": "xhttp", "mode": "auto"}.items():
            assert query[key] == [value], (key, link)
        print("PASS share link", link, flush=True)

    def run(self):
        version = subprocess.check_output([self.xray, "version"], env=self.env, text=True, timeout=5)
        print(version.strip(), flush=True)
        self.shell("render_config")
        original = (self.work / "config.json").read_bytes()
        config = json.loads(original)
        inbound = next(i for i in config["inbounds"] if i["tag"] == "temp")
        named = next(i for i in config["inbounds"] if i["tag"] == "named")
        port = inbound["port"]
        assert inbound["listen"] == named["listen"] == "127.0.0.1"
        assert inbound["settings"] == {"clients": [{"id": UUID, "name": "rotation"}], "decryption": "none"}
        assert inbound["streamSettings"]["security"] == "none"
        assert named["streamSettings"]["xhttpSettings"] == {"host": "named.example", "path": PATH, "mode": "auto"}
        # Explicit transport controls only: never patch the production regression config.
        for label, host, expected in [("control-stale-D1", D1, [400, 404]),
                                      ("control-empty-host", "", [400, 400])]:
            control = copy.deepcopy(inbound)
            control["streamSettings"]["xhttpSettings"]["host"] = host
            test_config = {"inbounds": [control], "outbounds": [{"protocol": "blackhole"}]}
            with self.server(label, test_config):
                statuses = [self.probe(port, h) for h in (D1, D2)]
                print(label, "D1/D2 HTTP", statuses, flush=True)
                assert statuses == expected, (label, statuses, expected)
        self.link(D1)
        # Start exactly the production config from D1, then rotate metadata only.
        with self.server("production-before-rotation", config):
            assert self.probe(port, D1) == 400
            self.nodes["temp"]["endpoint_domain"] = D2
            self.save_nodes()
            self.link(D2)
            self.nodes["temp"]["preferred_domain"] = "preferred.example"
            self.save_nodes()
            self.link(D2, "preferred.example")
            assert (self.work / "config.json").read_bytes() == original, "rotation unexpectedly rerendered"
            statuses = [self.probe(port, h) for h in (D1, D2)]
            print("production metadata-only rotation D1/D2 HTTP", statuses, flush=True)
            assert statuses == [400, 400], "stale TEMP inbound Host rejects rotated endpoint: " + str(statuses)
            assert self.probe(port, D2, "/wrong-path") == 404, "path guard lost"
            assert self.probe(named["port"], "named.example") == 400
            assert self.probe(named["port"], D2) == 404, "named host guard lost"
        assert inbound["streamSettings"]["xhttpSettings"] == {"host": "", "path": PATH, "mode": "auto"}
        self.shell("render_config")
        assert json.loads((self.work / "config.json").read_text()) == config, "endpoint-only change altered inbound"
        print("PASS production TEMP rotation, path/UUID/loopback invariants, named Host guard and D2 links", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--xray", default="/tmp/argo-e2e/bin/xray")
    Regression(parser.parse_args().xray).run()
