import assert from 'node:assert/strict';
import {readFile} from 'node:fs/promises';
import {createHash, webcrypto} from 'node:crypto';
globalThis.crypto ??= webcrypto;
const source = await readFile(new URL('../sbm-dl-worker.js', import.meta.url), 'utf8');
const worker = (await import('data:text/javascript;base64,' + Buffer.from(source).toString('base64'))).default;
const pkg = source.match(/const PKG_NAME = "([^"]+)"/)[1];
const get = p => worker.fetch(new Request('https://download.example.test/' + p));
const script = await (await get('install.sh')).text();
assert.ok(script.includes('DL_BASE="${DL_BASE:-download.example.test}"'));
const digest = createHash('sha256').update(script).digest('hex');
assert.equal((await (await get('install.sh.sha256')).text()).split(' ')[0], digest);
const tar = Buffer.from(await (await get(pkg)).arrayBuffer());
assert.equal(await (await get(pkg + '.sha256')).text(), createHash('sha256').update(tar).digest('hex'));
for (const p of ['singbox-manager-v0.0.0.tar.gz','singbox-manager-v0.0.0.tar.gz.sha256','singbox-manager-v999.9.9.tar.gz','singbox-manager-v999.9.9.tar.gz.sha256','evil.tar.gz','random']) {
  assert.equal((await get(p)).status, 404, p);
}
assert.equal((await get('gh/evil/repo/releases/download/v1/x')).status,403);
assert.equal((await get('gh/not-a-release')).status,400);
const realFetch = globalThis.fetch;
try {
  globalThis.fetch = async () => { throw new Error('simulated network failure'); };
  assert.equal((await get('gh/XTLS/Xray-core/releases/download/v1/x')).status, 502);
  globalThis.fetch = async () => new Response('missing', {status: 404});
  assert.equal((await get('gh/XTLS/Xray-core/releases/download/v1/x')).status, 404);
  globalThis.fetch = async () => new Response('unavailable', {status: 503});
  assert.equal((await get('gh/XTLS/Xray-core/releases/download/v1/x')).status, 502);
} finally { globalThis.fetch = realFetch; }
for (const p of ['install.sh', 'install.sh.sha256', pkg, pkg + '.sha256']) {
  assert.equal((await get(p)).headers.get('cache-control'), 'no-store');
}
console.log('PASS: installer digest, exact bundle/digest, invalid routes, proxy errors and cache policy');
