#!/usr/bin/env python3
"""Offline real-Xray E2E. Requires root/unshare, ip, openssl, curl, jq.
No VPS/Cloudflare traffic: a new network namespace has only loopback.
Argo tests cover the HTTP origin path, NOT the Cloudflare edge/tunnel.
"""
import json, os, pathlib, subprocess, sys, tempfile, time, socket, hashlib, ssl
from urllib.parse import urlsplit, parse_qs
ROOT = pathlib.Path(__file__).resolve().parents[1]
XRAY = os.environ.get('XRAY_BIN', '/tmp/argo-e2e/bin/xray')
if os.environ.get('XM_E2E_NETNS') != '1':
    os.execvpe('unshare', ['unshare', '-n', sys.executable, __file__], dict(os.environ, XM_E2E_NETNS='1'))
subprocess.run(['ip', 'link', 'set', 'lo', 'up'], check=True)
# Xray 26 blocks loopback destinations in freedom; this address exists ONLY
# on namespace loopback, which has no interfaces/routes to the internet.
subprocess.run(['ip', 'addr', 'add', '1.1.1.1/32', 'dev', 'lo'], check=True)
WORK = pathlib.Path(tempfile.mkdtemp(prefix='xm-offline-e2e-'))
print('Artifacts:', WORK, flush=True)
procs = []
def run(args, **kw):
    return subprocess.run(args, check=True, capture_output=True, text=True, **kw)
def launch(args, label):
    log = open(WORK / (label + '.log'), 'w')
    p = subprocess.Popen(args, stdout=log, stderr=log)
    log.close(); procs.append(p); return p
def wait_port(port):
    for _ in range(100):
        try:
            with socket.create_connection(('127.0.0.1', port), .1): return
        except OSError: time.sleep(.05)
    raise RuntimeError('listener timeout ' + str(port))
def dump(name, value):
    (WORK / name).write_text(json.dumps(value))
def sh(code):
    return run(['bash', '-c', (WORK/'helpers.sh').read_text() + '\n' + code])
