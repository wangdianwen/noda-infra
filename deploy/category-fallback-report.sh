#!/bin/sh
# noda-apps#496 AC5 —— hidden-gems 兜底占比防护报表（周跑只读）。
# 2026-11-29 v2：#496 step2 批量修正落地后按拍板修订——
#   ① 词表 30→33 slug（+viewpoint/beach→attractions、art→hidden-gems 显式哨兵，
#      与 nearby/web/src/lib/__fixtures__/place-category-keys.json 同步）；
#   ② 兜底口径改「键集无交集」（=Go PlaceCategoryForSlugs 无命中 / noda-apps
#      ops/issue496/fallback-rate-snapshot.mjs 同构）——obscure/art 显式哨兵
#      计入已分类，不再算兜底；
#   ③ 双口径：raw 兜底率（拍板告警指标）+ feed 可见兜底率（剔 pool_visibility='sunk'，
#      机制 M2 后的线上真实面）+ 沉底量；
#   ④ 阈值 70%（修正前临时水位）→ 60% = 修正后 raw 基线 B(54.7%)+5pp（业主拍板口径）。
# 口径（单一真源 = feedSQL 同构谓词）：
#   池 = nearby_items WHERE type='place'；分母 = status='active' 行（非 active 单列不计率）；
#   兜底 = category_slugs 与键集（33 slug）无交集；raw 率含已沉底，feed 可见率剔沉底。
# 基线 2026-11-29（step2 修正后 prod 实测，与 noda-apps ops 快照脚本对账一致）：
#   raw 54.7%（14,032/25,647，其中 accommodation 4,325 豁免族为最大保留桶）
#   feed 可见 17.9%（4,580/25,647，garden 保留族 198 / recreation 53 / venues 4）
#   已沉底 9,452（机制 M2，退出列表池、详情直达保留）。
# 阈值默认 60% = B+5pp；env FALLBACK_ALERT_PCT 可覆写。
# 三重前置守卫（参照 swap-debt-guard 形态）：1min 负载 / postgres 容器在跑 / psql 可连，
#   任一不过 → TG 告警 + exit 1（cron 行尾 `|| hb fail` 落心跳；hb 由 cron 行持有，
#   与 r4s 宿主机全部既有任务同风格，脚本自身不发心跳）。
# 词表漂移哨兵（audit README §3.7 建议）：池内出现基线词表外新 slug → 并入告警，
#   基线存同目录 .category-fallback-slugs（首跑自动生成；新 slug 告警后并入基线=仅首现告警）。
# 周跑周日 07:00：06:30 已被 container-update-check 占用（2026-10-27 emSign 事件新增），
#   避开 05:00 镜像清理 / 05:10 快照 / 05:30 swap 清债 / 03:30 百度上传 / 06:00(每月1号) overture。
# 只读承诺：全程仅 SELECT；唯一写入 = 本机日志 + 词表基线文件（r4s 本地，非业务库）。
# 存档：noda-infra deploy/category-fallback-report.sh（本文件为其运行副本）。

LOG=/var/log/noda-category-fallback.log
SLUGS_FILE=/mnt/mmc1-4/System/Scripts/.category-fallback-slugs
ALERT_PCT=${FALLBACK_ALERT_PCT:-60}   # 2026-11-29 拍板修订：raw 基线 54.7% + 5pp
LOAD_MAX=${LOAD_MAX:-4}
DB_CONTAINER=${DB_CONTAINER:-noda-infra-postgres-prod}
TS=$(date "+%F %T")
log() { echo "$TS $*" >> "$LOG"; }
tg() { /mnt/mmc1-4/System/Scripts/telegram-alert.sh "$*" >/dev/null 2>&1; }
psql() { docker exec "$DB_CONTAINER" psql -U postgres -d noda_prod -At -c "$1"; }

# 键集 33 slug（noda-apps place-category-keys.json 全量镜像；改词表必须 web/Go/本脚本三处同步）
WL="(VALUES
 ('market','markets'),('national-park','national-parks'),('obscure','hidden-gems'),
 ('attraction','attractions'),('campsite','camping'),('playground','playground'),
 ('track','tracks'),('attractions','attractions'),('camping','camping'),
 ('national-parks','national-parks'),('tracks','tracks'),('viewpoint','attractions'),
 ('beach','attractions'),('art','hidden-gems'),
 ('restaurant','food'),('cafe','food'),('bar','food'),('casual_eatery','food'),
 ('fast_food','food'),('coffee_shop','food'),('chinese','food'),('japanese','food'),
 ('indian','food'),('thai','food'),('korean','food'),('vietnamese','food'),
 ('italian','food'),('pizza','food'),('mexican','food'),('turkish','food'),
 ('greek','food'),('seafood','food'),('malaysian','food'))"

