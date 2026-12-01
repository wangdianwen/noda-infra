#!/usr/bin/env bash
# issue537 明晨 crawl-deals 班窗断根复验（一次性；验证后自删 launchd 任务）
# 前提：#537 闸门修正已随 api 发版生效 + 两行清退已执行。
# 判据（NZDT 2026-12-02 07:10 班窗后；NZDT=UTC+13 → 班窗=2026-12-01T18:05Z 起）：
#   ① crawl-deals 今日已跑（noda-jobs-prod 日志）
#   ② 无署名文件 09f6faa5fab1e84a.jpg 不回归到源行 ccedd309 / 继承行 f27297e6
#     （SupplyImages 合规回填 L2/L3 换新图属合规，不误报）
#   ③ 全库 L1 谓词（deal 供给 L1 且源行 credits 无有效元素）= 0（AC③ 复验）
#   ④ 班窗内 deal 行零「无记账无署名」镜像落图（合规 L1 继承带署名/L2/L3 记账不误报）
# 结果发 GH 评论到 noda-apps#537，然后卸载自身 launchd 任务。
set -uo pipefail
Q() { ssh r4s "docker exec noda-infra-postgres-prod psql -U postgres -d noda_prod -At -c \"$1\"" 2>/dev/null | tail -1; }

DEALS_RUN=$(ssh r4s "docker logs noda-jobs-prod --since '2026-12-01T18:05:00Z' 2>&1 | grep -ci 'crawl-deals'" 2>/dev/null | tail -1)

R_SRC=$(Q "SELECT count(*) FROM nearby_items WHERE id='ccedd309-3ae4-44a1-b3e4-3238442e0d97' AND coalesce(image_url,'') LIKE '%09f6faa5fab1e84a%'")
R_INH=$(Q "SELECT count(*) FROM nearby_items WHERE id='f27297e6-895e-4b81-9fd4-dfb5b68690b6' AND coalesce(image_url,'') LIKE '%09f6faa5fab1e84a%'")

R_PRED=$(Q "SELECT count(*) FROM nearby_items n WHERE n.type='deal' AND n.status='active' AND n.payload->'image_supply'->>'layer'='L1' AND (n.payload->'image_supply'->>'via') LIKE 'place:%' AND NOT EXISTS (SELECT 1 FROM nearby_items s WHERE s.id::text = substring(n.payload->'image_supply'->>'via' from 7) AND EXISTS (SELECT 1 FROM jsonb_array_elements(CASE WHEN jsonb_typeof(s.payload->'image_credits')='array' THEN s.payload->'image_credits' ELSE '[]'::jsonb END) e WHERE jsonb_typeof(e)='object'))")

R_REWRITE=$(Q "SELECT count(*) FROM nearby_items WHERE type='deal' AND updated_at >= '2026-12-01T18:05:00Z' AND image_url LIKE '%nearby/crawled/%' AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(CASE WHEN jsonb_typeof(payload->'image_credits')='array' THEN payload->'image_credits' ELSE '[]'::jsonb END) e WHERE jsonb_typeof(e)='object') AND (payload->'image_supply'->>'layer' IS NULL OR payload->'image_supply'->>'layer' NOT IN ('L2','L3','SVG'))")

VERDICT="✅"
[ "${DEALS_RUN:-0}" -lt 1 ] && VERDICT="❌ deals 班未检出"
[ "${R_SRC:-9}" != "0" ] && VERDICT="❌ 源行回归无署名镜像"
[ "${R_INH:-9}" != "0" ] && VERDICT="❌ 继承行回归无署名镜像"
[ "${R_PRED:-9}" != "0" ] && VERDICT="❌ 谓词非零"
[ "${R_REWRITE:-9}" != "0" ] && VERDICT="❌ 班窗无记账落图"

BODY="## AC④ crawl-deals 班窗断根复验（launchd 一次性任务 com.noda.issue537.dealsverify，$(TZ=Pacific/Auckland date '+%Y-%m-%d %H:%M' NZDT) NZDT）

| 判据 | 结果 |
|---|---|
| ① 今日 crawl-deals 班已跑（noda-jobs-prod 日志命中） | ${DEALS_RUN:-ERR} 次 |
| ② 无署名文件 09f6faa5fab1e84a 回归：源行 ccedd309 / 继承行 f27297e6 | ${R_SRC:-ERR} / ${R_INH:-ERR} |
| ③ 全库 L1 谓词（deal 供给 L1 且源行无有效署名） | ${R_PRED:-ERR} |
| ④ 班窗内 deal 零「无记账无署名」落图（合规继承/L2/L3 不计） | ${R_REWRITE:-ERR} |

**verdict: ${VERDICT}**$([ "$VERDICT" = "✅" ] && echo ' —— #537 AND 门四条全过（①红灯复刻绿灯 ②两行清退+备份在案 ③全库谓词=0 ④班窗零回写），请 @wangdianwen 关单；#518 关单前置随本验证解除（连同 com.noda.issue518.osmverify 08:40 osm 班复验一并收口）。' || echo ' —— 断根失败，本单保持 open 回查闸门。')}"

gh issue comment 537 --repo wangdianwen/noda-apps --body "$BODY" >/dev/null 2>&1
launchctl bootout gui/$(id -u)/com.noda.issue537.dealsverify 2>/dev/null
rm -f ~/Library/LaunchAgents/com.noda.issue537.dealsverify.plist
