#!/usr/bin/env node
'use strict';
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const root = path.resolve(__dirname, '../..');
const html = fs.readFileSync(path.join(root, 'interface/index.html'), 'utf8');
const scripts = [...html.matchAll(/<script[^>]*>([\s\S]*?)<\/script>/g)].map(m => m[1]);
for (const script of scripts) new vm.Script(script);
const script = scripts.find(s => s.includes('function buildXray()'));
assert.ok(script);
const worker = fs.readFileSync(path.join(root, 'interface/worker.js'), 'utf8');
new vm.Script(worker);
const workerContext = { addEventListener() {} };
vm.runInNewContext(worker, workerContext);
const version = fs.readFileSync(path.join(root, fs.existsSync(path.join(root, 'interface/VERSION')) ? 'interface/VERSION' : 'VERSION'), 'utf8').trim();
assert.equal(workerContext.HTML, html.replaceAll('__VERSION__', version));
console.log('PASS inline and generated worker syntax; worker HTML matches source');
const fields = {};
const element = id => fields[id] || (fields[id] = { value: '', textContent: '', style: {}, disabled: false });
const selected = { argo: ['xhttp', 'ws'], cd: ['ws'] };
const context = {
  $id: element,
  val: id => String(element(id).value).trim(),
  document: { querySelectorAll: selector => (selector.includes('argo_transport_cb') ? selected.argo : selected.cd).map(value => ({ value })) },
};
vm.createContext(context);
// Exercise the real generator and output handlers with minimal local DOM doubles.
vm.runInContext(script.slice(script.indexOf('  function isNum('), script.indexOf('  function genUuid(')) +
  script.slice(script.indexOf('  var PROTO_DEFS'), script.indexOf('  var MMB_CMDS')) +
  script.slice(script.indexOf('  function buildXray('), script.indexOf('  /* ---------------- 状态联动')), context);
for (const [id, value] of Object.entries({kernel:'xray', argo:'vlpt', 'cmd-form':'sbm', argo_pt:'8001'})) element(id).value = value;
context.regen();
assert.match(element('cmd').value, /argo_transport='xhttp,ws'/);
assert.equal(element('copy').disabled, false);
console.log('PASS Xray multiple temporary transports generate command');
for (const values of [{agn:'tunnel.example.com', agk:'token'}, {agn:'tunnel.example.com', agk:''}, {agn:'', agk:'token'}]) {
  for (const [id, value] of Object.entries(values)) element(id).value = value;
  assert.throws(() => context.buildXray(), /一次只能选择一个传输/);
  context.regen();
  assert.equal(element('cmd').value, '');
  assert.equal(element('copy').disabled, true);
  assert.match(element('cmd-error').textContent, /独立 Token、域名和回源端口/);
  assert.equal(element('cmd-error').style.display, '');
}
console.log('PASS named multi-transport variants clear stale command and disable copy');
element('agn').value = 'tunnel.example.com';
element('agk').value = 'token';
for (const transport of ['ws', 'xhttp']) {
  selected.argo = [transport];
  context.regen();
  assert.match(element('cmd').value, /argo_mode='token'/);
  assert.match(element('cmd').value, new RegExp("argo_transport='" + transport + "'"));
  assert.equal(element('copy').disabled, false);
  assert.equal(element('cmd-error').style.display, 'none');
}
console.log('PASS single WS/XHTTP token restores generation and clears error');
selected.argo = ['xhttp', 'ws'];
element('kernel').value = 'singbox';
context.regen();
assert.match(element('cmd').value, /agn='tunnel.example.com'/);
assert.match(element('cmd').value, /agk='token'/);
assert.doesNotMatch(element('cmd').value, /argo_transport|argo_mode|KERNEL=/);
assert.equal(element('copy').disabled, false);
assert.equal(element('cmd-error').style.display, 'none');
console.log('PASS sing-box named tunnel unaffected by hidden Xray selections');
element('kernel').value = 'xray';
element('argo').value = '';
context.regen();
assert.notEqual(element('cmd').value, '');
assert.equal(element('copy').disabled, false);
console.log('PASS disabled Argo does not reject retained transport selections');
assert.doesNotMatch(html, /固定隧道共用一条|vless_mux/);
assert.match(html, /data-kernel="xray"[^>]*>Xray 的 WS、XHTTP、gRPC 必须使用不同回源端口/);
console.log('PASS Xray guidance explains independent origins without mux offer');
context.protoState.singbox.tupt = { port: '10443' };
context.protoState.xray.tupt = { port: '10443' };
element('socks5-mode').value = 'on';
element('socks5pt').value = '31017';
element('socks5-username').value = 'testuser';
element('kernel').value = 'xray';
context.regen();
assert.match(element('cmd').value, /tupt=10443/);
assert.doesNotMatch(element('cmd').value, /socks5/);
element('kernel').value = 'singbox';
context.regen();
assert.match(element('cmd').value, /tupt=10443/);
assert.match(element('cmd').value, /socks5pt=31017/);
console.log('PASS TUIC supported by both; SOCKS5 emitted only for sing-box');
