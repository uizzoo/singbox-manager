# Singbox-Manager 节点直报 Sub-Store 方案（sub_mode=substore）

> 适用版本：基于 famintt/Singbox-Manager v1.9.5 补丁，脚本仓库：uizzoo/singbox-manager（fork 自 famintt/Singbox-Manager）
> 补丁文件：`lib/sub.sh`、`lib/node-auto.sh`（原文件已备份为 `*.orig`）；`index.html` / `worker.js` 已加 Sub-Store 直报 UI，worker.js 由 index.html 重新生成（内容逐字节一致）

## 一、解决什么问题

原版 sub 模式（worker）上报的是 **base64 编码**的节点链接，发给自建的 sub-worker（CF Worker + KV）。
本补丁新增 `sub_mode=substore`：把节点以 **裸链接**（`vless://xxxx` 每行一条，非 base64）直报给
Sub-Store backend，作为「本地订阅」（source=local）管理，可选归入一个组合订阅（分组）。

## 二、工作方式

每台 VPS 上报一个以机器名命名的订阅：

| 动作 | API | 说明 |
|---|---|---|
| 上报/更新节点 | `POST /api/subs` 或 `PATCH /api/sub/{machine}` | body: `{"name":"机器名","source":"local","content":"vless://..."}`（content 为多行裸链接） |
| 首次判断 | `GET /api/sub/{machine}` | 200→PATCH 更新；404→POST 创建 |
| 归组（可选） | `GET/PATCH/POST /api/collection...` | 组不存在→创建；已存在→**合并追加**本机名，不覆盖其他机器 |
| 订阅链接 | `GET {base}/download/{machine}?target=SingBox` | 写入 `sub/url`，可直接给客户端 |

- 节点链接来源不变：`sub_build_file()` 逐节点生成的 `vless://...` 写在 `sub/links.txt`，直接作为 content 上报。
- `sub_token` 可选：配置了就带 `Authorization: Bearer <token>` 头。
- `sub_target` 默认 `SingBox`，可改 `ClashMeta` / `JSON`。
- 订阅内容变更（加/删节点）后自动重新上报；Sub-Store 端 content 即最新裸链接。

## 三之补充、共享订阅模式（多机一条订阅，sub_shared=1）

不想每台 VPS 一条订阅时，加 `sub_shared=1`：所有机器上报到**同一条**订阅
（名字由 `sub_shared_name` 指定，默认取 `sub_machine`——**多机共享时必须显式设置同一个名字**）。

工作方式：

1. 上报前先 GET 共享订阅现有 content；
2. 去掉**本机上一次上报的行**（记录在本地 `sub/last-uploaded.txt`），追加本次 `links.txt` 的行，按行去重；
3. 订阅存在→PATCH，不存在→POST 创建；
4. 订阅内容 hash 没变的机器自动跳过上传（不变更不打流量）。

效果：其他机器的节点不受影响；本机节点变更后只覆盖本机那几行。

```bash
sub=1 sub_mode=substore \
  sub_domain=https://sub.example.com \
  sub_shared=1 \
  sub_shared_name=myfleet \        # 所有机器必须相同
  sub_machine=vpsA \               # 仅用于 status 显示与日志
  sub_token=你的token \            # 可选
  bash install.sh
```

客户端订阅地址：`https://sub.example.com/download/myfleet?target=SingBox`。

限制：`sub/last-uploaded.txt` 丢失（重装系统且没保留 `/usr/local/etc/singbox-manager/`）时，
旧节点行会残留在共享订阅里，需手动在 Sub-Store 端清理或保持 BASE_DIR 不删。
## 三、安装补丁

补丁已写入本目录 bundle。在 **每台 VPS** 上把两个文件替换到安装位置（默认 `LIB_DIR=/usr/local/lib/singbox-manager`）：

```bash
cp lib/sub.sh       /usr/local/lib/singbox-manager/sub.sh
cp lib/node-auto.sh /usr/local/lib/singbox-manager/node-auto.sh
```

## 四、配置与使用

### 方式 A：环境变量（一键安装时）

```bash
sub=1 \
  sub_mode=substore \
  sub_domain=https://你的SubStore后端域名 \   # 必填
  sub_machine=myvps1 \                        # 可选，默认主机名；多机必须各不相同
  sub_token=你的token \                       # 可选
  sub_collection=我的分组 \                   # 可选，归入组合订阅
  sub_target=SingBox \                        # 可选，默认 SingBox
  bash install.sh
```

### 方式 B：settings.json

安装后在 `/usr/local/etc/singbox-manager/settings.json` 里加：

```json
{
  "sub_enabled": "1",
  "sub_mode": "substore",
  "sub_domain": "https://sub.example.com",
  "sub_machine": "myvps1",
  "sub_collection": "我的分组",
  "sub_target": "SingBox"
}
```

配置后重启服务或重跑一次安装/更新流程触发上报，Sub-Store 里即出现名为 `myvps1` 的订阅。

### CLI 行为

- `singbox-manager status`：显示 Sub-Store 后端、分组、上报目标、订阅链接。
- 节点变更后自动重新上报。

## 五、Sub-Store 端效果

- 订阅列表多出 `myvps1`（source=local），点开 content 就是裸链接明文。
- 若配了 `sub_collection`，组合订阅里自动出现 `myvps1`；其他机器继续上报会**追加**进同一分组，互不覆盖。
- 客户端订阅地址：`https://sub.example.com/download/myvps1?target=SingBox`（或分组 `/download/我的分组?target=SingBox`）。

## 六、E2E 测试结论（mock Sub-Store，全部通过）

1. 首次上报 → `POST /api/subs` 创建（201），content 为裸链接 `vless://uuid-3@9.9.9.9:443?security=reality#node-c`。
2. 节点变更后再报 → `PATCH /api/sub/{machine}`，content 更新为最新裸链接。
3. 分组不存在 → `POST /api/collections` 创建 `{"name":"mygroup","subscriptions":["testvps"]}`。
4. 分组已存在（`['other-vps']`）→ 合并追加为 `['other-vps','m2']`，不覆盖。
5. `bash -n` 语法检查通过；原版文件 `*.orig` 备份在旁，可随时回滚。

## 七、注意事项

- `sub_machine` 建议显式设置且全网唯一（默认主机名，重名会互相覆盖订阅）。
- Sub-Store backend 需可达，域名建议 HTTPS。
- content 是明文裸链接，Sub-Store 端口别裸奔（至少开 token / 前端访问控制）。