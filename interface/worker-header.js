// Service Worker 版：addEventListener('fetch')，plain_text bindings 直接注入全局
var HTML = __HTML__;

var SECURITY_HEADERS = {
  'content-type': 'text/html;charset=UTF-8',
  'cache-control': 'no-store',
  'content-security-policy':
    "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; " +
    "img-src 'self' data:; base-uri 'none'; form-action 'none'; frame-ancestors 'none'",
  'referrer-policy': 'no-referrer',
  'x-content-type-options': 'nosniff',
  'x-frame-options': 'DENY',
};

addEventListener('fetch', (event) => {
  event.respondWith(handleRequest(event.request));
});

async function handleRequest(request) {
  const url = new URL(request.url);
  if (url.pathname !== '/') {
    return new Response('Not Found', { status: 404, headers: SECURITY_HEADERS });
  }
  // 环境变量 SBM_DL_DOMAIN 注入页面（在任何脚本执行前生效）
  var domain = '';
  try { if (typeof SBM_DL_DOMAIN !== 'undefined' && SBM_DL_DOMAIN) domain = String(SBM_DL_DOMAIN).trim(); } catch (e) {}
  // JSON.stringify 不转义 <，域名含 </script> 会提前闭合脚本块注入任意
  // HTML/JS；把 <>& 与行分隔符转成 \uXXXX，JS 解析后仍是原字符串。
  var domainJson = JSON.stringify(domain).replace(/[<>&\u2028\u2029]/g, function (c) {
    return '\\u' + c.charCodeAt(0).toString(16).padStart(4, '0');
  });
  var body = domain
    ? HTML.replace('<head>', '<head><script>window.SBM_DL_BASE=' + domainJson + ';<' + '/script>')
    : HTML;
  return new Response(body, { headers: SECURITY_HEADERS });
}
