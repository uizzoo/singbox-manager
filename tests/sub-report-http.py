#!/usr/bin/env python3
"""Real loopback HTTP regression: production bash + jq + real curl (argument logging only).
Run: python3 src/tests/sub-report-http.py
Only disposable temp state and 127.0.0.1 are used; never loads manager settings.
"""
import contextlib
import json
import os
import re
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import quote, unquote

REPORT = Path(__file__).resolve().parents[1] / "lib-common/sub-report.sh"
NAME = '共享 + "测试"'
THIRD = 'vless://other@198.51.100.22:443?type=tcp#其他VPS'
LOCAL = 'vless://new@203.0.113.10:443?type=tcp#香港-本机'


def node(name, credential='old', host='203.0.113.10', port=443, query='type=tcp'):
    return f'vless://{credential}@{host}:{port}?{query}#{name}'


def error(code):
    return {'status': 'failed', 'error': {'code': code, 'message': 'mock'}}


class Store:
    def __init__(self, content=THIRD + '\n', raw=False, **options):
        self.content = content
        self.raw = raw
        self.options = options
        self.requests = []
        self.writes = []
        self.gets = 0
        self.name = NAME

    def data(self, content=None):
        data = {'name': self.name, 'source': 'local', 'content': self.content if content is None else content}
        return data if self.raw else {'status': 'success', 'data': data}


@contextlib.contextmanager
def server(store):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_args):
            pass

        def reply(self, code, data):
            body = data.encode() if isinstance(data, str) else json.dumps(data, ensure_ascii=False).encode()
            self.send_response(code)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def valid_path(self, method):
            expected = '/api/subs' if method == 'POST' else '/api/sub/' + NAME
            if unquote(self.path) != expected:
                self.reply(404, 'wrong path')
                return False
            return True

        def do_GET(self):
            store.requests.append(('GET', self.path))
            store.gets += 1
            opts = store.options
            if unquote(self.path) == '/api/subs':
                if 'list_response' in opts:
                    return self.reply(opts.get('list_code', 200), opts['list_response'])
                if store.content is None:
                    return self.reply(200, [] if store.raw else {'status': 'success', 'data': []})
                sub = store.data()
                data = [sub] if store.raw else [sub['data']]
                return self.reply(200, data if store.raw else {'status': 'success', 'data': data})
            if not self.valid_path('GET'):
                return
            if opts.get('disconnect'):
                self.connection.close()
                return
            # Fail only the INITIAL single-sub read (before any write); verification
            # reads after the write must succeed so the merge can be confirmed.
            if opts.get('sub_get_fail') and not store.writes:
                return self.reply(opts.get('sub_get_code', 500), opts.get('sub_get_body', error('INTERNAL_SERVER_ERROR')))
            if opts.get('get_fail'):
                return self.reply(opts.get('get_code', 403), opts.get('get_body', error('FORBIDDEN')))
            if store.gets == 1 and 'initial_response' in opts:
                return self.reply(opts.get('initial_code', 200), opts['initial_response'])
            if opts.get('duplicate') and store.gets == 2 and 'retry_response' in opts:
                return self.reply(opts.get('retry_code', 200), opts['retry_response'])
            if store.writes and not (opts.get('duplicate') and len(store.writes) == 1):
                if 'verify_response' in opts:
                    return self.reply(opts.get('verify_code', 200), opts['verify_response'])
                if 'verify_content' in opts:
                    return self.reply(200, store.data(opts['verify_content']))
            if store.content is None or (opts.get('duplicate') and store.gets == 1):
                return self.reply(404, error('SUBSCRIPTION_NOT_FOUND'))
            return self.reply(200, store.data())

        def write(self, method):
            store.requests.append((method, self.path))
            if not self.valid_path(method):
                return
            payload = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
            store.writes.append((method, payload))
            if payload.get('name') != NAME:
                return self.reply(400, error('BAD_NAME'))
            if method == 'POST' and store.options.get('duplicate'):
                return self.reply(400, error('DUPLICATE_KEY'))
            if 'write_response' in store.options:
                return self.reply(store.options.get('write_code', 200), store.options['write_response'])
            if store.options.get('write_timeout'):
                if store.options.get('timeout_commit'):
                    store.content = payload['content']
                threading.Event().wait(1.4)
                self.close_connection = True
                return
            store.content = payload['content']
            return self.reply(201 if method == 'POST' else 200, store.data())

        def do_POST(self):
            self.write('POST')

        def do_PATCH(self):
            self.write('PATCH')

    httpd = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
    thread = threading.Thread(target=httpd.serve_forever, kwargs={'poll_interval': 0.01}, daemon=True)
    thread.start()
    try:
        yield f'http://127.0.0.1:{httpd.server_port}'
    finally:
        httpd.shutdown()
        httpd.server_close()
        thread.join()


