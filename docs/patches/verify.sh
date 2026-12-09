#!/bin/sh
# 切换后三项验收 (2026-12-09 积分账号名补丁). 任何一项不过 -> 立刻回滚.
# 口径与账号个数无关 (协调者 2026-12-10 确认):
#   1) /api/accounts 200 且每个账号 displayName 非空
#   2) /api/stats/credits 的 range=today 与 range=all 里 label 都不匹配原始 id 模式
#   3) /v1/models 200
set -u
TOKEN=$(python3 -I -c "import json;print(json.load(open('/home/jimmy-phanteks/.claude/settings.json'))['env']['ANTHROPIC_AUTH_TOKEN'])")
fail=0

code=$(curl -s -o /dev/null -w '%{http_code}' -m 10 http://127.0.0.1:3065/v1/models)
echo "1) GET /v1/models -> $code"
[ "$code" = "200" ] || fail=1

body=$(curl -s -m 10 -H "x-api-key: $TOKEN" http://127.0.0.1:3067/api/accounts)
code=$(printf '%s' "$body" | head -c 0; curl -s -o /dev/null -w '%{http_code}' -m 10 -H "x-api-key: $TOKEN" http://127.0.0.1:3067/api/accounts)
echo "2) GET /api/accounts -> $code"
printf '%s' "$body" | python3 -I -c '
import sys,json
d=json.load(sys.stdin)["data"]["accounts"]
missing=[a["id"] for a in d if not (a.get("displayName") or "").strip()]
print("   accounts=%d missingDisplayName=%d" % (len(d), len(missing)))
if missing: print("   MISSING:", missing[:5])
sys.exit(0 if not missing else 1)
' || fail=1

for r in today all; do
  body=$(curl -s -m 10 -H "x-api-key: $TOKEN" "http://127.0.0.1:3067/api/stats/credits?range=$r")
  printf '%s' "$body" | python3 -I -c '
import sys,json,re
rng=sys.argv[1]
d=json.load(sys.stdin)["data"]["accounts"]
pat=re.compile(r"-account-[0-9a-f]{8}")
raw=[a["id"] for a in d if pat.search(a["label"]) or a["label"]==a["id"]]
print("3) credits range=%s rows=%d rawid=%d" % (rng, len(d), len(raw)))
for a in d: print("     %-16s %s" % (a["label"], a["id"][:44]))
sys.exit(0 if not raw else 1)
' "$r" || fail=1
done

if [ "$fail" = "0" ]; then echo "RESULT: PASS"; else echo "RESULT: FAIL -> 回滚"; fi
exit "$fail"
