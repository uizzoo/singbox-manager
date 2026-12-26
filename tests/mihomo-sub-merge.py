#!/usr/bin/env python3
import json
import os
import subprocess
import tempfile
import threading
import unittest
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


class FakeSubStore:
    def __init__(self, content=None, name='测试订阅'):
        self.name = name
        self.content = content
        self.exists = content is not None
        self.requests = []
        self.fail_single = None
        self.fail_single_once = False
        self.duplicate_post = False
        self.server = None
        self.thread = None
        self.port = None

    def start(self):
        store = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def _send(self, code, obj):
                data = json.dumps(obj, ensure_ascii=False).encode('utf-8')
                self.send_response(code)
                self.send_header('Content-Type', 'application/json; charset=utf-8')
                self.send_header('Content-Length', str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def _body(self):
                n = int(self.headers.get('Content-Length', '0'))
                if not n:
                    return {}
                return json.loads(self.rfile.read(n).decode('utf-8'))

            def _record(self):
                parsed = urllib.parse.urlparse(self.path)
                store.requests.append((self.command, urllib.parse.unquote(parsed.path)))

            def do_GET(self):
                self._record()
                parsed = urllib.parse.urlparse(self.path)
                path = urllib.parse.unquote(parsed.path)
                if path == '/api/subs':
                    data = []
                    if store.exists:
                        data.append({'name': store.name, 'source': 'local', 'content': store.content})
                    self._send(200, {'status': 'success', 'data': data})
                    return
                if path == '/api/sub/' + store.name:
                    if store.fail_single in (500, 502, 503, 504):
                        code = store.fail_single
                        if store.fail_single_once:
                            store.fail_single = None
                        self._send(code, {'status': 'failed', 'message': 'Internal Server Error'})
                        return
                    if not store.exists:
                        self._send(500, {'status': 'failed', 'message': 'Internal Server Error'})
                        return
                    self._send(200, {'status': 'success', 'data': {'name': store.name, 'source': 'local', 'content': store.content}})
                    return
                self._send(404, {'status': 'error', 'error': {'code': 'RESOURCE_NOT_FOUND'}})

            def do_POST(self):
                self._record()
                body = self._body()
                if self.path != '/api/subs':
                    self._send(404, {'status': 'error', 'error': {'code': 'RESOURCE_NOT_FOUND'}})
                    return
                if store.exists or store.duplicate_post:
                    self._send(400, {'status': 'failed', 'error': {'code': 'DUPLICATE_KEY'}})
                    return
                store.name = body.get('name', store.name)
                store.content = body.get('content', '')
                store.exists = True
                self._send(201, {'status': 'success', 'data': {'name': store.name, 'source': 'local', 'content': store.content}})

            def do_PATCH(self):
                self._record()
                body = self._body()
                if not self.path.startswith('/api/sub/'):
                    self._send(404, {'status': 'error', 'error': {'code': 'RESOURCE_NOT_FOUND'}})
                    return
                if not store.exists:
                    self._send(404, {'status': 'error', 'error': {'code': 'RESOURCE_NOT_FOUND'}})
                    return
                store.content = body.get('content', store.content)
                self._send(200, {'status': 'success', 'data': {'name': store.name, 'source': 'local', 'content': store.content}})

        self.server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        return self

    def stop(self):
        if self.server:
            self.server.shutdown()
            self.server.server_close()

    @property
    def base(self):
        return 'http://127.0.0.1:%d' % self.port


class MihomoSubMergeTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix='mhsub-')
        self.base_dir = os.path.join(self.tmp, 'etc')
        self.links = os.path.join(self.tmp, 'local-links.txt')

    def tearDown(self):
        subprocess.run(['rm', '-rf', self.tmp], check=False)

    def run_bash(self, script, env=None):
        e = os.environ.copy()
        e['MMB_TEST_MODE'] = '1'
        e['BASE_DIR'] = self.base_dir
        e['MIHOMO_BIN'] = os.environ.get('MIHOMO_BIN', '/tmp/mh/mihomo')
        if env:
            e.update(env)
        return subprocess.run(['bash', '-c', script], cwd=ROOT, env=e, text=True, capture_output=True, timeout=40)

    def push(self, store, local, name='测试订阅'):
        with open(self.links, 'w', encoding='utf-8') as f:
            f.write(local + '\n')
        script = '. src/mh.sh\nlink_all() { cat "$LOCAL_LINKS_FILE"; }\nsub_push\n'
        env = {
            'LOCAL_LINKS_FILE': self.links,
            'MMB_SUB_BACKEND': store.base,
            'MMB_SUB_NAME': name,
            'MMB_SUB_TOKEN': 'tok',
        }
        return self.run_bash(script, env)

    def test_block_replace_and_same_ip_other_port_preserved(self):
        old = 'vless://old@203.0.113.10:443?type=tcp#旧'
        third = 'vless://third@198.51.100.22:443?type=tcp#其他'
        same_ip_other_port = 'vless://same@203.0.113.10:8443?type=tcp#同IP其他端口'
        store = FakeSubStore(old + '\n\n' + same_ip_other_port + '\n\n' + third + '\n').start()
        try:
            new = 'vless://new@203.0.113.10:443?type=tcp#新'
            r = self.push(store, new)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertEqual(store.content, same_ip_other_port + '\n\n' + third + '\n\n' + new + '\n')
            self.assertEqual(store.requests[0][0], 'GET')
            self.assertTrue(any(m == 'PATCH' for m, _ in store.requests))
            baseline = os.path.join(self.base_dir, 'sub', 'last-uploaded.txt')
            self.assertTrue(os.path.isfile(baseline))
            with open(baseline, encoding='utf-8') as f:
                self.assertEqual(f.read(), new + '\n')
        finally:
            store.stop()

    def test_legacy_flat_input_is_blocked_with_blank_lines(self):
        old = 'vless://old@203.0.113.10:443?type=tcp#旧'
        third = 'vless://third@198.51.100.22:443?type=tcp#其他'
        store = FakeSubStore(old + '\n' + third + '\n').start()
        try:
            new = 'vless://new@203.0.113.10:443?type=tcp#新'
            r = self.push(store, new)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertEqual(store.content, third + '\n\n' + new + '\n')
        finally:
            store.stop()

    def test_missing_subscription_post_then_snell_identity(self):
        store = FakeSubStore(None).start()
        try:
            new = 'snell://newsecret@203.0.113.10:24443?version=6&mode=default&reuse=1#香港'
            r = self.push(store, new)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertEqual([m for m, p in store.requests if m == 'POST'], ['POST'])
            self.assertEqual(store.content, new + '\n')
            old_surge = '香港 = snell, 203.0.113.10, 24443, psk=oldsecret, version=6'
            store.content = old_surge + '\n'
            new_uri = 'snell://newsecret@203.0.113.10:24443?version=6&mode=default&reuse=1#新香港'
            r = self.push(store, new_uri)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertEqual(store.content, new_uri + '\n')
        finally:
            store.stop()

    def test_domain_port_identity_and_different_port_preserved(self):
        old = 'vless://old@cdn.example:443?type=ws&host=edge.example#旧'
        third = 'vless://third@node.example:8443?type=tcp#其他端口'
        store = FakeSubStore(old + '\n\n' + third + '\n').start()
        try:
            new = 'vless://new@CDN.Example:443?type=xhttp&path=%2Fxhttp&mode=auto#新'
            r = self.push(store, new)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertEqual(store.content, third + '\n\n' + new + '\n')
            old_snell = '香港 Snell = snell, node.example, 24443, psk=oldsecret, version=6'
            store.content = old_snell + '\n'
            new_snell = 'snell://newsecret@node.example:24443?version=6&mode=default&reuse=1#新香港'
            r = self.push(store, new_snell)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertEqual(store.content, new_snell + '\n')
        finally:
            store.stop()

    def test_500_single_get_uses_list_baseline(self):
        old = 'vless://old@203.0.113.10:443?type=tcp#旧'
        third = 'vless://third@198.51.100.22:443?type=tcp#其他'
        store = FakeSubStore(old + '\n\n' + third + '\n').start()
        store.fail_single = 500
        store.fail_single_once = True
        try:
            new = 'vless://new@203.0.113.10:443?type=tcp#新'
            r = self.push(store, new)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertEqual(store.content, third + '\n\n' + new + '\n')
        finally:
            store.stop()


if __name__ == '__main__':
    unittest.main(verbosity=2)
