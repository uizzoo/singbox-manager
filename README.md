# Singbox Manager

**在线一键命令生成器：<https://sbm.hand.cc.cd>**（即本仓库 `interface/worker.js` 的部署，可自行用 Pages/Workers 托管）—— 填协议端口即可生成下面的环境变量一键安装命令。

面向常用 `sing-box` 场景的管理脚本：安装核心、添加节点、生成分享链接、自动保活一体化，支持 VLESS+Vision+Reality / VLESS+XUDP+Reality / VLESS-WS-TLS / AnyTLS / VLESS-Argo / TUIC v5 / Hysteria2 / Snell v5·v6 / SOCKS5；并附带独立的 **MTProxy（Go mtg）** 管理脚本。三套内核（sing-box / Xray / mihomo）一次安装并存，网页生成器顶部「内核选择」切换后命令与协议表随之变化。

## 快速安装

```bash
bash <(curl -fsSL https://github.com/uizzoo/singbox-manager/releases/latest/download/install.sh)
sbm          # 打开交互菜单
```

无 curl 的精简系统（如纯净 Alpine）可用 wget，或让命令自动回退：

```bash
bash <(wget -qO- https://github.com/uizzoo/singbox-manager/releases/latest/download/install.sh)
bash <(curl -fsSL https://github.com/uizzoo/singbox-manager/releases/latest/download/install.sh 2>/dev/null || wget -qO- https://github.com/uizzoo/singbox-manager/releases/latest/download/install.sh)
```

> 注意：Release 安装地址要求仓库先发布 Release 并附上 `install.sh`（+ `install.sh.sha256`）。
> 若尚未发布 Release，可先用 raw 地址安装：
>
> ```bash
> bash <(curl -fsSL https://raw.githubusercontent.com/uizzoo/singbox-manager/main/install.sh)
> ```

## 三内核（sing-box / Xray / mihomo）

仓库内置三套内核套件，一次安装并存、互不干扰：

| | sing-box 内核 | Xray 内核 | mihomo 内核 |
|---|---|---|---|
| 入口命令 | `sbm` | `xm` | `mmb` |
| 安装目录 | /usr/local/lib/singbox-manager | /usr/local/lib/xray-manager | /usr/local/lib/mihomo-manager |
| 配置目录 | /usr/local/etc/singbox-manager | /usr/local/etc/xray-manager | /usr/local/etc/mihomo-manager |
| 协议 | Vision+Reality / XUDP+Reality / WS-TLS-CDN / AnyTLS / TUIC v5 / Hysteria2 / Snell v5·v6 / Argo | Vision+Reality / XHTTP+Reality / gRPC+Reality / WS/XHTTP/gRPC-CDN / Hysteria2 / Argo(XHTTP/WS/gRPC) | VLESS+Reality / VLESS+XHTTP+Reality / AnyTLS / TUIC v5 / Hysteria2 / SOCKS5 / Snell v5·v6 / WS·XHTTP 回源 CDN / Argo |

网页生成器顶部的「内核选择」切换后，命令自动变为 `KERNEL='xray' ...` 或 `KERNEL='mihomo' ...`，安装器按 KERNEL 决定把节点配置交给 xm / mmb 还是 sbm。三套内核都装，只是节点配置只交给选中的那套。命令行直接用 Xray 内核：

```bash
KERNEL='xray' vlrt=2083 xrpt=8443 grpt=8444 hypt=11443 name='HK' bash <(curl -fsSL https://github.com/uizzoo/singbox-manager/releases/latest/download/install.sh) rep
```

mihomo 内核用 `MMB_*` 变量，名字与 `mmb add` 的参数一一对应（`MMB_PROTOCOLS`→`--protocols`、`MMB_PORTS`→`--ports`、`MMB_NAME`→`--name`、`MMB_SNELL_PSK`→`--snell-psk`…）：

```bash
KERNEL='mihomo' MMB_PROTOCOLS='vless-reality,snell' MMB_PORTS='snell=24450' MMB_NAME='HK' \
  bash <(curl -fsSL https://github.com/uizzoo/singbox-manager/releases/latest/download/install.sh) rep
```

Xray 内核额外变量：xrpt（XHTTP+Reality）、grpt（gRPC+Reality）、wspt/xwpt/gwpt（CDN 回源 WS/XHTTP/gRPC 的独立 TLS 端口）、cd_transports（选择 CDN 协议，如 ws,grpc）、argo_transport（xhttp/ws/grpc，可逗号多值，每种 transport 独立节点与隧道）、endpoint_domain/argo_token（Argo 固定隧道，等价 sing-box 侧的 agn/agk）。

