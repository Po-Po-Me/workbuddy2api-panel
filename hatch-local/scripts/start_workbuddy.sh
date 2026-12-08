#!/bin/bash
cd ~/workspace/projects/workbuddy2api-panel || exit 1

# 1) 出口代理凭据同步（v37）：新版二进制不读 HTTP(S)_PROXY 做上游出站，只认
#    data/proxy-pool.json 里的代理节点。换机/密码轮换后 unit 的 Environment 会被
#    refresh_proxy_units.py 刷新，但 proxy-pool.json 不会自己变——不同步就全站
#    "proxy route: no healthy proxy available"。这里开机时把 $HTTPS_PROXY 的
#    账号密码写进同 host:port 的节点（id/name/realms 全部保留）。
python3 - <<'PY'
import json, os, urllib.parse
pool = os.path.expanduser('~/workspace/projects/workbuddy2api-panel/data/proxy-pool.json')
env = os.environ.get('HTTPS_PROXY') or os.environ.get('https_proxy') or ''
if env and os.path.exists(pool):
    u = urllib.parse.urlsplit(env)
    if u.username:
        try:
            with open(pool) as f:
                data = json.load(f)
        except Exception:
            data = None
        if data:
            changed = 0
            for p in data.get('proxies', []):
                pu = urllib.parse.urlsplit(p.get('url', ''))
                if pu.hostname == u.hostname and pu.port == u.port:
                    new = '%s://%s:%s@%s:%s' % (pu.scheme or u.scheme or 'http',
                                                u.username, u.password or '',
                                                u.hostname, u.port)
                    if new != p.get('url'):
                        p['url'] = new
                        changed += 1
            if changed:
                tmp = pool + '.tmp'
                with open(tmp, 'w') as f:
                    json.dump(data, f, indent=2, ensure_ascii=False)
                os.replace(tmp, pool)
                print('proxy-pool: refreshed credentials for %d node(s)' % changed)
PY

# 2) 启动后目录预热（v37）：进程一启动就并发探上游模型目录，而此时代理池健康检查还没
#    跑完，global 目录探测会撞 "no healthy proxy available" 并被记 5 分钟负缓存 —— 表现为
#    重启后头几分钟 /v1/models 只有 cn 侧模型、global: 全部消失（DSH 模型选择器跟着少一半）。
#    这里在后台等代理活着后强制重探一次（refresh=1 会清负缓存与 1h 缓存），最多试 4 次。
(
  for i in 1 2 3 4; do
    sleep 15
    K=$(python3 -c "import json;print(json.load(open('config.json')).get('api_key',''))" 2>/dev/null)
    [ -n "$K" ] || continue
    body=$(curl --noproxy '*' -s -m 90 -H "Authorization: Bearer $K" \
      'http://127.0.0.1:7863/panel/api/models?refresh=1' 2>/dev/null)
    case "$body" in
      *'"global:'*) break ;;
    esac
  done
) >/dev/null 2>&1 &

exec ./wb2api -config ./config.json
