# 本机部署口径与踩坑记录（Hatch local，2026-12）

这台机器上 panel 跑在 `127.0.0.1:7863`（`frp` 暴露 `<PUBLIC_ENDPOINT>`），出口**只有**一条 MITM 代理
（`<EGRESS_PROXY>`，Go 侧走 `data/proxy-pool.json`，脚本侧走 `HTTP(S)_PROXY`）。下面三条是实际踩到、
有完整证据的，不是推测。

## 1. `auth state (upstream 0): … net/http: TLS handshake timeout`

**症状**：面板日志/DSH 里刷 `Post "https://copilot.tencent.com/v2/plugin/auth/state?platform=workbuddy": net/http: TLS handshake timeout`。

**根因**：本机 DNS 返回的是 fake-IP（`copilot.tencent.com → 198.18.23.47`），只有经代理 CONNECT 才能出网。
旧版（≤ 2026.11.11.1119）的**登录链路（`auth/state`、`auth/token`、`login/account`）不走代理池**，直连 → TCP 通但
TLS 永远握不上 → Go 的 10s `TLSHandshakeTimeout` 抛错。不是偶发抖动，是必现。

**证据**：

| 测试 | 结果 |
| :--- | :--- |
| 直连 `curl https://copilot.tencent.com` | 15s 超时 |
| 经代理同一 POST（21 次采样） | 21/21 `200`，TLS 握手 0.28–0.41s |
| 旧版 updater 打 `api.github.com` | 每天同一句 TLS handshake timeout（同一根因） |
| 新版 `POST /panel/api/login/start` | 回显 `"proxy":"代理 <EGRESS_PROXY>"` |

**修法**：升级到 **≥ v2026.12.6.750**（`features.login_bind_proxy` 默认 true，登录与刷新都走代理出口并绑定该号）；
本机钉 **v2026.12.16.1225**。用 `scripts/upgrade_wb2api.sh` 升级，脚本会顺手把配置加固项打上。

**连带影响（重要）**：refresh 走不通时，面板把「刷新失败」判成「token 已确认失效」→ 直接禁用账号。所以旧版在
这类机器上会**一边报网络错、一边把好号逐个踢掉**。

## 2. 空号池时 `/healthz` 返回 503 → 外部探活把面板反复重启

`/healthz` 的语义是"有没有可用账号"，号池为空必然 503。若探活（patrol / k8s probe / 监控）拿它当存活判据，
会每分钟 `restart` 一次，日志里表现为 `loaded 0 account` 与 `loaded N account` 交错。
**建议**：存活探针只用端口 / `GET /panel/`；把 `/healthz` 当业务指标。本机 `patrol` 已改成只查端口。

## 3. 账号快照会被"自己塞回来"

旧口径：把 `credentials/workbuddy/auths/*.json`（打包那一刻线上的账号）随包带走。问题是历史上每个包都钉着
**同一批旧号**，包一旦被解开铺回加载目录，`restore_credentials.sh` / `bootstrap.sh` 就把旧号写回线上——表现成
「删掉的账号自己回来了」。**证据**：清空 14 分钟后，`auths/` 里 34 个文件**同一毫秒新建**（birth time 相等），
但 mtime 仍保留 11 月——保时间戳的归档还原，不是程序重写。

**本机口径**：
- 打包/入库只带**当次**线上账号，并在同目录写 `MANIFEST.txt`（`packed_at` / `live_count` / 每文件 sha256）；
- 还原脚本默认 **不写** WorkBuddy 账号（`--force` 才写）；
- 要清号：先 `systemctl stop workbuddy-7863`，再删 `auths/*.json`——**只删文件不清内存**，进程里还是旧号池。

## 4. 11140 连坐

`403 {"code":11140,"msg":"request illegal"}`（中文文案「账号存在异常行为，已被限制使用」）是账号级风控终态。
旧版处理是「禁用该号 + 立刻换下一个」，一个请求能把整池顺着轮转送进风控。新版有连坐保护
（同 15 分钟窗 ≥2 个号被限 → 全池暂停派发 `upstream.restriction_hold_seconds`，默认 1800s），本机已开。

## 5. 运行参数（本机实际值）

| 项 | 值 | 为什么 |
| :--- | :--- | :--- |
| 版本 | v2026.12.16.1225 | 登录走代理 + 连坐保护 + 每凭据连接池 |
| `features.login_bind_proxy` | true | 见 §1 |
| `upstream.restriction_hold_seconds` | 1800 | 见 §4 |
| `upstream.conn_pool_per_credential` | true | 多号并发不串连接 |
| `upstream.tls_fingerprint` | node | 复刻 Node 侧 JA3/JA4 |
| 代理健康检查 | `http://connectivitycheck.gstatic.com/generate_204`，30s / 15s / 5 次 | 原来拿 `https://www.workbuddy.cn/` 当探针，上游 500 就把出口判死（`no healthy proxy available` 一小时刷 38 次） |
| 探活 | 只查 7863 端口 | 见 §2 |