# ---- 守卫 1：1 分钟负载 ----
load=$(awk '{print int($1)}' /proc/loadavg)
if [ "$load" -ge "$LOAD_MAX" ]; then
  log "SKIP: load=$load >= $LOAD_MAX"
  tg "noda#496 兜底报表跳过：r4s 1 分钟负载 $load >= $LOAD_MAX，周跑窗口另行观察（下个周日 07:00 自动重试）。"
  exit 1
fi

# ---- 守卫 2：DB 容器在跑 ----
state=$(docker inspect -f '{{.State.Running}}' "$DB_CONTAINER" 2>/dev/null)
if [ "$state" != "true" ]; then
  log "FAIL: container $DB_CONTAINER not running (state=$state)"
  tg "noda#496 兜底报表失败：postgres 容器 $DB_CONTAINER 未在运行（state=$state），请人工检查。"
  exit 1
fi

# ---- 守卫 3：psql 可连 ----
if [ "$(psql 'SELECT 1' 2>/dev/null)" != "1" ]; then
  log "FAIL: psql not connectable to noda_prod"
  tg "noda#496 兜底报表失败：容器在跑但 psql 连不上 noda_prod，请人工检查。"
  exit 1
fi

# ---- 主体：只读查询（任一失败 → TG + exit 1） ----
failq() {
  log "FAIL: $1"
  tg "noda#496 兜底报表失败：$1，请人工检查 /var/log/noda-category-fallback.log。"
  exit 1
}

