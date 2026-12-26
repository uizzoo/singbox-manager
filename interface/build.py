#!/usr/bin/env python3
"""把 index.html 内嵌进 worker.js。修改界面后运行：python build.py"
支持环境变量 SBM_DL_DOMAIN：构建时指定默认分发域名（也可部署后在 CF 设置同名环境变量覆盖）。
生成 Service Worker 格式（addEventListener('fetch')），REST API 上传时 plain_text
bindings 注入全局变量最可靠。"""
import json
import io
import os

SW_TAIL = chr(10).join([
  "// Service Worker 格式：plain_text bindings（SBM_DL_DOMAIN）直接注入全局作用域",
  "addEventListener('fetch', (event) => {",
  "  event.respondWith(handleRequest(event.request));",
  "});",
  "",
  "async function handleRequest(request) {",
  "  const url = new URL(request.url);",
  "  if (url.pathname !== '/') {",
  "    return new Response('Not Found', { status: 404, headers: SECURITY_HEADERS });",
  "  }",
  "  // 环境变量 SBM_DL_DOMAIN 注入页面（在任何脚本执行前生效）",
  "  let domain = '';",
  "  try { if (typeof SBM_DL_DOMAIN !== 'undefined' && SBM_DL_DOMAIN) domain = String(SBM_DL_DOMAIN).trim(); } catch (e) {}",
  "  // JSON.stringify 不转义 <，域名含 </script> 会闭合脚本块；转义 <>& 与行分隔符",
  "  const domainJson = JSON.stringify(domain).replace(/[<>&\\u2028\\u2029]/g,",
  "    (c) => '\\\\u' + c.charCodeAt(0).toString(16).padStart(4, '0'));",
  "  const body = domain",
  "    ? HTML.replace('<head>', '<head><script>window.SBM_DL_BASE=' + domainJson + ';<' + '/script>')",
  "    : HTML;",
  "  return new Response(body, { headers: SECURITY_HEADERS });",
  "}",
])

def main() -> None:
    here = os.path.dirname(os.path.abspath(__file__))
    with io.open(os.path.join(here, 'index.html'), encoding='utf-8') as f:
        html = f.read()
    version_path = os.path.join(here, 'VERSION')
    if not os.path.isfile(version_path):
        version_path = os.path.join(here, '..', 'VERSION')
    with io.open(version_path, encoding='utf-8') as f:
        version = f.read().strip()
    html = html.replace('__VERSION__', version)

    header = open(os.path.join(here, 'worker-header.js'), encoding='utf-8').read()
    out = header.replace('__HTML__', json.dumps(html, ensure_ascii=False))
    with io.open(os.path.join(here, 'worker.js'), 'w', encoding='utf-8', newline='\n') as f:
        f.write(out)
    print('worker.js generated:', len(out), 'chars')

if __name__ == '__main__':
    main()
