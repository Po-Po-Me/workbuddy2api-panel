#!/bin/bash
# upgrade_wb2api.sh — 按 GitHub Release 升级 wb2api 二进制（带备份、配置加固、失败回滚）
#
# 背景：面板的登录/刷新链路在 v2026.12.6.750 之前不走代理池（见 NOTES.md 第 1 条），
# 出口只有代理、DNS 又是 fake-IP 的机器上，auth/state 必现 net/http: TLS handshake timeout，
# 且 refresh 失败会被判成「token 已确认失效」→ 账号被禁用。所以升级是必需动作，不是可选动作。
#
# 用法：
#   bash upgrade_wb2api.sh v2026.12.16.1225
#   DIR=~/panel bash upgrade_wb2api.sh v2026.12.16.1225 --dry-run
set -euo pipefail

DIR="${DIR:-/home/hatch/workspace/projects/workbuddy2api-panel}"
SERVICE="${SERVICE:-workbuddy-7863}"
REPO="misakano7545/workbuddy2api-panel"
TAG="${1:-}"
DRY=0
[ "${2:-}" = "--dry-run" ] && DRY=1
[ -n "$TAG" ] || { echo "用法：$0 <tag，如 v2026.12.16.1225> [--dry-run]"; exit 2; }
[ -f "$DIR/config.json" ] || { echo "[FAIL] 找不到 $DIR/config.json"; exit 2; }

ASSET="wb2api-panel-${TAG#v}-linux-amd64.zip"
URL="https://github.com/$REPO/releases/download/$TAG/$ASSET"
TS="$(date -u +%Y%m%dT%H%M%SZ)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "=== [1/5] 下载 $TAG"
curl -fsSL --max-time 300 -o "$WORK/$ASSET" "$URL" || { echo "[FAIL] 下载失败：$URL"; exit 1; }
echo "      $(stat -c%s "$WORK/$ASSET") bytes"
( cd "$WORK" && unzip -oq "$ASSET" ) || { echo "[FAIL] 解包失败"; exit 1; }
NEW="$(find "$WORK" -maxdepth 2 -name wb2api -type f | head -1)"
[ -n "$NEW" ] || { echo "[FAIL] 包里没有 wb2api"; exit 1; }
file "$NEW" | grep -q 'ELF 64-bit' || { echo "[FAIL] 不是 linux/amd64 二进制"; exit 1; }

echo "=== [2/5] 备份现行二进制与配置"
if [ "$DRY" = 0 ]; then
  cp -a "$DIR/wb2api"     "$DIR/wb2api.bak-$TS"
  cp -a "$DIR/config.json" "$DIR/config.json.bak-$TS"
  echo "      wb2api.bak-$TS / config.json.bak-$TS"
else
  echo "      (dry-run) 跳过"
fi

echo "=== [3/5] 配置加固（幂等）"
python3 - "$DIR/config.json" <<'PY'
import json,sys,os
p=sys.argv[1]; c=json.load(open(p))
c.setdefault('features',{}).update({'login_bind_proxy': True, 'busy_retry': True, 'busy_wait_seconds': 60})
u=c.setdefault('upstream',{})
u.setdefault('restriction_hold_seconds',1800)   # 11140 连坐保护：不换号硬打
u.setdefault('conn_pool_per_credential',True)
u.setdefault('conn_pool_max_identities',512)
u.setdefault('conn_pool_idle_seconds',300)
json.dump(c,open(p+'.tmp','w'),indent=2,ensure_ascii=False); os.replace(p+'.tmp',p)
print('      login_bind_proxy=%s restriction_hold_seconds=%s conn_pool_per_credential=%s'
      % (c['features']['login_bind_proxy'],u['restriction_hold_seconds'],u['conn_pool_per_credential']))
PY

if [ "$DRY" = 1 ]; then echo "=== [4/5] (dry-run) 不替换二进制"; exit 0; fi

echo "=== [4/5] 替换并重启"
install -m 755 "$NEW" "$DIR/wb2api"
systemctl restart "$SERVICE"

echo "=== [5/5] 验收"
sleep 8
systemd_is_ok=0
for _ in $(seq 1 12); do
  if systemctl is-active --quiet "$SERVICE"; then systemd_is_ok=1; break; fi
  sleep 2
done
if [ "$systemd_is_ok" != 1 ]; then
  echo "[FAIL] 服务没起来，回滚"
  cp -a "$DIR/wb2api.bak-$TS" "$DIR/wb2api"
  cp -a "$DIR/config.json.bak-$TS" "$DIR/config.json"
  systemctl restart "$SERVICE" || true
  exit 1
fi
echo "      $(systemctl is-active "$SERVICE") | $(grep -c . /dev/null 2>/dev/null; true)"
journalctl -u "$SERVICE" --no-pager -o cat --since '-2min' | grep -E 'loaded [0-9]+ account|listening on' | tail -2
echo "=== 完成。回滚：cp -a $DIR/wb2api.bak-$TS $DIR/wb2api && systemctl restart $SERVICE"