Xray 不再通过 nginx 复用 CDN 回源端口或 Argo 隧道：CDN 各协议直接监听各自公网 TLS 端口；Argo 各协议监听各自回环端口，临时隧道分别连接对应端口、分别生成域名。旧版 `vless_mux` 设置不再启用复用。固定隧道每个节点使用不同 Token，并在 Cloudflare 面板把各自 Public Hostname service 指向该节点的 `http://127.0.0.1:<端口>`；自动安装一次只接受一组固定隧道凭据，多节点请分别添加。

升级注意：旧记录若共用端口或固定隧道 Token，会在配置渲染和服务重启前被拒绝，保留现有配置以便备份迁移。不要直接改公网端口而忘记同步 Cloudflare 回源配置。脚本仅尝试停止能确认属于本管理器的旧 nginx 实例，不停止系统 nginx 或删除其他站点。

## 环境变量一键安装

端口变量启用对应协议，其余可选；`rep` 清空重建（适合首次/重置），`ins` 保留已有节点追加：

```bash
vlrt=2083 hypt=2082 name='HK' bash <(curl -fsSL https://github.com/uizzoo/singbox-manager/releases/latest/download/install.sh)
vlrt=2083 hypt=2082 name='HK' sbm rep      # 已安装时（sing-box 内核）
vlrt=2083 xrpt=8443 name='HK' xm rep       # 已安装时（Xray 内核，命令为 xm）
```

| 变量 | 说明 | 默认 |
|---|---|---|
| `vlrt` `vxpt` `wspt` `tupt` `anypt` `hypt` `socks5pt` | 各协议端口，填了即启用（`vxpt`=VLESS+XUDP+Reality） | 不启用 |
| `snpt` | Snell 端口，填了即启用（sing-box 内核，v5/v6 共用该端口） | 不启用 |
| `sn_version` | Snell 协议版本：`5` 或 `6`（v6 带流量整形，PSK 需 ≥12 字节） | `6` |
| `argo=vlpt` `argo_pt` | 启用 VLESS-Argo；本地端口 | 8001 |
| `agn` `agk` | Argo 固定隧道域名 + Token（临时隧道留空） | 临时隧道 |
| `cdn_host` | CDN 中转连接地址（优选 IP/域名），WS-TLS CDN 使用（Argo 也可回退使用） | `saas.sin.fan` |
| `argo_cdn_host` | **Argo 专属优选域名**，独立于 `cdn_host`（v0.3.3；留空回退 `cdn_host`） | `cdn_host` |
| `argo_cdn_port` | **Argo CDN 转发端口**（如 443/2053/2083/2087/2096/8443），独立于 `cdn_port` | `443` |
| `ws_mode` | WS-TLS 连接方式：`cdn`（经 `cdn_host` 中转）或 `direct` 直连服务器 IP（脚本后端保留，命令行可设）。注意：网页生成器填写 `wspt` 后**强制下发** `ws_mode=cdn` 与 `cert=custom`（未粘贴证书内容时后端回退自签，仍按 Full 模式使用） | `direct` |
| `cdn_port` | WS-TLS `cdn` 模式使用的 CDN 转发端口（如 443/8443/2053/2096） | `443` |
| `ws_cdn_cf_host` | ws_cdn 共享 CDN 连接地址（专用前缀，覆盖 `cdn_host`） | `cdn_host` |
| `ws_cdn_cf_pt` | ws_cdn 共享 CDN 转发端口（专用前缀，覆盖 `cdn_port`） | `cdn_port` |
| `ws_cdn_sni` | **必填**：ws_cdn 回源域名 = 客户端 SNI/Host（默认同连接地址，可单独设真实回源域名） | 连接地址 |
| `cert` | 源站证书方式：`self`（自签 99 年，配 Cloudflare SSL=Full）/ `custom`（Cloudflare Origin CA 或有效证书，配 SSL=Full(Strict)） | `self` |
| `cert_b64` `key_b64` | `cert=custom` 时直接粘贴的源站 PEM 证书/私钥内容（base64，界面自动编码；服务器解码后写入托管证书目录，无需先上传文件） | 无 |
| `cert_path` `key_path` | `cert=custom` 时源站证书/私钥文件路径（兼容旧方式：先上传到服务器；`cert_b64`/`key_b64` 优先） | 自签路径 |
| `ws_cdn_vless_cf_host/ws_cdn_vless_cf_pt/ws_cdn_vless_sni` | VLESS 专属覆盖（优先于 `ws_cdn_*` 共享值） | 共享值 |
| `confirm_default_cdn=1` | 确知并接受默认优选域名时消除对应警告 | 未设置 |
| `uuid` | VLESS/TUIC 共用 UUID | 自动生成 |
| `passwd` | AnyTLS/HY2/TUIC 密码 | 自动生成 |
| `name` | 节点名前缀（生成 `HK-Reality` 等） | 内置默认名 |
| `vl_sni` `vx_sni` `ws_host` `tu_sni` `any_sni` `hy_sni` | 各协议 SNI（ws_host 仅供命令行 `ws_mode=direct` 直连用；界面 WS 已仅 CDN，SNI/Host 用 `ws_cdn_sni`；vx_sni 默认 `www.bing.com`） | 见说明 |
| `ws_path` | WS 路径 | 随机 |
| `up_mbps` `down_mbps` | HY2 带宽 | 200 |
| `socks5_username` `socks5_password` | SOCKS5 账号 | user / 随机 |
| `net_tune` | 网络内核调优（BBR + fq + 固定 TCP 缓冲，参数对齐 jyucoeng/singbox-tools `bbr.sh`；`0/off/no` 关闭） | 开启 |
| `net_tune_mtu` | 可选：显式设置默认网卡 MTU（576-9000）；不填表示保持系统现值（推荐，避免破坏 PPPoE/隧道） | 不修改 |
| `net_tune_fq_quantum` / `net_tune_fq_initial_quantum` | fq qdisc 参数（默认 18028 / 90140） | jyucoeng 默认值 |
| `net_tune_tcp_rmem_max` / `net_tune_tcp_wmem_max` | TCP 自动调优上限（默认 32MB） | 33554432 |
| `net_tune_tcp_limit_output_bytes` | 单次发送配额（默认 4MB） | 4194304 |
| `sub` | `sub=1` 启用订阅生成；配合 `sub_mode=worker` 上报到 sub-worker | 关闭 |
| `sub_mode` | 订阅模式：`worker`（固定 Worker，推荐）或 `temp`（临时隧道，兼容旧用法） | `temp` |
| `sub_domain` | sub-worker 域名，如 `https://sbsub.example.com` | 空 |
| `sub_token` | sub-worker 的 `TOKEN`，上报和读取共用 | 空 |
| `server_ip` | 分享链接使用的服务器 IP；默认自动探测 | 自动 |
| `direct_host` | 直连协议链接显示的域名，优先于 server_ip/public_ip | 空 |
| `reality_private` / `reality_public` | 固定 Reality 密钥对（必须成对提供） | 自动生成 |
| `socks5_wl_flag` / `socks5_ips` | Socks5 源地址白名单（iptables；逗号分隔 IP/CIDR） | 关闭 / 空 |
| `debug_flag` | 调试日志开关（1=debug） | 0 |
| `sub_machine` | Worker 中的机器 slug，默认取 `name` 或主机名并转小写 | 自动 |
| `sub_port` | 临时订阅 HTTP 服务监听端口（仅 `127.0.0.1`，不占公网端口） | `18080` |

