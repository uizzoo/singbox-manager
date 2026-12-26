#!/usr/bin/env node
'use strict';
// Exercise the actual generator and protocol state, not mock implementations of the port resolver.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const root = path.resolve(__dirname, '../..');
const html = fs.readFileSync(path.join(root, 'interface/index.html'), 'utf8');
const scripts = [...html.matchAll(/<script[^>]*>([\s\S]*?)<\/script>/g)].map(m => m[1]);
for (const source of scripts) new vm.Script(source);
const script = scripts.find(s => s.includes('function buildMihomo()'));
assert.ok(script);
function slice(start, end) {
  const a = script.indexOf(start), b = script.indexOf(end, a);
  assert.ok(a >= 0 && b > a, start);
  return script.slice(a, b);
}
const fields = {};
function node() {
  const attributes = {};
  return {
    value: '', textContent: '', innerHTML: '', style: {}, handlers: {}, children: [],
    addEventListener(type, handler) { this.handlers[type] = handler; },
    setAttribute(key, val) { attributes[key] = val; }, getAttribute(key) { return attributes[key]; },
    appendChild(child) { this.children.push(child); },
    classList: { toggle() {} },
  };
}
const el = id => fields[id] || (fields[id] = node());
const document = { querySelectorAll: () => [], createElement: node, addEventListener() {} };
const random = Object.create(Math);
random.random = () => 0; // Force every random draw to start at the same port.
const ctx = vm.createContext({ document, Math: random, $id: el, val: id => el(id).value.trim(), syncReality() {}, RELEASE_BASE: 'https://downloads.example.test/install.sh' });
vm.runInContext([
  slice('  function isNum(', '  function genUuid('),
  slice('  var PROTO_DEFS', '  var MMB_CMDS'),
  slice('  function buildXray(', '  /* ---------------- 状态联动'),
].join('\n'), ctx);

function set(values) { for (const [id, value] of Object.entries(values)) el(id).value = value; }
function state(k, values) {
  ctx.protoState[k] = Object.fromEntries(Object.entries(values).map(([id, spec]) => [id, { port: spec[0], ver: spec[1] || '' }]));
}

set({ kernel: 'mihomo', 'cmd-form': 'install', name: '香港 01' });
state('mihomo', { 'vless-reality': ['24443'], snell: ['24450', '5'] });
let cmd = ctx.buildMihomo();
assert.match(cmd, /KERNEL='mihomo'/);
assert.match(cmd, /MMB_PROTOCOLS='vless-reality,snell'/);
assert.match(cmd, /MMB_PORTS='vless-reality=24443,snell=24450'/);
assert.match(cmd, /MMB_SNELL_VER=5/);
assert.match(cmd, /MMB_NAME='香港 01'/);
set({ 'cmd-form': 'sbm' });
cmd = ctx.buildMihomo();
assert.match(cmd, /^mmb add --protocols 'vless-reality,snell'/);
assert.match(cmd, /--ports 'vless-reality=24443,snell=24450'/);
assert.match(cmd, /--snell-ver 5\b/);
ctx.protoState.mihomo.snell.ver = '6';
assert.match(ctx.buildMihomo(), /--snell-ver 6\b/, 'switching back to v6 must override existing v5');
console.log('PASS mihomo install and installed commands carry protocols, ports, and explicit Snell version');

for (const [k, direct, udp] of [['singbox', 'vlrt', 'hypt'], ['xray', 'vlrt', 'hypt'], ['mihomo', 'vless-reality', 'hy2']]) {
  set({ kernel: k });
  state(k, { [direct]: [''], [udp]: [''] });
  const p = ctx.resolveProtoPorts(k);
  assert.equal(p[direct], '10000');
  assert.equal(p[udp], '10001');
  assert.equal(ctx.resolveProtoPorts(k)[udp], '10001');
  cmd = ctx.buildSbm();
  assert.match(cmd, new RegExp(direct + '=10000'));
  assert.match(cmd, new RegExp(udp + '=10001'));
  ctx.protoState[k][udp].port = '010000';
  assert.equal(ctx.resolveProtoPorts(k)[udp], '10000');
  assert.equal(ctx.resolveProtoPorts(k)[direct], '10001');
  ctx.protoState[k][udp].port = '65536';
  ctx.regen();
  assert.equal(el('copy').disabled, true);
  assert.match(el('cmd-error').textContent, /1–65535/);
  ctx.protoState[k][direct].port = '010000';
  ctx.protoState[k][udp].port = '10000';
  assert.throws(() => ctx.buildSbm(), /使用了端口 10000/);
}
console.log('PASS all three kernels allocate stable unique random ports, avoid explicit collisions, and reject invalid input');