SCRIPT = r'''
set -eEuo pipefail
source "$REPORT"
sub_dir() { printf '%s' "$STATE"; }
sub_machine() { printf '%s' "$NAME"; }
sub_url_file() { printf '%s/url' "$STATE"; }
manager_env_or_setting() {
  case "$1" in
    sub_domain) printf '%s' "$BASE";;
    sub_shared_name) printf '%s' "$NAME";;
    sub_shared) printf '%s' "$SHARED";;
    sub_request_timeout|sub_connect_timeout)
      local saved="SAVED_$1"
      printf '%s' "${!1:-${!saved:-${2:-}}}";;
    *) printf '%s' "${2:-}";;
  esac
}
url_encode() { jq -rn --arg text "$1" '$text | @uri'; }
command_exists() { command -v "$1" >/dev/null 2>&1; }
sub_content_hash() { sha256sum "$1" | cut -d ' ' -f1; }
set_setting() { printf '%s=%s\n' "$1" "$2" >>"$STATE/settings-log"; }
print_err() { printf 'ERROR %s\n' "$*" >&2; }
print_warn() { printf 'WARN %s\n' "$*" >&2; }
print_ok() { printf 'SUCCESS %s\n' "$*"; }
curl() { printf '%s\0' "$@" >>"$STATE/curl-args"; printf '\n' >>"$STATE/curl-args"; command curl "$@"; }
sub_report_substore
'''