## VLESS+XUDP+Reality（主线）

`vxpt=端口` 会创建一个 **VLESS+XUDP+Reality（TCP）** 入站，服务端不依赖 `multiplex`；UDP 由客户端的 XUDP 封装承载。XUDP 固定使用 Reality，不再提供 TLS 安全层选项；CLI 别名 `--protocol xudp-reality` 等价于默认主线。分享链接带 `packetEncoding=xudp`（Xray 分享链接的 query 名）。Reality 链接不需要证书参数。

客户端手工配置时对应字段：

- Xray：`"packetEncoding": "xudp"`（VLESS outbound）
- sing-box：`"packet_encoding": "xudp"`（VLESS outbound）
- Mihomo/Clash.Meta：`packet-encoding: xudp`，并保持 `udp: true`

XUDP 本质是“UDP over TCP”，适合 UDP 被 QoS/封锁时保底；游戏、语音、WebRTC 的延迟通常不如原生 UDP 的 TUIC/Hysteria2。主线之外仍保留原生 Reality/TUIC/HY2 作为低延迟线路。

## WS-TLS + CDN（CF 证书方案）

WS-TLS 的 CDN 中转采用 **Cloudflare 证书方案**：源站只有一个 TLS WS inbound（端口 `wspt`），即**统一的回源端口**，不再生成明文 HTTP 回源 inbound、不再依赖 nginx。Cloudflare 边缘 SSL 模式设为 **Full** 或 **Full(Strict)**，以 HTTPS 回源到该 TLS 端口。

- **Full（推荐，默认 `cert=self`）**：源站用内置自签证书（99 年）即可，Cloudflare 边缘→源站全程加密但**不校验**源站证书，无需任何额外文件。
- Web 生成器“源站证书”默认选中 **自签证书**；只有 Full(Strict) 才需要切到“粘贴证书”并填 Origin CA 证书/私钥。
- **Full(Strict)**：Cloudflare 会校验源站证书，需选 `cert=custom`。在 DNS 控制台 SSL/TLS → Origin Server → Create Certificate 生成 **Cloudflare Origin CA 证书**，把证书与私钥全文**直接粘贴**到生成器（自动以 base64 传服务器解码存储），无需先上传文件。