try:
    run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1', '-subj', '/CN=localhost', '-keyout', str(WORK/'key.pem'), '-out', str(WORK/'cert.pem')])
    keys = run([XRAY, 'x25519']).stdout.splitlines()
    pk = keys[0].split(': ',1)[1]; pub = keys[1].split(': ',1)[1]
    uuid = run([XRAY, 'uuid']).stdout.strip()
    nodes = {
      'reality': {'protocol':'vless-xhttp-reality','port':21092,'reality_server':'www.bing.com','short_id':'aabb','ws_path':'/reality','public_key':pub},
      'hy2': {'protocol':'hy2','port':21094,'tls_server':'localhost','certificate_mode':'self-signed','certificate_path':str(WORK/'cert.pem'),'key_path':str(WORK/'key.pem')},
      'argo-xh': {'protocol':'vless-xhttp-argo','port':8001,'ws_path':'/xh','argo_mode':'temp','endpoint_domain':'offline.trycloudflare.com','preferred_domain':'saas.sin.fan','cdn_port':443},
      'argo-ws': {'protocol':'vless-ws-argo','port':8002,'ws_path':'/ws','argo_mode':'temp','endpoint_domain':'offline.trycloudflare.com','preferred_domain':'saas.sin.fan','cdn_port':443}}
    for k,v in nodes.items(): v['name'] = k
    dump('nodes.json', nodes)
    dump('secrets.json', {k:{'uuid':uuid,'private_key':pk,'password':'LOCAL-TEST-ONLY'} for k in nodes})
    dump('settings.json', {})
    (WORK/'helpers.sh').write_text(f'''
BASE_DIR={WORK}
CONFIG_FILE={WORK}/config.json
NODES_FILE={WORK}/nodes.json
SECRETS_FILE={WORK}/secrets.json
SETTING_FILE={WORK}/settings.json
XRAY_BIN={XRAY}
SOURCE_ROOT={ROOT}
source {ROOT}/lib-xray/env.sh
source "$(xm_module_path storage)"
source {ROOT}/lib-xray/render.sh
source {ROOT}/lib-xray/links.sh
source "$(xm_module_path io)"
source "$(xm_module_path fmt)"
source "$(xm_module_path cert)"
manager_env_or_setting() {{ printf '%s' "$2"; }}
print_err() {{ echo "$*" >&2; }}
print_warn() {{ echo "$*" >&2; }}
print_info() {{ echo "$*" >&2; }}
print_ok() {{ echo "$*" >&2; }}
render_aux_configs() {{ :; }}
''')
    # Check exported URI semantics without connecting to preferred/quick domains.
    for label in nodes:
        uri = urlsplit(sh('build_share_link ' + label + ' 192.0.2.1').stdout)
        query = parse_qs(uri.query)
        if label.startswith('argo-'):
            assert uri.hostname == 'saas.sin.fan' and uri.port == 443
            assert query['sni'] == query['host'] == ['offline.trycloudflare.com']
        elif label == 'reality':
            assert query['type'] == ['xhttp'] and query['sni'] == query['host'] == ['www.bing.com']
            assert 'flow' not in query
        else:
            assert uri.scheme == 'hysteria2' and query['insecure'] == ['1']
    print('PASS URI address/SNI/Host, Reality no-Vision, HY2 self-signed semantics', flush=True)
    # Ordering regression: CDN nodes used to overwrite already collected Argo backends.
    mixed = dict(nodes)
    for index,(label,transport) in enumerate([('cdn-xh','xhttp'),('cdn-ws','ws'),('cdn-ws2','ws')]):
        mixed[label] = dict(nodes['argo-xh' if transport=='xhttp' else 'argo-ws'],
            protocol='vless-'+transport+'-cdn', port=21444+index, ws_path='/'+label,
            certificate_path=str(WORK/'cert.pem'), key_path=str(WORK/'key.pem'))
    for ordered in [mixed,dict(reversed(list(mixed.items())))]:
        dump('nodes.json', ordered)
        dump('secrets.json', {k:{'uuid':uuid,'private_key':pk,'password':'LOCAL-TEST-ONLY'} for k in ordered})
        sh('render_config')
        rendered = json.loads((WORK/'config.json').read_text())['inbounds']
        for label,node in ordered.items():
            backend = next(x for x in rendered if x['tag']==label)
            assert backend['port'] == node['port']
            if node['protocol'].endswith('-argo'):
                assert backend['listen'] == '127.0.0.1'
            elif node['protocol'].endswith('-cdn'):
                assert backend['streamSettings']['security'] == 'tls'
        assert len(rendered) == len(ordered)
        assert not (WORK/'nginx.conf').exists()
    print('PASS independent mixed/reversed/repeated transports, own ports, no nginx', flush=True)
    dump('nodes.json', nodes)
    sh('render_config')
    cfg = json.loads((WORK/'config.json').read_text())
    tags = [x['tag'] for x in cfg['inbounds']]
    assert {'reality','hy2','argo-xh','argo-ws'} <= set(tags), tags
    assert len(tags) == len(set(tags))
    print('PASS generated mixed configuration preserves all four protocols', flush=True)
    # Only fixture override: redirect camouflage TLS to loopback; real SNI remains bing.
    for inbound in cfg['inbounds']:
        if inbound['tag'] == 'reality': inbound['streamSettings']['realitySettings']['dest'] = '127.0.0.1:21443'
    cfg['log']['loglevel'] = 'debug'
    dump('server.json', cfg)
    run([XRAY,'run','-test','-c',str(WORK/'server.json')])
    launch(['openssl','s_server','-accept','127.0.0.1:21443','-cert',str(WORK/'cert.pem'),'-key',str(WORK/'key.pem'),'-tls1_3','-alpn','h2,http/1.1','-www'],'camouflage')
    wait_port(21443)
    launch([XRAY,'run','-c',str(WORK/'server.json')],'server')
    wait_port(21092)
    wait_port(8001)
    wait_port(8002)
    # Test application returns deterministic binary body; validate bytes, not status/port.
    payload = bytes(range(256))*1024
    (WORK/'payload.bin').write_bytes(payload)
    launch([sys.executable,'-m','http.server','21900','--bind','0.0.0.0','--directory',str(WORK)],'application')
    wait_port(21900)
    outbounds=[]
    for label,net,port in [('argo-ws','ws',8002),('argo-xh','xhttp',8001),('reality','xhttp',21092)]:
        stream={'network':net,'security':'none'}
        stream[net+'Settings']={'path':'/ws' if net=='ws' else ('/reality' if label=='reality' else '/xh')}
        if net=='xhttp': stream['xhttpSettings'].update({'mode':'auto','host':'www.bing.com' if label=='reality' else 'offline.trycloudflare.com'})
        if label=='reality': stream.update({'security':'reality','realitySettings':{'serverName':'www.bing.com','fingerprint':'chrome','publicKey':pub,'shortId':'aabb'}})
        outbounds.append((label,{'protocol':'vless','settings':{'vnext':[{'address':'127.0.0.1','port':port,'users':[{'id':uuid,'encryption':'none'}]}]},'streamSettings':stream}))
    outbounds.append(('hy2',{'protocol':'hysteria','settings':{'version':2,'address':'127.0.0.1','port':21094},'streamSettings':{'network':'hysteria','security':'tls','tlsSettings':{'serverName':'localhost','pinnedPeerCertSha256':hashlib.sha256(ssl.PEM_cert_to_DER_cert((WORK/'cert.pem').read_text())).hexdigest(),'alpn':['h3']},'hysteriaSettings':{'version':2,'auth':'LOCAL-TEST-ONLY'}}}))
    for idx,(label,out) in enumerate(outbounds):
        port=22000+idx
        dump('client-'+label+'.json', {'log':{'loglevel':'debug'},'inbounds':[{'listen':'127.0.0.1','port':port,'protocol':'socks','settings':{'auth':'noauth','udp':True}}],'outbounds':[out]})
        client=launch([XRAY,'run','-c',str(WORK/('client-'+label+'.json'))], 'client-'+label)
        wait_port(port)
        result=run(['curl','--silent','--show-error','--fail','--max-time','20','--noproxy','','--socks5-hostname','127.0.0.1:'+str(port),'http://1.1.1.1:21900/payload.bin','-o',str(WORK/('received-'+label))])
        assert (WORK/('received-'+label)).read_bytes()==payload, label
        print('PASS '+label+' real Xray client: 262144-byte application body SHA256 '+hashlib.sha256(payload).hexdigest(), flush=True)
        client.terminate(); client.wait(timeout=5)
    print('PASS offline origin E2E; NOT a Cloudflare tunnel or user VPS test', flush=True)
finally:
    for p in reversed(procs):
        if p.poll() is None:
            p.terminate()
            try: p.wait(timeout=5)
            except subprocess.TimeoutExpired: p.kill(); p.wait()
