#!/bin/bash
# ==============================================================================
# v50  WorkBuddy global 模型目录看门狗
#
# 背景（2026-11-16 实测）：`auths/` 目录热重载会在重载后重新探一次上游模型目录；
# 那一刻若出口代理抖动（日志 `proxy route: no healthy proxy available` /
# `proxy response interrupted`），global 目录探测失败会吃 **5 分钟负缓存**，
# 表现为 /v1/models 里 `global:*` 整段消失、cn 侧照常（DSH 模型选择器少一半）。
# 应用自己的兜底只在启动时（start_workbuddy.sh 的 4×15s 预热），覆盖不到运行期重载。
#
# 本脚本每 5 分钟看一眼 `/panel/api/models`：
#   * global 数量已经正常（默认 ≥10 个；正常态 22–24 个）→ 什么都不做、不写日志；
#   * global 缺失 → 用 `?refresh=1` 强制重探（同时清负缓存与 1h 缓存），最多 3 次；
#   * 连续 3 轮都失败 → 退避 30 分钟再试，避免无脑刷上游。
#
# 只读 + 目录探测，不发对话请求（不消耗额度、不触发上游 11140）。
# 环境变量（测试/调试用）：WATCH_BASE、WATCH_MIN_GLOBAL、WATCH_STATE、WATCH_LOG
# ==============================================================================
set -u

BASE="${WATCH_BASE:-http://127.0.0.1:7863}"
MIN_GLOBAL="${WATCH_MIN_GLOBAL:-10}"
LOG="${WATCH_LOG:-/home/hatch/workspace/deploy/logs/workbuddy-models-watch.log}"
STATE="${WATCH_STATE:-/home/hatch/workspace/deploy/logs/.workbuddy-models-watch.state}"
BACKOFF_SECONDS="${WATCH_BACKOFF_SECONDS:-1800}"
MAX_TRIES=3
RETRY_SLEEP="${WATCH_RETRY_SLEEP:-10}"

mkdir -p "$(dirname "$LOG")"
ts() { date '+%Y-%m-%d %H:%M:%S'; }
log() { echo "$(ts) watch: $*" >> "$LOG"; }

cd /home/hatch/workspace/projects/workbuddy2api-panel 2>/dev/null || exit 0

# global 域被显式关掉时不重探（重探也不会有 global:*，只会白打上游）
GLOBAL_ENABLED=$(python3 -c '
import json
try:
    d = json.load(open("config.json"))
    print("1" if (d.get("global") or {}).get("enabled") else "0")
except Exception:
    print("1")
' 2>/dev/null)
[ "$GLOBAL_ENABLED" = "1" ] || exit 0

K=$(python3 -c 'import json;print(json.load(open("config.json")).get("api_key",""))' 2>/dev/null)
[ -n "${K:-}" ] || { log "config.json 里没有 api_key，跳过"; exit 0; }

# 输出 "total cn global"；不可达/解析失败输出 "-1 -1 -1"
count_models() {
  curl --noproxy '*' -s -m 20 -H "Authorization: Bearer $K" "$1" 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    print("-1 -1 -1")
    raise SystemExit
items = d.get("models") or d.get("data") or []
ids = [str(m.get("id", "")) for m in items]
print(len(ids), sum(1 for i in ids if i.startswith("cn:")), sum(1 for i in ids if i.startswith("global:")))
' 2>/dev/null || echo "-1 -1 -1"
}

# --- 失败退避 ------------------------------------------------------------------
failures=0
last_attempt=0
if [ -f "$STATE" ]; then
  IFS='|' read -r failures last_attempt < "$STATE" 2>/dev/null || true
  case "$failures" in ''|*[!0-9]*) failures=0 ;; esac
  case "$last_attempt" in ''|*[!0-9]*) last_attempt=0 ;; esac
fi
now=$(date +%s)
if [ "$failures" -ge "$MAX_TRIES" ] && (( now - last_attempt < BACKOFF_SECONDS )); then
  exit 0   # 退避期内静默跳过，不写日志
fi

read -r total cn glob <<<"$(count_models "$BASE/panel/api/models")"

if [ "$total" -lt 0 ]; then
  log "panel API 不可达（$BASE），跳过本轮"
  exit 0
fi

if [ "$glob" -ge "$MIN_GLOBAL" ]; then
  [ "$failures" -ne 0 ] && rm -f "$STATE"
  exit 0   # 正常态：不写日志，避免每 5 分钟刷一行
fi

log "global 目录缺失（total=$total cn=$cn global=$glob），开始强制重探"
for i in $(seq 1 "$MAX_TRIES"); do
  read -r total cn glob <<<"$(count_models "$BASE/panel/api/models?refresh=1")"
  if [ "$glob" -ge "$MIN_GLOBAL" ]; then
    rm -f "$STATE"
    log "重探成功 #$i：total=$total cn=$cn global=$glob"
    exit 0
  fi
  [ "$i" -lt "$MAX_TRIES" ] && sleep "$RETRY_SLEEP"
done

failures=$((failures + 1))
printf '%s|%s\n' "$failures" "$(date +%s)" > "$STATE"
log "重探 $MAX_TRIES 次仍失败（total=$total cn=$cn global=$glob，连续失败 $failures 轮），$([ "$failures" -ge "$MAX_TRIES" ] && echo "退避 $((BACKOFF_SECONDS / 60)) 分钟" || echo "下一轮再试")"
exit 0