端口关系：客户端连 `cdn_host:cdn_port`（443/2053/2083/2087/2096/8443），SNI/Host 用**必填**的 `ws_cdn_sni`；Cloudflare 收到回源域名后按 SSL 模式把请求以 HTTPS 转发到源站。回源默认目标是 **443**，故建议直接设 `wspt=443`（此时 `wspt` 即统一端口）；若 `wspt` 用其他值，需在 Cloudflare 控制台为该域名添加 **Origin Rule**，把 443 改写为你的 `wspt`。

```bash
# 示例：CDN 中转，Full 模式（自签证书，零额外准备）
wspt=443 cdn_host=你的优选域名 cdn_port=443 ws_cdn_sni=ws.example.com name='HK' bash <(curl -fsSL https://github.com/uizzoo/singbox-manager/releases/latest/download/install.sh)

# 示例：CDN 中转，Full(Strict)（Cloudflare Origin CA 证书，PEM 内容 base64 后直接传，界面自动处理）
# cert_b64 与 key_b64 用界面生成器粘贴证书/私钥内容即可，无需手写 base64
wspt=443 cdn_host=你的优选域名 ws_cdn_sni=ws.example.com cert=custom cert_b64=... key_b64=... name='HK' bash <(curl -fsSL https://github.com/uizzoo/singbox-manager/releases/latest/download/install.sh)
```

> 兼容性：v1.2.3 遗留的 `ws_cdn_origin_port`（明文 HTTP 回源 inbound）已废弃，升级后源站自动只保留 TLS inbound；已部署的 Cloudflare SSL 模式请从 **Flexible** 改为 Full/Full(Strict)，否则回源到 80 将无法工作。

## 命令行

```text
# sing-box 内核命令入口为 sbm；Xray 内核为 xm（子命令相同，把 sbm 换成 xm 即可）
sbm           交互菜单（安装/添加/查看/删除/重启/状态/更新/卸载/全局设置）
sbm rep|ins   环境变量一键安装（自动快照备份；rep 端口非法时直接拒绝，不动现有数据）
sbm list      查看节点与分享链接
sbm sub [文件] 输出 base64 订阅（不带参数打印到 stdout，带文件参数写入文件）
sbm sub url   启动订阅 HTTP 服务+临时隧道并输出订阅链接
sbm sub start|stop|status 管理订阅服务
sbm delall    删除全部节点（含证书，自动快照）
sbm restore   从最近一次快照恢复节点
sbm un        卸载
```

mihomo 内核的入口是 `mmb`（安装包同时带 sing-box / Xray / mihomo 三套）：

```text
KERNEL=mihomo MMB_PROTOCOLS=vless-reality,snell MMB_PORTS=snell=24450 MMB_NAME=HK \
  bash <(curl -fsSL https://github.com/uizzoo/singbox-manager/releases/latest/download/install.sh)

mmb                             交互菜单（安装/新增节点/查看/生成配置/链接/Argo/回源/Sub-Store/服务）
mmb add --protocols vless-reality,snell --ports snell=24450 --name HK
mmb list | show [协议] | rm [协议]    查看 / 详情 / 删除节点
mmb link [--proto 协议]            输出分享链接（含 ws / xhttp 双开时两条）
mmb apply                          按当前 settings 重新渲染配置并重启
mmb argo start|status|logs         管理 cloudflared 隧道（quick 自动取域名）
mmb sub --push                     上报订阅到 Sub-Store
mmb update | logs | cert | check | kernel | webui | uninstall
```
`mmb add` 常用参数（v1.13.6 起）：

| 参数 | 作用 | 说明 |
| --- | --- | --- |
| `--protocols` | 要创建的直连协议 | 逗号分隔；`none` 表示只建 Argo / 回源节点 |
| `--ports proto=port,...` | 各协议入站端口 | 不传或留空则随机分配 10000–65535（网页生成器同样如此） |
| `--snell-ver 5\|6` | Snell 版本 | 默认 6；v5 不支持流量整形（`--snell-mode` 只能 default） |
| `--argo-transport xhttp\|ws\|both` | Argo 节点传输 | both = 同端口同时开 ws 与 xhttp（路径不同） |
| `--cdn-origin-host` / `--cdn-origin-port` | 回源域名 / 回源端口 | 回源域名同时是证书签发名与客户端 SNI；端口默认 24444 |
| `--cdn-transport xhttp\|ws\|both` | 回源节点传输 | xhttp 为 mihomo 特有，Cloudflare 侧按普通 HTTPS 回源 |
| `--cdn-cert` / `--cdn-key` | 自定义源站证书 | 服务器上的 PEM 路径；不填则自签 |
| `--server-ip` | 分享链接里的入口地址 | 双栈/内网机器务必显式指定，否则取本机入口 IP |

Argo 与回源节点各占一个端口（Argo 默认 8001，回源默认 24444），两者相同会被拒绝。


