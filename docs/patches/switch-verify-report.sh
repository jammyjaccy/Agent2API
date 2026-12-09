#!/bin/sh
# 一键切换 + 验收 + 失败回滚 + 自行上报 (2026-12-09 积分账号名补丁)
# 为什么单独成一个脚本并 nohup 跑: 我自己的模型流量也走这个网关(localhost:3065),
# 重启网关会打断发起切换的会话. 脚本独立于会话运行, 结果写文件并用 orca CLI 上报,
# 即使会话被中断, 协调者也能拿到结论.
set -u
NEW=agent2api:3.6.6-credits-20261209
COMPOSE=/home/software/agent2api/docker-compose.yml
BAK=/home/software/agent2api/docker-compose.yml.bak-20261209-credits
RESULT=/tmp/a2a-switch-result.txt
FROM=orca_session_id:ba33aa90-5eb0-4148-ab11-3abb93fbc940
TO=orca_session_id:185451de-d3bf-4565-8f16-bbaba294ac44
TOKEN=$(python3 -I -c "import json;print(json.load(open('/home/jimmy-phanteks/.claude/settings.json'))['env']['ANTHROPIC_AUTH_TOKEN'])")
LOG=/tmp/a2a-switch.log
: > "$LOG"

say() { echo "$@" | tee -a "$LOG"; }

say "=== $(date '+%F %T') 开始切换 ==="
docker image inspect "$NEW" >/dev/null 2>&1 || { say "FATAL: $NEW 不存在"; echo "FAIL 镜像不存在" > "$RESULT"; exit 1; }
[ -f "$BAK" ] || { say "FATAL: 缺 compose 备份"; echo "FAIL 缺 compose 备份" > "$RESULT"; exit 1; }

say "-- 切换前"
docker inspect agent2api --format 'image={{.Image}} cfg={{.Config.Image}} health={{.State.Health.Status}}' 2>&1 | tee -a "$LOG"

say "-- 改 compose"
sed -i "s|^\(\s*image:\s*\).*|\1$NEW|" "$COMPOSE"
grep -n 'image:' "$COMPOSE" | tee -a "$LOG"

say "-- up -d --force-recreate"
( cd /home/software/agent2api && docker compose up -d --force-recreate agent2api ) >>"$LOG" 2>&1

say "-- 等健康"
i=0
while [ $i -lt 45 ]; do
  st=$(docker inspect agent2api --format '{{.State.Status}}' 2>/dev/null || echo unknown)
  h=$(docker inspect agent2api --format '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' 2>/dev/null || echo none)
  [ "$st" = "running" ] && { [ "$h" = "healthy" ] || [ "$h" = "none" ]; } && { say "   status=$st health=$h"; break; }
  i=$((i+1)); sleep 2
done
say "-- 切换后"
docker inspect agent2api --format 'image={{.Image}} cfg={{.Config.Image}} health={{.State.Health.Status}}' 2>&1 | tee -a "$LOG"

say "-- 三项验收"
fail=0
code=$(curl -s -o /dev/null -w '%{http_code}' -m 15 http://127.0.0.1:3065/v1/models)
say "1) /v1/models -> $code"
[ "$code" = "200" ] || fail=1

abody=$(curl -s -m 15 -H "x-api-key: $TOKEN" http://127.0.0.1:3067/api/accounts)
printf '%s' "$abody" | python3 -I -c '
import sys,json
d=json.load(sys.stdin)["data"]["accounts"]
missing=[a["id"] for a in d if not (a.get("displayName") or "").strip()]
print("2) /api/accounts n=%d missingDisplayName=%d" % (len(d), len(missing)))
if missing: print("   MISSING:", missing[:5])
sys.exit(0 if not missing else 1)
' 2>&1 | tee -a "$LOG" || fail=1

for r in today all; do
  cbody=$(curl -s -m 15 -H "x-api-key: $TOKEN" "http://127.0.0.1:3067/api/stats/credits?range=$r")
  printf '%s' "$cbody" | python3 -I -c '
import sys,json,re
rng=sys.argv[1]
d=json.load(sys.stdin)["data"]["accounts"]
pat=re.compile(r"-account-[0-9a-f]{8}")
raw=[a["id"] for a in d if pat.search(a["label"]) or a["label"]==a["id"]]
print("3) credits range=%s rows=%d rawid=%d" % (rng, len(d), len(raw)))
for a in d: print("     %-18s %s" % (a["label"], a["id"][:44]))
sys.exit(0 if not raw else 1)
' "$r" 2>&1 | tee -a "$LOG" || fail=1
done

if [ "$fail" = "0" ]; then
  say "=== RESULT: PASS ==="
  echo "PASS" > "$RESULT"
  BODY="切换完成并通过三项验收. 新镜像 agent2api:3.6.6-credits-20261209 (id 21b2e79efa1c) 已在跑, 旧 3.6.6 未被覆盖. 验收: /v1/models 200; /api/accounts 全部账号 displayName 非空; /api/stats/credits 的 range=today 与 range=all 两个区间都不再出现 -account-[0-9a-f]{8} 原始 id. 详细输出见 /tmp/a2a-switch.log."
else
  say "=== RESULT: FAIL -> 回滚 ==="
  cp -p "$BAK" "$COMPOSE"
  ( cd /home/software/agent2api && docker compose up -d --force-recreate agent2api ) >>"$LOG" 2>&1
  sleep 20
  say "-- 回滚后"
  docker inspect agent2api --format 'image={{.Image}} cfg={{.Config.Image}}' 2>&1 | tee -a "$LOG"
  echo "FAIL" > "$RESULT"
  BODY="切换后三项验收未通过, 已自动回滚到备份镜像并恢复 compose. 回滚后 image id 见 /tmp/a2a-switch.log 末尾 (应为 3950b38c48b5). 验收失败项与完整输出见 /tmp/a2a-switch.log."
fi

orca orchestration send --from "$FROM" --to "$TO" --type question \
  --subject "里程碑4/4 切换完成: $(cat $RESULT)" --body "$BODY" >>"$LOG" 2>&1
say "=== $(date '+%F %T') 脚本结束 ==="