# Q1 汇总：分母/raw 兜底/feed 可见兜底/沉底/非 active/双率
q1=$(psql "WITH w(slug,cat) AS $WL,
classified AS (
  SELECT i.status AS status, i.pool_visibility AS pv,
         NOT EXISTS (SELECT 1 FROM unnest(i.category_slugs) s JOIN w ON w.slug=s) AS fb
  FROM nearby_items i
  WHERE i.type='place')
SELECT 'DEN|'||count(*) FROM classified WHERE status='active'
UNION ALL SELECT 'HG|'||count(*) FROM classified WHERE status='active' AND fb
UNION ALL SELECT 'HGV|'||count(*) FROM classified WHERE status='active' AND fb AND pv IS DISTINCT FROM 'sunk'
UNION ALL SELECT 'SUNK|'||count(*) FROM classified WHERE status='active' AND pv='sunk'
UNION ALL SELECT 'NA|'||count(*) FROM classified WHERE status<>'active'
UNION ALL SELECT 'RATE|'||round(
  (SELECT count(*) FROM classified WHERE status='active' AND fb)::numeric*100
  / NULLIF((SELECT count(*) FROM classified WHERE status='active'),0), 2)
UNION ALL SELECT 'RATEV|'||round(
  (SELECT count(*) FROM classified WHERE status='active' AND fb AND pv IS DISTINCT FROM 'sunk')::numeric*100
  / NULLIF((SELECT count(*) FROM classified WHERE status='active'),0), 2)") \
  || failq "兜底率汇总查询报错"
DEN=$(echo "$q1" | sed -n 's/^DEN|//p')
HG=$(echo "$q1" | sed -n 's/^HG|//p')
HGV=$(echo "$q1" | sed -n 's/^HGV|//p')
SUNK=$(echo "$q1" | sed -n 's/^SUNK|//p')
NA=$(echo "$q1" | sed -n 's/^NA|//p')
RATE=$(echo "$q1" | sed -n 's/^RATE|//p')
RATEV=$(echo "$q1" | sed -n 's/^RATEV|//p')
if [ -z "$DEN" ] || [ -z "$HG" ] || [ -z "$RATE" ] || [ -z "$RATEV" ]; then failq "汇总结果缺失（DEN=$DEN HG=$HG RATE=$RATE RATEV=$RATEV，池结构异常？）"; fi

# Q2 按城 feed 可见兜底率（rate 降序，全城；沉底行退出列表池后这是用户真实面）
CITIES=$(psql "WITH w(slug,cat) AS $WL,
classified AS (
  SELECT i.city_slug AS city, i.pool_visibility AS pv,
         NOT EXISTS (SELECT 1 FROM unnest(i.category_slugs) s JOIN w ON w.slug=s) AS fb
  FROM nearby_items i
  WHERE i.type='place' AND i.status='active')
SELECT city||'|'||count(*)||'|'||count(*) FILTER (WHERE fb AND pv IS DISTINCT FROM 'sunk')||'|'||
       round(count(*) FILTER (WHERE fb AND pv IS DISTINCT FROM 'sunk')::numeric*100/count(*),2)
FROM classified GROUP BY city
ORDER BY round(count(*) FILTER (WHERE fb AND pv IS DISTINCT FROM 'sunk')::numeric*100/count(*),2) DESC") \
  || failq "按城分布查询报错"

# Q3 feed 可见兜底残池 top5 slug（沉底行不可见，不进残池）
TOPSLUGS=$(psql "WITH w(slug,cat) AS $WL,
classified AS (
  SELECT i.category_slugs AS slugs, i.pool_visibility AS pv,
         NOT EXISTS (SELECT 1 FROM unnest(i.category_slugs) s JOIN w ON w.slug=s) AS fb
  FROM nearby_items i
  WHERE i.type='place' AND i.status='active')
SELECT unnest(slugs) AS slug, count(*) AS n FROM classified
WHERE fb AND pv IS DISTINCT FROM 'sunk' GROUP BY slug ORDER BY n DESC, slug LIMIT 5") \
  || failq "残池 top slug 查询报错"

# Q4 池内全量 slug 词表（漂移哨兵基线源）
POOLSLUGS=$(psql "SELECT unnest(category_slugs) AS slug, count(*) AS n
FROM nearby_items WHERE type='place' AND status='active'
GROUP BY slug ORDER BY slug") || failq "池 slug 词表查询报错"

# ---- 词表漂移哨兵（仅 r4s 本地文件写入，非业务库） ----
NEW=""
if [ ! -f "$SLUGS_FILE" ]; then
  echo "$POOLSLUGS" | cut -d'|' -f1 > "$SLUGS_FILE"
  log "vocabulary baseline created: $(wc -l < "$SLUGS_FILE") slugs"
else
  NEW=$(echo "$POOLSLUGS" | cut -d'|' -f1 | grep -vxFf "$SLUGS_FILE" | sort)
  if [ -n "$NEW" ]; then
    echo "$NEW" >> "$SLUGS_FILE"
    log "new slugs appended to vocabulary: $(echo "$NEW" | tr '\n' ' ')"
  fi
fi

# ---- 常规日志（简报级） ----
log "OK: fallback_raw ${RATE}% (${HG}/${DEN}) fallback_visible ${RATEV}% (${HGV}/${DEN}) sunk=${SUNK} threshold=${ALERT_PCT}% non_active=${NA}"
echo "$CITIES" | while IFS= read -r row; do log "city_visible $row"; done
log "top-visible-fallback-slugs: $(echo "$TOPSLUGS" | tr '\n' ' ')"

# ---- 阈值判断 / 告警 ----
OVER=$(awk -v r="$RATE" -v t="$ALERT_PCT" 'BEGIN{print (r+0>=t+0)?1:0}')
if [ "$OVER" = "1" ] || [ -n "$NEW" ]; then
  CITYTOP=$(echo "$CITIES" | head -4 | awk -F'|' '{printf "%s %.2f%%(%s/%s)  ", $1,$4,$3,$2}')
  SLUGTOP=$(echo "$TOPSLUGS" | awk -F'|' '{printf "%s=%s  ", $1,$2}')
  msg="[noda#496 兜底率告警] raw 兜底 ${RATE}%（${HG}/${DEN}）≥ 阈值 ${ALERT_PCT}%（基线 B+5pp，2026-11-29 拍板）；feed 可见 ${RATEV}%（${HGV}/${DEN}），沉底 ${SUNK}"
  msg="$msg
Top城(feed可见): $CITYTOP"
  msg="$msg
Top可见兜底slug: $SLUGTOP"
  [ -n "$NEW" ] && msg="$msg
词表新slug首现: $(echo "$NEW" | tr '\n' ' ')（已并入基线，入池管线引入新 tag 请先扩白名单/沉底名单）"
  msg="$msg
日志: /var/log/noda-category-fallback.log"
  tg "$msg"
  log "ALERT: TG sent (rate=${RATE}% >= ${ALERT_PCT}% and/or new slugs)"
fi
exit 0
