#!/usr/bin/env bash
# issue518 明晨 osm 班断根复验（一次性；验证后自删 launchd 任务）
# 判据：osm 班跑后 ① 2 行已清退 osm 行 image_url 保持 NULL ② 全局无署名残留=0
# 结果发 GH 评论到 noda-apps#518，然后卸载自身 launchd 任务。
set -uo pipefail
Q() { ssh r4s "docker exec noda-infra-postgres-prod psql -U postgres -d noda_prod -At -c \"$1\"" 2>/dev/null | tail -1; }
R1=$(Q "SELECT count(*) FROM nearby_items WHERE id IN ('bc53e5e4-0c59-4919-82ae-b6bed2c522ac','555f693a-356a-4eb3-9a27-26a5da60b60e') AND image_url IS NULL")
R2=$(Q "SELECT count(*) FROM nearby_items WHERE (image_url LIKE '%nearby/crawled/%' OR image_url LIKE '%cdn.eventfinda%' OR image_url LIKE '%images.humanitix%' OR image_url LIKE '%govt.nz%') AND status IN ('active','expired') AND payload::text NOT LIKE '%credit%' AND payload::text NOT LIKE '%image_supply%'")
OSMLOG=$(ssh r4s "docker logs noda-jobs-prod --since '2026-12-01T18:30:00Z' 2>&1 | grep -c 'osm 完成'" 2>/dev/null | tail -1)
VERDICT="✅"
[ "$R1" != "2" ] && VERDICT="❌"
[ "$R2" != "0" ] && VERDICT="❌"
BODY="## osm 面闸门断根终验（launchd 一次性任务 com.noda.issue518.osmverify，$(TZ=Pacific/Auckland date '+%Y-%m-%d %H:%M' NZDT））

| 判据 | 结果 |
|---|---|
| 今日 osm 班已跑（日志 'osm 完成'）| ${OSMLOG:-?} 次 |
| 2 行已清退 osm 行 image_url 保持 NULL | ${R1:-ERR}/2 |
| 全局无署名镜像/热链残留（active+expired，排除 credit/supply 桶）| ${R2:-ERR} |

**verdict: ${VERDICT}**${VERDICT:+}$([ "$VERDICT" = "✅" ] && echo ' —— AND 门最后一条通过，请 @wangdianwen 关单。' || echo ' —— 断根失败，本单保持 open，需回查闸门。')}"
gh issue comment 518 --repo wangdianwen/noda-apps --body "$BODY" >/dev/null 2>&1
launchctl bootout gui/$(id -u)/com.noda.issue518.osmverify 2>/dev/null
rm -f ~/Library/LaunchAgents/com.noda.issue518.osmverify.plist