class ReportHTTPTest(unittest.TestCase):
    @staticmethod
    def expected_blocks(expected, local):
        """Render legacy line expectations as VPS blocks separated by one blank line."""
        lines = [line.rstrip("\r") for line in expected.splitlines() if line.strip()]
        local_lines = [line.rstrip("\r") for line in local.splitlines() if line.strip()]
        if local_lines and lines[-len(local_lines):] == local_lines:
            remote_lines = lines[:-len(local_lines)]
        else:
            remote_lines = lines
            local_lines = []
        blocks = []
        block = []
        previous = None
        for line in remote_lines:
            match = re.match(r"^[a-zA-Z][a-zA-Z0-9+.-]*://[^@]*@(?:\[([^]]+)\]|([^:/?#]+)):(\d+)", line)
            key = ((match.group(1) or match.group(2)).lower() + ':' + match.group(3)) if match else line
            if block and key != previous:
                blocks.append("\n".join(block))
                block = []
            block.append(line)
            previous = key
        if block:
            blocks.append("\n".join(block))
        if local_lines:
            blocks.append("\n".join(local_lines))
        return "\n\n".join(blocks) + "\n" if blocks else ""

    def run_report(self, store, local=LOCAL + '\n', previous=None, shared=True, success=True, expected=None, config=None):
        with tempfile.TemporaryDirectory(prefix='sub-report-test-') as temp, server(store) as base:
            root = Path(temp)
            (root / 'links.txt').write_text(local)
            if previous is not None:
                (root / 'last-uploaded.txt').write_text(previous)
            (root / 'settings-log').write_text('existing-hash=keep\n')
            (root / 'url').write_text('existing-url\n')
            env = {**os.environ, 'REPORT': str(REPORT), 'STATE': temp, 'BASE': base,
                   'NAME': NAME, 'SHARED': '1' if shared else '0', 'NO_PROXY': '*', 'no_proxy': '*'}
            for key in ('sub_request_timeout', 'sub_connect_timeout', 'SAVED_sub_request_timeout', 'SAVED_sub_connect_timeout'):
                env.pop(key, None)
            env.update(config or {})
            proc = subprocess.run(['bash', '-c', SCRIPT], env=env, text=True, capture_output=True, timeout=20)
            detail = proc.stdout + proc.stderr
            self.assertEqual(proc.returncode == 0, success, detail)
            self.assertEqual('SUCCESS' in proc.stdout, success, detail)
            self.assertNotIn('command not found', detail)
            self.assertFalse(list(root.glob('.report.*')), 'scratch directory leaked')
            settings = (root / 'settings-log').read_text()
            store.settings = settings
            args_path = root / 'curl-args'
            store.curl_args = [line.rstrip('\0').split('\0') for line in args_path.read_text().splitlines()] if args_path.exists() else []
            if success:
                self.assertEqual((root / 'last-uploaded.txt').read_bytes(), local.encode())
                self.assertIn('sub_hash=', settings)
                self.assertIn('sub_links_hash=', settings)
                self.assertIn(quote(NAME, safe=''), (root / 'url').read_text())
                self.assertIn('sub_shared=1' if shared else f'sub_machine={NAME}', settings)
                want = expected if expected is not None else THIRD + '\n' + local
                self.assertEqual(store.content, self.expected_blocks(want, local), detail)
            else:
                self.assertEqual(settings, 'existing-hash=keep\n', detail)
                self.assertEqual((root / 'url').read_text(), 'existing-url\n', detail)
                if previous is None:
                    self.assertFalse((root / 'last-uploaded.txt').exists(), detail)
                else:
                    self.assertEqual((root / 'last-uploaded.txt').read_text(), previous, detail)
        return store

    def test_timeout_defaults_and_explicit_config(self):
        for config, request, connect in (
                ({}, '120', '20'),
                ({'sub_request_timeout': '240', 'sub_connect_timeout': '40'}, '240', '40'),
                ({'SAVED_sub_request_timeout': '300', 'SAVED_sub_connect_timeout': '60'}, '300', '60'),
                ({'sub_request_timeout': '600', 'sub_connect_timeout': '120',
                  'SAVED_sub_request_timeout': '30'}, '600', '120')):
            with self.subTest(config=config):
                result = self.run_report(Store(), config=config)
                self.assertGreaterEqual(len(result.curl_args), 3)
                for args in result.curl_args:
                    self.assertEqual(args[args.index('--max-time') + 1], request)
                    self.assertEqual(args[args.index('--connect-timeout') + 1], connect)
                    if '-X' in args:
                        self.assertNotIn('--retry', args)
                if config:
                    self.assertIn(f'sub_request_timeout={request}\n', result.settings)
                    self.assertIn(f'sub_connect_timeout={connect}\n', result.settings)
                else:
                    self.assertNotIn('sub_request_timeout=', result.settings)
                    self.assertNotIn('sub_connect_timeout=', result.settings)

    def test_invalid_timeouts_never_send_requests(self):
        for key, excessive in (('sub_request_timeout', '601'), ('sub_connect_timeout', '121')):
            for value in ('0', '-1', '1.5', '+20', '020', ' 20', '20\n', 'abc', '9' * 50, excessive):
                for source in ('', 'SAVED_'):
                    with self.subTest(key=key, value=value, source=source):
                        result = self.run_report(Store(), config={source + key: value}, success=False)
                        self.assertEqual(result.requests, [])
                        self.assertEqual(result.curl_args, [])

    def test_write_timeout_readback_confirmation(self):
        for creation in (False, True):
            for committed in (False, True):
                with self.subTest(creation=creation, committed=committed):
                    store = Store(None if creation else THIRD + '\n', write_timeout=True, timeout_commit=committed)
                    result = self.run_report(store, success=committed,
                        config={'sub_request_timeout': '1', 'sub_connect_timeout': '1'},
                        expected=LOCAL + '\n' if creation else THIRD + '\n' + LOCAL + '\n')
                    self.assertEqual(len(result.writes), 1, 'must not blindly resend writes')
                    self.assertGreaterEqual(result.gets, 2)

    def test_duplicate_patch_timeout_confirmation(self):
        for committed in (False, True):
            with self.subTest(committed=committed):
                result = self.run_report(Store(duplicate=True, write_timeout=True, timeout_commit=committed),
                    success=committed, config={'sub_request_timeout': '1'})
                self.assertEqual([method for method, _ in result.writes], ['POST', 'PATCH'])

    def test_timeout_readback_missing_third_party_is_not_success(self):
        result = self.run_report(Store(write_timeout=True, timeout_commit=True, verify_content=LOCAL + '\n'),
            success=False, config={'sub_request_timeout': '1'})
        self.assertEqual(len(result.writes), 1)

    def test_source_and_syntax(self):
        subprocess.run(['bash', '-n', str(REPORT)], check=True)
        subprocess.run(['bash', '-euc', 'source "$1"', '--', str(REPORT)], check=True)

    def test_wrapped_and_raw_both_modes(self):
        for raw in (False, True):
            for shared in (False, True):
                with self.subTest(raw=raw, shared=shared):
                    self.run_report(Store(raw=raw), shared=shared)

    def test_reinstall_decoded_full_chinese_name(self):
        old = node(quote('香港-本机'), host='cdn.example', query='type=ws&host=old.example')
        third_prefix = node('香港-本机-第三方', host='203.0.113.55')
        third_cdn = node('第三方', host='third.example', query='type=ws&host=other.example')
        local = node('香港-本机', credential='NEW', host='cdn.example', query='type=ws&host=new.example') + '\n'
        self.run_report(Store(old + '\n' + third_prefix + '\n' + third_cdn + '\n'), local=local,
                        expected=third_prefix + '\n' + third_cdn + '\n' + local)

    def test_reinstall_same_ip_port_changed_name_and_credentials(self):
        old = node('原来的名字')
        self.run_report(Store(old + '\n' + THIRD + '\n'))

    def test_ipv6_and_same_ip_different_port(self):
        old = node('旧名', host='[2001:db8::1]')
        keep = node('他机端口', host='[2001:db8::1]', port=444)
        local = node('新名', credential='new', host='[2001:db8::1]') + '\n'
        self.run_report(Store(old + '\n' + keep + '\n'), local=local, expected=keep + '\n' + local)

    def test_same_name_different_endpoint_is_other_machine(self):
        # 共享订阅中两台 VPS 常用相同节点名；远端直连端点不同必须保留。
        remote = node('同名节点', credential='old', host='198.51.100.55')
        local = node('同名节点', credential='new', host='203.0.113.10') + '\n'
        self.run_report(Store(remote + '\n'), local=local, expected=remote + '\n' + local)

    def test_block_replace_uses_any_matching_ip_port_and_keeps_other_port_block(self):
        replaced = node('old-a', host='203.0.113.10', port=443) + '\n' + node('old-b', host='203.0.113.10', port=8443)
        same_ip_other_ports = node('other-vps', host='203.0.113.10', port=9443)
        other = node('other', host='198.51.100.22', port=443)
        remote = replaced + '\n\n' + same_ip_other_ports + '\n\n' + other + '\n'
        local = node('new-a', host='203.0.113.10', port=443) + '\n' + node('new-b', host='203.0.113.10', port=8443) + '\n'
        expected = same_ip_other_ports + '\n' + other + '\n' + local
        self.run_report(Store(remote), local=local, expected=expected)

    def test_snell_uri_and_surge_lines_identify_same_machine(self):
        surge_old = '香港 Snell = snell, 203.0.113.10, 24443, psk=oldsecretvalue, version=6'
        surge_new = '香港 Snell = snell, 203.0.113.10, 24443, psk=newsecretvalue, version=6'
        third = '第三方 Snell = snell, 198.51.100.22, 24443, psk=othersecret, version=6'
        self.run_report(Store(surge_old + '\n\n' + third + '\n'), local=surge_new + '\n',
                        expected=third + '\n' + surge_new + '\n')
        uri_old = 'snell://oldsecretvalue@203.0.113.10:24443?version=6&mode=default&reuse=1#旧名'
        uri_new = 'snell://newsecretvalue@203.0.113.10:24443?version=6&mode=default&reuse=1#新名'
        self.run_report(Store(uri_old + '\n'), local=uri_new + '\n', expected=uri_new + '\n')

    def test_domain_port_identity_for_ws_xhttp_and_snell(self):
        # 域名+端口相同即本机，即使名字、凭证、ws/xhttp 参数或大小写不同。
        remote = node('旧名', credential='old', host='CDN.Example', query='type=ws&path=%2Fws&host=edge.example')
        local = node('新名', credential='new', host='cdn.example', query='type=xhttp&path=%2Fxhttp&mode=auto') + '\n'
        self.run_report(Store(remote + '\n'), local=local, expected=local)
        surge_old = '域名 Snell = snell, node.example, 24443, psk=oldsecretvalue, version=6'
        uri_new = 'snell://newsecretvalue@node.example:24443?version=6&mode=default&reuse=1#新名'
        self.run_report(Store(surge_old + '\n'), local=uri_new + '\n', expected=uri_new + '\n')
        remote = node('旧名', host='node.example', port=443)
        local = node('新名', credential='new', host='node.example.') + '\n'
        self.run_report(Store(remote + '\n'), local=local, expected=local)

    def test_same_name_same_endpoint_is_this_machine(self):
        # 同名且直连端点相同 = 本机旧行，应被本机新行替换。
        remote = node('同名节点', credential='old', host='203.0.113.10')
        local = node('同名节点', credential='new', host='203.0.113.10') + '\n'
        self.run_report(Store(remote + '\n'), local=local, expected=local)

    def test_same_name_remote_domain_is_cannot_determine(self):
        # 远端为域名、本机为 IP：域名+端口与 IP+端口不同，保留远端并追加本机。
        remote = node('同名节点', credential='old', host='direct.example', query='type=ws')
        local = node('同名节点', credential='new', host='203.0.113.10') + '\n'
        self.run_report(Store(remote + '\n'), local=local, expected=remote + '\n' + local)


    def test_same_domain_different_port_is_other_machine(self):
        remote = node('旧名', credential='old', host='node.example', port=443)
        local = node('新名', credential='new', host='node.example', port=8443) + '\n'
        self.run_report(Store(remote + '\n'), local=local, expected=remote + '\n' + local)

    def test_cdn_ip_and_domain_are_not_machine_identity(self):
        # 域名节点按域名+端口识别；同域名同端口整块覆盖，即使 WS 参数不同。
        third = node('第三方', host='cdn.example', query='type=ws&host=other.example')
        local = node('本机', credential='new', host='cdn.example', query='type=ws&host=ours.example') + '\n'
        self.run_report(Store(third + '\n'), local=local, expected=local)
        # literal IP 的 WS 节点仍保留保守策略，避免共用 CDN IP 被误判。
        third = node('第三方', host='203.0.113.99', query='type=ws&host=other.example')
        local = node('本机', credential='new', host='203.0.113.99', query='type=ws&host=ours.example') + '\n'
        self.run_report(Store(third + '\n'), local=local, expected=third + '\n' + local)
        third = node('third', host='direct.example')
        local = node('ours', credential='new', host='direct.example') + '\n'
        self.run_report(Store(third + '\n'), local=local, expected=local)

    def test_previous_exact_lines_and_local_moves_to_end(self):
        removed = node('不再提供的节点', host='203.0.113.80')
        content = LOCAL + '\n' + removed + '\n' + THIRD + '\n' + THIRD + '\n'
        self.run_report(Store(content), previous=removed + '\n', expected=THIRD + '\n' + THIRD + '\n' + LOCAL + '\n')

    def test_plus_not_space_and_malformed_percent_not_identity(self):
        old = node('Hong+Kong', host='old.example')
        local = node('Hong%20Kong', host='new.example') + '\n'
        self.run_report(Store(old + '\n'), local=local, expected=old + '\n' + local)
        old = node('broken%ZZ', host='old.example')
        local = node('broken%ZZ', host='new.example') + '\n'
        self.run_report(Store(old + '\n'), local=local, expected=old + '\n' + local)

    def test_empty_existing_subscription_uses_patch(self):
        result = self.run_report(Store(''), expected=LOCAL + '\n')
        self.assertEqual([m for m, _ in result.writes], ['PATCH'])

    def test_missing_subscription_uses_post(self):
        result = self.run_report(Store(None), expected=LOCAL + '\n')
        self.assertEqual([m for m, _ in result.writes], ['POST'])

    def test_upstream_500_missing_subscription_uses_post(self):
        # Sub-Store getSubscription bug: missing sub throws 500 instead of 404.
        store = Store(None, sub_get_fail=True, sub_get_body=error('INTERNAL_SERVER_ERROR'))
        result = self.run_report(store, expected=LOCAL + '\n')
        self.assertEqual([m for m, _ in result.writes], ['POST'])
        self.assertIn(('GET', '/api/subs'), result.requests)

    def test_upstream_500_existing_subscription_uses_list_baseline(self):
        # Real failure mode: single GET 500 but /api/subs has the subscription.
        # Must merge from the list baseline, never PATCH a full local-only payload.
        store = Store(THIRD + '\n', sub_get_fail=True, sub_get_code=500)
        result = self.run_report(store)
        self.assertEqual([m for m, _ in result.writes], ['PATCH'])
        self.assertEqual(store.content, THIRD + '\n\n' + LOCAL + '\n')
        self.assertIn(('GET', '/api/subs'), result.requests)

    def test_upstream_500_bad_list_never_writes(self):
        for opts in ({'list_response': {'status': 'success', 'data': 'bad'}},
                     {'list_response': '<html>gateway</html>'},
                     {'list_code': 403, 'list_response': error('FORBIDDEN')}):
            with self.subTest(opts=opts):
                store = Store(THIRD + '\n', sub_get_fail=True, **opts)
                result = self.run_report(store, success=False)
                self.assertEqual(result.writes, [])

    def test_upstream_500_list_missing_sub_uses_post(self):
        store = Store(None, sub_get_fail=True, list_response={'status': 'success', 'data': []})
        result = self.run_report(store, expected=LOCAL + '\n')
        self.assertEqual([m for m, _ in result.writes], ['POST'])

    def test_duplicate_post_rereads_and_remerges(self):
        for shared in (False, True):
            with self.subTest(shared=shared):
                result = self.run_report(Store(THIRD + '\n' + node('旧本机') + '\n', duplicate=True), shared=shared)
                self.assertEqual([m for m, _ in result.requests], ['GET', 'POST', 'GET', 'PATCH', 'GET'])
                self.assertEqual(result.writes[0][1]['content'], LOCAL + '\n')
                self.assertEqual(result.writes[1][1]['content'], THIRD + '\n\n' + LOCAL + '\n')

    def test_duplicate_reread_schema_failure_never_patches(self):
        result = self.run_report(Store(duplicate=True, retry_response={'status': 'success', 'data': {}}), success=False)
        self.assertEqual([m for m, _ in result.writes], ['POST'])

    def test_verify_missing_third_party_is_failure(self):
        for shared in (False, True):
            with self.subTest(shared=shared):
                self.run_report(Store(verify_content=LOCAL + '\n'), shared=shared,
                                previous='prior-success\n', success=False)

    def test_verify_old_node_reappears_is_failure(self):
        self.run_report(Store(verify_content=THIRD + '\n' + LOCAL + '\n' + node('old') + '\n'), success=False)

    def test_verify_schema_and_http_failure(self):
        for opts in ({'verify_response': {}}, {'verify_response': error('FAIL'), 'verify_code': 403}):
            with self.subTest(opts=opts):
                self.run_report(Store(**opts), success=False)

    def test_initial_schema_failure_never_writes(self):
        valid = {'name': NAME, 'source': 'local', 'content': THIRD}
        cases = [{}, [], None, 'not JSON', {'status': 'success'},
                 {'status': 'failed', 'data': valid}, {'status': 'success', 'data': []},
                 {'status': 'success', 'data': {**valid, 'content': None}},
                 {'status': 'success', 'data': {**valid, 'content': ['x']}},
                 {**valid, 'source': 'remote'}, {**valid, 'name': 'wrong'},
                 {'name': NAME, 'content': ''}, {**valid, 'content': 'x\x00y'},
                 json.dumps(valid) + '\n' + json.dumps(valid)]
        for body in cases:
            with self.subTest(body=body):
                result = self.run_report(Store(initial_response=body), success=False)
                self.assertEqual(result.writes, [])

    def test_read_http_failure_and_proxy_404_never_write(self):
        for code, body in ((403, error('FORBIDDEN')), (404, '<html>proxy 404</html>')):
            with self.subTest(code=code):
                result = self.run_report(Store(get_fail=True, get_code=code, get_body=body), success=False)
                self.assertEqual(result.writes, [])

    def test_write_error_no_success_state(self):
        for code, body in ((200, error('FAIL')), (200, {}), (409, error('CONFLICT'))):
            with self.subTest(code=code, body=body):
                self.run_report(Store(write_code=code, write_response=body), success=False)

    def test_transport_ambiguity_never_matches_ip(self):
        for query in ('type=ws&type=tcp', 'type=%77s', 'plugin=obfs-local', 'transport=ws'):
            with self.subTest(query=query):
                third = node('third', query=query)
                local = node('ours', credential='new', query=query) + '\n'
                self.run_report(Store(third + '\n'), local=local, expected=third + '\n' + local)

    def test_invalid_ip_never_matches_endpoint(self):
        for host in ('999.2.3.4', '[2001:::1]', '[2001:1]'):
            with self.subTest(host=host):
                third = node('third', host=host)
                local = node('ours', credential='new', host=host) + '\n'
                self.run_report(Store(third + '\n'), local=local, expected=third + '\n' + local)

    def test_transport_disconnect_never_writes(self):
        result = self.run_report(Store(disconnect=True), success=False)
        self.assertEqual(result.writes, [])

    def test_empty_local_lines_never_write(self):
        result = self.run_report(Store(), local='\n\n', success=False)
        self.assertEqual(result.writes, [])

    def test_local_crlf_duplicate_and_missing_trailing_newline(self):
        local = LOCAL + '\r\n' + LOCAL
        self.run_report(Store(THIRD), local=local, expected=THIRD + '\n' + LOCAL + '\n')


if __name__ == '__main__':
    for executable in ('bash', 'curl', 'jq'):
        if not shutil.which(executable):
            raise SystemExit(f'Required test dependency missing: {executable}')
    unittest.main(verbosity=2)
