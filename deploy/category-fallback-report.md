# category-fallback-report.sh — noda-apps#496 AC5 兜底占比防护报表

r4s 宿主机周跑只读 SQL 报表 + 阈值 TG 告警（noda-apps issue #496 AC5「防护指标上线（报表可跑、阈值告警可触发）」，2026-11-28 部署；**2026-11-29 v2 随 step2 批量修正落地按拍板修订**）。运行副本：`r4s:/mnt/mmc1-4/System/Scripts/category-fallback-report.sh`。

## 口径 v2（权威源：noda-apps `ops/issue496/fallback-rate-snapshot.mjs`，feedSQL 同构）

- 池 = `nearby_items WHERE type='place'`；分母 = `status='active'` 行（expired/merged/rejected 非活跃行单列计数，不计入比率）。
- **兜底 = `category_slugs` 与键集（33 slug）无交集**（=Go `PlaceCategoryForSlugs` 无命中；obscure/art 显式哨兵计入已分类，不再算兜底）。键集 = `place-category-keys.json` 全量镜像——v1 30 slug（url-tree.ts @ 959bb4d6）+ #496 三新键（viewpoint/beach→attractions、art→hidden-gems）。
- **双口径**：raw 兜底率（含已沉底，**拍板告警指标**）与 feed 可见兜底率（剔 `pool_visibility='sunk'`，机制 M2 后线上真实面）。
- 基线 2026-11-29（step2 修正后 prod 实测，与 noda-apps ops 快照脚本逐项一致）：raw **54.71%**（14,032/25,647）/ feed 可见 **17.86%**（4,580/25,647）/ 沉底 9,452；残池 top：accommodation 4,325（#477 豁免族）/ garden 198（拍板庭园保留族）/ recreation 53 / venues 4。v1 基线（修正前 2026-11-28）= 65.31%（16,747/25,644），口径不可直比（词表+沉底双断点）。

## 阈值

- 默认 **60%** = 修正后 raw 基线 B(54.7%) + 5pp（2026-11-29 业主拍板口径 B+5pp），作用于 raw 兜底率。
- 覆写：`FALLBACK_ALERT_PCT=<n> sh category-fallback-report.sh`（单次）；改默认值直接编辑脚本头 `ALERT_PCT` 行。
- 词表漂移哨兵：池内出现基线词表（`r4s:/mnt/mmc1-4/System/Scripts/.category-fallback-slugs`，首跑自动生成）外新 slug → 并入告警，告警后并入基线（仅首现告警）。入池管线引入新 tag 时应先扩白名单/沉底名单再放行。

## 行为

1. 三重前置守卫（参照 swap-debt-guard 形态）：1min 负载 ≥ `LOAD_MAX`(默认 4) / postgres 容器不在跑 / psql 连不上 —— 任一不过 → TG 告警 + exit 1（cron 行尾 `|| hb fail` 落心跳）。
2. 主体：4 条只读 SELECT（汇总/按城/残池 top5 slug/池 slug 词表），日志 append `/var/log/noda-category-fallback.log`。
3. 阈值 raw 兜底率 ≥ 60%（或词表新 slug 首现）→ TG 告警（走 `telegram-alert.sh`，Zcode For Ben bot）；否则静默（日志简报）。
4. 心跳由 **cron 行尾持有**（`&& hb ok … || hb fail …`），与 r4s 宿主机全部既有任务同风格；脚本自身不发心跳。

## crontab 注册（已装机，2026-11-28）

```
0 7 * * 0 /mnt/mmc1-4/System/Scripts/category-fallback-report.sh >> /var/log/noda-category-fallback.log 2>&1 && /mnt/mmc1-4/System/Scripts/hb ok r4s:category-fallback-report '0 7 * * 0' || /mnt/mmc1-4/System/Scripts/hb fail r4s:category-fallback-report '0 7 * * 0'
```

- 取位周日 07:00：**06:30 已被 container-update-check 占用**（2026-10-27 emSign 事件新增），并避开 05:00 镜像清理 / 05:10 快照 / 05:30 swap 清债 / 06:00(每月 1 号) overture / 03:30 百度上传。
- 注册方式 append-only（`(crontab -l; cat 新行) | crontab -`，前后各备份 `~/crontab-backup-<日期>-*`），未改动任何既有条目。
- ⚠️ 仓内 `deploy/crontab-r4s-host` 与 r4s 线上 crontab 此前已漂移（线上为交错损坏后手工归位版本），本行**仅注册到线上**、未回写仓内 crontab 文件——重装 crontab 时需从线上导出为准，本文件此行为准。

## 人工复跑

```bash
# 正常跑（静默/日志简报）
ssh r4s "/mnt/mmc1-4/System/Scripts/category-fallback-report.sh"
ssh r4s "tail -15 /var/log/noda-category-fallback.log"

# 验证阈值告警通路（真实 TG 一条；默认阈值已是 60，强制触发用 50）
ssh r4s "FALLBACK_ALERT_PCT=50 /mnt/mmc1-4/System/Scripts/category-fallback-report.sh"

# 验证守卫通路（真实 TG 一条 + exit 1）
ssh r4s "LOAD_MAX=0 /mnt/mmc1-4/System/Scripts/category-fallback-report.sh; echo rc=\$?"
```

## 词表同步纪律

改 `SLUG_TO_PLACE_CAT`（web/Go 双仓同 commit 镜像）时必须同步本脚本 `WL` VALUES 块；白名单变更会改变兜底率口径——变更当周日志里的比率与历史不可直比，需在 #496 注明断点。