分享链接默认使用 IPv4；菜单「9. 全局设置」可切换 `v4 / v6 / auto`（仅双栈机器需要调整）。

## Snell 分享格式（v1.13.8）

Snell 有两种分享表示，默认两种都输出（`snell_link_format=both`），各自的解析器只会命中自己认识的那一行：

```text
snell://example-psk-change-me@203.0.113.10:24450?version=6&mode=default&reuse=1#%E7%A4%BA%E4%BE%8B%E8%8A%82%E7%82%B9%20snell-v6   # URI：面板 / 客户端
示例节点 = snell, 203.0.113.10, 24450, psk=example-psk-change-me, version=6, reuse=true, tfo=true                             # Loon/Surge 代理行：Sub-Store 只认这种
```

- Snell v6：PSK 必须 12–255 字节（支持 UTF-8），`--snell-mode default|unshaped|unsafe-raw` 可选（默认 `default`，不写 mode 字段）；Snell v5：只要求 PSK 非空，不支持 mode（设为非 default 会被拒绝），URI 只输出 `version=5&reuse=1`。
- 只要 URI：`sbm add --snell-link-format uri --protocol snell --port 24450`（写进 `snell_link_format`，之后 `sbm list` / `sbm sub` 都按它出）
- 只要代理行：`--snell-link-format surge`；单次临时覆盖：`snell_link_format=uri sbm list`
- 为什么默认 `both`：Sub-Store 的 Snell 解析器只有 `/^[^=,]*=\s*(?:snell|opensnell)\s*,/i` 这一条，不认 `snell://`；不少面板/客户端则只吃 `snell://`。`both` 时 Sub-Store 会忽略 URI 行（只记一条 `Failed to parse line`），仍能拿到代理行节点。
- Sub-Store 的输出目标也会过滤 Snell：经典 Clash 丢 v4+，Loon 只支持 v4/v5（v6 直接报错），Clash.Meta / sing-box 正常。

## 订阅设置（v1.9.6）

