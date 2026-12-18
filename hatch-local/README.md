# hatch-local — 本机运行口径（叠加层，不含上游 Go 改动）

这个目录是 **Po-Po-Me/workbuddy2api-panel** fork 里唯一由本机维护的部分：把「这台机器上实际怎么跑」固化成
可复现的文件。上游 Go 源码一行没改（`main` 保持跟随 `misakano7545/workbuddy2api-panel`）。

## 目录

| 路径 | 作用 |
| :--- | :--- |
| `NOTES.md` | 三条实打实的踩坑记录：登录链路不走代理导致的 `TLS handshake timeout`、空号池 `/healthz` 503 被反复重启、账号快照被"自己塞回来"；含证据表与运行参数 |
| `config/config.hatch.json` | 脱敏后的 panel 配置模板（`api_key` 置 `CHANGE_ME_wb2api_key`；其余按本机口径调过） |
| `config/proxy-pool.health.json` | 代理健康检查口径（中性 204 探针 / 30s / 15s / 5 次）；**不含凭据**，节点 URL 由启动脚本从 `$HTTPS_PROXY` 注入 |
| `scripts/start_workbuddy.sh` | systemd 入口：把 `$HTTPS_PROXY` 的账号密码同步进 `data/proxy-pool.json`，再 `exec ./wb2api`；另带启动后 4×15s 目录预热 |
| `scripts/workbuddy_models_watch.sh` | 5 分钟一次的模型目录看门狗（auths 热重载撞代理抖动会吃 5 分钟负缓存） |
| `scripts/upgrade_wb2api.sh` | 按 Release 升级二进制：下载 → 校验 ELF → 备份旧二进制/配置 → 幂等加固配置 → 重启 → 起不来自动回滚 |
| `systemd/*` | 单元正本。出口代理凭据走 `EnvironmentFile=/etc/workbuddy-7863/env`（600），**不写进 unit、不进仓** |

## 铺到机器上

```bash
# 1) 依赖与目录
sudo install -d -m 700 /etc/workbuddy-7863
sudo tee /etc/workbuddy-7863/env >/dev/null <<'EOF'
HTTP_PROXY=http://USER:PASS@PROXY_HOST:3128
HTTPS_PROXY=http://USER:PASS@PROXY_HOST:3128
ALL_PROXY=http://USER:PASS@PROXY_HOST:3128
NO_PROXY=localhost,127.0.0.1,::1
EOF
sudo chmod 600 /etc/workbuddy-7863/env

# 2) 脚本与单元
install -m 755 scripts/start_workbuddy.sh scripts/workbuddy_models_watch.sh scripts/upgrade_wb2api.sh \
  /home/hatch/workspace/deploy/scripts/
install -m 644 systemd/workbuddy-7863.service systemd/workbuddy-models-watch.* /etc/systemd/system/
systemctl daemon-reload

# 3) 首次取二进制 + 配置
bash /home/hatch/workspace/deploy/scripts/upgrade_wb2api.sh v2026.12.16.1225
python3 - <<'PY'
import json,shutil
c=json.load(open('/home/hatch/workspace/projects/workbuddy2api-panel/config.json'))
t=json.load(open('config/config.hatch.json'))
t['api_key']=c.get('api_key','')          # 只把 key 填回去，其余用本机口径
json.dump(t,open('/home/hatch/workspace/projects/workbuddy2api-panel/config.json','w'),indent=2,ensure_ascii=False)
PY

# 4) 起服务
systemctl enable --now workbuddy-7863.service
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:7863/panel/
```

## 纪律

- **凭据不入库**：`auths/*.json`、`data/state.json`、`data/proxy-pool.json`（含代理密码）、`config.json`（含 `api_key`）、
  `credentials/github/pat.token` 一律不进 git；本目录只放模板。
- **账号快照只带当次**：要备份账号，导出时只写当前线上账号并附 `MANIFEST.txt`（`packed_at` / `live_count` / sha256），
  不保留历史；还原默认跳过，`--force` 才写。理由见 `NOTES.md` §3。
- **升级走脚本**：手改二进制容易漏 `login_bind_proxy` 这类新开关，`upgrade_wb2api.sh` 会一并加固并留回滚点。

## 上游

- fork 自 <https://github.com/misakano7545/workbuddy2api-panel>（MIT，`main` 跟随上游）
- 本机改动都在分支 `hatch-local` 的 `hatch-local/` 下；上游若有同名开关变化，以 Release Notes 为准