set({ kernel: 'singbox' });
state('singbox', { snpt: ['', '5'] });
assert.match(ctx.buildSbm(), /snpt=10000/);
assert.match(ctx.buildSbm(), /sn_version=5/);
ctx.protoState.singbox.snpt.ver = '6';
assert.match(ctx.buildSbm(), /sn_version=6/);
ctx.setProto('snpt', false);
assert.doesNotMatch(ctx.buildSbm(), /snpt=|sn_version/);
ctx.setProto('snpt', true);
assert.match(ctx.buildSbm(), /sn_version=6/);
console.log('PASS Snell v5/v6 is preserved even with blank port and after toggling');

set({ kernel: 'mihomo', argo: 'vlpt', argo_pt: '31311', 'mh-argo-transport': 'both', 'ws-mode': 'cdn',
  ws_cdn_sni: 'origin.example.test', wspt: '31312', 'mh-cd-transport': 'xhttp', cdn_host: 'edge.example.test',
  'advanced-net': 'on', server_ip: '192.0.2.7', 'sub-mode': 'substore', 'ss-domain': 'https://sub.example.test' });
state('mihomo', {});
cmd = ctx.buildMihomo();
assert.match(cmd, /--protocols 'none'/);
assert.match(cmd, /--ports 'vless-argo=31311'/);
assert.match(cmd, /--argo-transport 'both'/);
assert.match(cmd, /--cdn-transport 'xhttp'/);
assert.match(cmd, /--cdn-origin-port 31312/);
assert.match(cmd, /--server-ip '192\.0\.2\.7'/);
assert.match(cmd, /--sub-backend 'https:\/\/sub\.example\.test'/);
set({ 'cmd-form': 'install', 'mh-argo-transport': 'ws', 'mh-cd-transport': 'both' });
cmd = ctx.buildMihomo();
assert.match(cmd, /MMB_PROTOCOLS='none'/);
assert.match(cmd, /MMB_ARGO_TRANSPORT='ws'/);
assert.match(cmd, /MMB_CDN_TRANSPORT='both'/);
assert.doesNotMatch(cmd, /MMB_SNELL_VER/);
state('mihomo', { 'vless-reality': [''] });
set({ argo_pt: '10000' });
assert.match(ctx.buildMihomo(), /MMB_PORTS='vless-reality=10001,vless-argo=10000'/);
set({ wspt: '10000' });
assert.throws(() => ctx.buildMihomo(), /与另一个入站重复/);
set({ wspt: '31312', ws_cert_mode: 'custom' });
assert.throws(() => ctx.buildMihomo(), /PEM 证书和私钥路径/);
set({ 'mh-cdn-cert': '/etc/certs/origin.pem', 'mh-cdn-key': '/etc/private/origin.key' });
assert.match(ctx.buildMihomo(), /MMB_CDN_CERT='\/etc\/certs\/origin.pem'/);
set({ argo: '', 'ws-mode': '' });
assert.doesNotMatch(ctx.buildMihomo(), /MMB_(ARGO|CDN)_/);
console.log('PASS mihomo Argo and CDN modes work independently with explicit transports and separate ports');

assert.match(html, /id="proto-multi"/);
assert.match(html, /id="proto-ports-wrap"/);
assert.doesNotMatch(html, /id="proto-ports-card"|id="proto-pool"|class="pgrid"/);
for (const id of ['mh-argo-transport', 'mh-cd-transport']) {
  assert.match(html, new RegExp('id="' + id + '"[^>]*>[\\s\\S]*?value="xhttp"[\\s\\S]*?value="ws"[\\s\\S]*?value="both"'));
}
for (const k of ['singbox', 'xray', 'mihomo']) {
  assert.equal(ctx.PROTO_DEFS[k].find(d => d.id === (k === 'mihomo' ? 'tuic' : 'tupt')).label, 'TUIC v5');
  assert.equal(ctx.PROTO_DEFS[k].find(d => d.id === (k === 'mihomo' ? 'hy2' : 'hypt')).label, 'Hysteria2');
}
console.log('PASS three kernels share label conventions and port component; both mihomo transport selectors are present');