推荐使用固定 Worker 订阅：管理器生成全部节点链接的 base64，上报到 [sub-worker](https://github.com/famintt/sub-worker)，客户端使用固定域名；服务器重启后订阅 URL 不变。

管理器以 `sub/links.txt` 明文节点列表作为唯一变化判断源；该文件内容未变化时不会重复上报，`<token>.txt` 只是派生的 base64 上传缓存。

```bash
sub=1 \
sub_mode=worker \
sub_domain='https://sbsub.example.com' \
sub_token='<sub-worker 的 TOKEN>' \
bash <(curl -fsSL .../install.sh) rep
```

- `sub_domain` 填 Worker 的自定义域名或 `*.workers.dev` 地址；
- `sub_token` 只填原始值，不要带引号或 `TOKEN=`；
- `sub_machine` 可选，默认用 `name` 或主机名生成小写 slug；
- 安装完成后会输出：

```text
https://sbsub.example.com/sub/<machine>/<TOKEN>
```

- 也支持全量合并地址：`https://sbsub.example.com/sub/<TOKEN>`（不带 `/all`）；
- 相关命令：`sbm sub url`、`sbm sub status`、`sbm sub stop`；
- Worker 不可达时不会影响 sing-box 节点安装，只打印订阅上报失败警告。

兼容旧的临时隧道模式：不设置 `sub_mode=worker` 时，`sub=1` 仍会在 `127.0.0.1:18080` 启动静态订阅服务并通过第二个临时 cloudflared 暴露；该域名重启会变化，仅适合测试。

## MTProxy（Go mtg，独立脚本）

与 `sb.sh` **完全分离**的 MTProxy 管理器（工作目录 `/opt/mtproxy`，systemd 服务 `mtp`，二进制 `mtg-go` 来自 jyucoeng/singbox-tools 官方 Go 构建镜像）。单用户模式，端口由你指定，伪装域名 / 通信密钥 / 监听模式（默认 v4）由服务器自动随机生成：

```bash
# 首次安装（配合网页生成器，端口即 mtpt；伪装域、密钥、模式全部随机）
mtpt=20086 bash <(curl -fsSL https://github.com/uizzoo/singbox-manager/releases/latest/download/install.sh)

# 已安装时直接管理
mtpt=20086 mtp            # 安装/更新（改端口自动重装）
mtp info                  # 查看已安装服务连接信息（tg://proxy 链接）
mtp restart               # 重启 MTProxy 服务
mtp un                    # 全量卸载并清理（服务/二进制/配置/日志）
```

| 变量 | 说明 | 默认 |
|---|---|---|
| `mtpt` | 监听端口（必填） | 无 |
| `mtp_domain` | 伪装域名 | 内置列表随机（apple/microsoft/amazon/bing/mozilla） |
| `mtp_secret` | 通信密钥（32 位 hex） | 随机生成 |
| `mtp_ip_mode` | 监听模式 `v4` / `v6` / `dual` | `v4` |

MTProxy 与 sing-box 互不依赖：卸载其中一方不影响另一方；`sbm un` 只卸载 sing-box 相关，MTProxy 需单独 `mtp un`。

## 项目结构

```text
sb.sh / mtp.sh / xm.sh / mh.sh / install.sh   四个入口（sbm / mtp / xm / mmb）
lib/*.sh                     sing-box 内核模块
lib-xray/*.sh                Xray 内核模块
lib-mihomo/*.sh              mihomo 内核模块（与 lib 同名不同内容，独立目录）
lib-common/*.sh              三内核共用模块（io/fmt/storage/settings/cert/tune 等）
metadata/upstream.env        内核版本与 SHA256 钉版（sing-box / Xray）
scripts/watchdog.sh          保活（systemd timer 或 cron，每分钟）
scripts/build-release-bundle.sh  打确定性发布包（含 lib-mihomo 与 mh.sh）
interface/                   网页命令生成器（Pages / Workers 部署，三内核切换）
tests/smoke.sh               冒烟测试（sing-box 364 项）
tests/mihomo-suite-load.sh   mihomo 模块加载与渲染（43 项）
tests/mihomo-install.sh      安装器契约：发布树校验 + MMB_* → mmb 参数（9 项）
tests/proto-picker.cjs / xray-interface-argo.cjs   网页生成器回归
```

## 说明

- 稳健性：`rep`/`ins`/`delall` 前自动快照到 `backups/`（保留 10 份，目录含唯一后缀，且一并备份自签证书/私钥），`sbm restore` 一键回滚；`rep` 在"清空已有节点后"至"提交前"任一环节失败都会自动恢复到安装前状态；watchdog 每轮自动对账清理孤儿记录；Argo 临时域名经公共 DNS（DoH，A/AAAA 任一可解析即通过）发布确认后才写入节点；Argo Token 经环境变量传递，不出现在进程命令行
- 进程识别：service/watchdog 的存活判断与清理全部做 PID→预期二进制的身份校验（`/proc` 可用时），PID 被复用不会导致漏重启或误杀；临时 Argo 隧道日志每次启动截断，避免旧进程残留域名被误解析
- 交付韧性：sing-box 固定版本 + SHA256（官方 → 本仓库镜像多源回退）；cloudflared 强校验模型——拿不到官方 SHA256 时默认 **fail-closed 拒绝安装**，绝不静默以"版本自报"代替完整性校验；仅当显式设置 `CLOUDFLARED_ALLOW_RUNTIME_VERIFY=1` 才允许降级（弱网机器的明确选择，不推荐用于生产）
- 低内存：sing-box/cloudflared 按物理内存与 cgroup 上限自动设置 `GOMEMLIMIT` 软上限（防 OOM）；cloudflared 默认 `http2` 模式压内存尖峰；低于 200MB 内存自动提示资源约束
- 保活：systemd 环境用 service + timer；OpenRC/无 systemd 用 cron + pidfile，cloudflared 异常退出约 1 分钟内自动拉起
- WS-TLS CDN 证书方案：CDN 中转统一单端口（`wspt`=回源端口），Cloudflare SSL 用 Full/Full(Strict) 以 HTTPS 回源；`cert=self` 自签即可支持 Full，`cert=custom` 供 Full(Strict) 用 Cloudflare Origin CA 证书；已废弃 `ws_cdn_origin_port` 明文回源。
- WS-TLS CDN 证书粘贴式导入：`cert=custom` 时界面直接把 PEM 证书/私钥内容粘贴进命令（`cert_b64`/`key_b64`），服务器解码写入托管目录自动加载，无需先上传文件；`cert_path`/`key_path` 文件路径方式保留兼容。
- 网络内核调优（v1.6.0，参数对齐 [jyucoeng/singbox-tools bbr.sh](https://github.com/jyucoeng/singbox-tools)）：默认启用 `BBR + fq`，**不再测速/不再推断带宽**，固定使用 `fq quantum=18028 initial_quantum=90140`、`tcp_rmem=4096 131072 33554432`、`tcp_wmem=4096 16384 33554432`、`tcp_limit_output_bytes=4194304`；持久化到 `/etc/sysctl.d/99-singbox-manager-net-tune.conf`，watchdog 每分钟检查并补齐重启后丢失的 fq qdisc（容器 noqueue 网卡自动跳过）；菜单 **8. BBR+FQ+缓存设置** 可随时重应用/查看，无任何网络测速环节。
- 按需交付：`cloudflared` 仅在启用 Argo（环境变量 `argo` 或已存在 `vless-argo` 节点）时安装；纯 Reality/WS/TUIC/HY2/SOCKS5 部署不再白占约 40MB 磁盘；无 Argo 时更新/重装会自动回收未使用的 cloudflared，添加 Argo 节点时再按需安装。
- 输出格式：`sbm list` / 安装结果改为**名称一行、分享链接单独顶格一行**（前后留空行），终端里双击/三击即可整行复制，不再把"链接: "前缀和 URL 混排。
- 安全：`set -eEuo pipefail`、`umask 077`、secrets/证书/pid 全部 600；分享链接 authority 对 IPv6 正确加方括号（不再先做查询参数编码）；`build_share_link` 局部变量隔离（`fp` 不泄漏到全局）
- CI：shellcheck / bash -n / shfmt / 冒烟测试 / 可复现 bundle 构建 / 版本与 `worker.js` 一致性门禁
- 上游版本见 `metadata/upstream.env`

## 发布流程

1. 更新代码与 `VERSION`
2. 在 **Linux 原生文件系统**（或 CI runner）执行 `bash scripts/build-release-bundle.sh`，将新校验值同步到 `install.sh`；不要在 WSL `/mnt/*`（DrvFs 会伪造 0777 权限）或 Git-for-Windows/MSYS 下构建，否则 bundle 哈希与 CI 不一致
3. 上传 bundle、checksums.txt、install.sh、install.sh.sha256 到 GitHub Release

### CF 部署（三个 Worker，手动控制台教程）

本项目在 Cloudflare 上有三个相互独立的 Worker。结论先行：**命令生成器和脚本分发这两个，复制单个 `worker.js` 到 CF 控制台就够了**（都是自包含单文件，无 KV / D1 / R2 等绑定）；**教程站不行**，它依赖静态资源文件，必须整目录部署。安装与更新的主源是 GitHub Release，CF 分发域名（`dl.hand.cc.cd`）只作回退——**只用 GitHub 安装源的话，三个都不部署也不影响安装**，CF 只是生成器页面、教程站和备用直链。

准备：一个 Cloudflare 账号；要绑自定义域的话，域名须已接入同一 CF 账号。下面每个 Worker 都按「创建 → 粘贴代码 → 部署 → 绑域名 → 验收」写。

#### 1. 命令生成器 `interface/worker.js`（sbm.hand.cc.cd）

页面 HTML 已内嵌在文件里（由 `interface/build.py` 从 `index.html` 生成），无绑定、无密钥。

手动部署步骤：

1. 打开 [Cloudflare 控制台](https://dash.cloudflare.com/) → **Workers 和 Pages（Workers & Pages）→ 创建（Create）→ 创建 Worker（Create Worker）**；
2. 名称填 `sbm`（随意，但记住它），点 **部署（Deploy）** 先把默认 Hello World 部署出去；
3. 进入该 Worker → **编辑代码（Edit code）**，删掉编辑器里的全部默认代码，把仓库 `interface/worker.js` 的**全文**粘贴进去，点 **部署（Deploy）**；
4. 绑域名：该 Worker → **设置（Settings）→ 域和路由（Domains & Routes）→ 添加（Add）→ 自定义域（Custom domain）**，输入 `sbm.hand.cc.cd`（换成你自己的域名），确认；CF 自动建 DNS 并签证书，等状态有效；
5. 验收：打开 `https://你的域名/`，应看到命令生成器页面，切换内核/填端口能生成安装命令。该 Worker 只响应根路径 `/`，`/guide/` 不归它管（见第 3 项）。

可选环境变量：该 Worker → **设置 → 变量和机密（Variables and Secrets）→ 添加**，类型选**纯文本（Text）**，名称 `SBM_DL_DOMAIN`，值填自建分发回退域名（不带协议，如 `dl.example.com`）；页面「CF 备用直链」会改指该域名。不设置则用默认 `dl.hand.cc.cd`。GitHub 主源不受此变量影响。

更新生成器：仓库更新后，重新打开「编辑代码」，用新版 `interface/worker.js` 全文覆盖粘贴，再部署即可；域名和变量不用重设。

或命令行部署：`cd interface && npx wrangler deploy`（`wrangler.toml` 已配好，Worker 名 `sbm`；自定义域在 toml 里是注释示例，取消注释改成自己的域名，或部署后在控制台按第 4 步绑定）。

#### 2. 脚本分发 `sbm-dl-worker.js`（dl.hand.cc.cd，仅回退源）

`install.sh` 与发布包以 base64 内嵌在文件里，无绑定、无密钥；提供 `/install.sh`、`/install.sh.sha256`、发布包及 `/gh/<owner>/<repo>/releases/download/...` 白名单代理（仅限代码内 `GH_ALLOW` 列出的上游仓库）。

手动部署步骤：

1. 控制台 → **Workers 和 Pages → 创建 → 创建 Worker**，名称填 `sbm-dl`，先部署默认代码；
2. 进入该 Worker → **编辑代码**，删掉全部默认代码，把仓库根目录 `sbm-dl-worker.js` 的**全文**粘贴进去（约 300KB，控制台编辑器能装下但打开/粘贴较慢，耐心等它加载完再点部署），点 **部署**；
3. 绑域名：**设置 → 域和路由 → 添加 → 自定义域**，输入 `dl.hand.cc.cd`（换成你自己的分发域名）；
4. 验收：浏览器打开 `https://你的分发域名/install.sh` 应能看到脚本内容；`https://你的分发域名/install.sh.sha256` 应返回一行校验值。经自建域名分发的 `install.sh` 会被 Worker 自动改写回退域名为当前请求域名，自部署换域名无需改脚本；若同时自建了生成器，记得把生成器的 `SBM_DL_DOMAIN` 设成这个域名。

⚠️ **每次发新版必须先重建再重新粘贴**，否则分发的是旧版：

```bash
bash scripts/build-release-bundle.sh   # dist/singbox-manager-<版本>.tar.gz + checksums.txt
python3 scripts/build-cf-dist.py       # 回写 install.sh 版本/哈希，重新内嵌进 sbm-dl-worker.js
```

然后重复第 2 步用新版 `sbm-dl-worker.js` 全文覆盖。或命令行部署：`npx wrangler deploy sbm-dl-worker.js --name sbm-dl --compatibility-date 2024-09-23`。

#### 3. 教程站 `interface/guide/`（sbm.hand.cc.cd/guide/）

**不能只复制 `worker.js`**：该文件只是个 404 兜底，教程正文在 `index.html`、`assets/`、`_headers` 等静态资源里。必须整目录部署，二选一：

方式一，控制台手动上传（Pages 直传）：

1. 控制台 → **Workers 和 Pages → 创建 → Pages → 上传资产（Upload assets）**；
2. 项目名填 `sbm-guide`，把 `interface/guide/` 目录里的 `index.html`、`assets/` 文件夹、`_headers` 一起拖进上传区（`worker.js`、`wrangler.toml` 不用传），点 **部署站点（Deploy site）**；
3. 绑域名：该 Pages 项目 → **自定义域（Custom domains）→ 设置自定义域**，输入你的教程域名（如 `guide.example.com`）；
4. 验收：打开该域名应看到教程页且截图正常加载。

方式二，命令行（Workers 静态资源）：

```bash
cd interface/guide && npx wrangler deploy   # wrangler.toml 已配 [assets] 指向本目录
```

部署后在控制台按上面第 1 项第 4 步绑自定义域。

注意路径：教程站的资源根目录对应 `/`。若要挂在主站的 `/guide/` 路径下（而不是独立子域名），需要给教程 Worker/Pages 加一条 `sbm.hand.cc.cd/guide/*` 路由并实测资源路径映射，部署后确认 `/guide/` 和截图都能打开再对外公布；图省事就用独立子域名。

#### 常见问题

| 现象 | 原因与处理 |
|---|---|
| 生成器打开是 Hello World | 粘贴后没点部署，或粘的是 `interface/index.html` 而不是 `interface/worker.js` |
| 生成器「CF 备用直链」还是旧域名 | 没设 `SBM_DL_DOMAIN`，或值带了 `https://`（只填域名） |
| dl 域名装到旧版 | 发新版后没重建/没重新粘贴 `sbm-dl-worker.js` |
| 教程页截图全裂 | 只传了 `index.html`，漏了 `assets/`；整目录重新上传 |
| 自定义域一直待处理 | 域名不在同一 CF 账号，或已有冲突的 DNS 记录；删掉冲突记录再绑 |

### 可选：二进制镜像源

在仓库创建 `upgrade-mirror` Release 并上传 `metadata/upstream.env` 中列出的 sing-box 压缩包与 cloudflared 二进制（文件名保持一致），弱网机器在官方源不可达时自动回退到该镜像；所有镜像文件仍执行相同 SHA256 校验。不上传镜像不影响正常功能。

## 注意事项

- `sbm rep` 会清空全部节点；`TUIC` 自签模式链接默认带跳过校验参数
- Argo 临时隧道域名会变化，用 `sbm list` 获取最新地址

## Sub-Store 合并上传（v1.13.10）

同一 VPS 的节点块按「IP 或域名 + 端口」识别：上传时整块覆盖本机旧块；同 IP 或同域名但端口不同的块会保留并追加；不同 VPS 块之间用一行空行分隔。旧的扁平内容会自动迁移为空行分组格式；Snell URI 与 Surge/Loon `snell, host, port` 行都参与同一身份判断。

## 许可证

本项目采用 [GNU General Public License v3.0](LICENSE)（GPL-3.0）开源。本项目 fork 自 famintt/Singbox-Manager，上游归属见各文件说明。
