# Mac mini 定时任务（launchd 版）

2026-11-05 自宿主 crontab 整体迁出（原因：ZCode 宿主环境写 crontab 被 TCC 卡死，
launchd 的 plist 是普通文件、可版本管理）。r4s 侧仍走 `deploy/crontab-r4s-host`，不在本目录管辖。

## 任务清单

| 标签 | 时间 | 任务 | 日志 |
|---|---|---|---|
| com.noda.gate-probe | 每天 05:30 | website-gate 探针（零凭据） | website-gate/logs/cron.log |
| com.noda.gate-digest | 每天 06:30 | website-gate 日报 --tg --llm | website-gate/logs/cron.log |
| com.noda.container-update-check | 周日 04:00 | 容器镜像自动更新 v2（漂浮 tag pull+recreate+健康验证，失败才 TG）+ r4s 心跳；r4s 侧同款周日 04:30（root cron 错峰） | ~/Library/Logs/noda-container-update.log |
| com.noda.gate-weekly | 周日 07:50 | website-gate 周任务合并单件：GA4 周读数+行为习惯段（28d）--tg --save → 全四门 check --tg → git 提交推送（2026-11-11 部署位由 gate-ga4/gate-check 两件合并而来，#30 按在役形态收敛入库） | website-gate/logs/cron.log |
| com.noda.disk-guard | 每小时 | 磁盘阈值守卫（#29：两级水位告警 <15G 预警 / <8G 告警 + failed 槽位深清）+ r4s 心跳 | ~/Library/Logs/noda-disk-guard.log |
| com.noda.headroom-liveness | 每 5 分钟 | headroom-proxy 存活看门狗（自愈+TG 告警） | ~/.config/headroom/ |
| com.noda.hindsight-liveness | 每 5 分钟 | hindsight 容器僵态自查自愈（#42 AC2：非 running/inspect 失败连续 2 次 → TG 告警 + hindsight-recreate.sh rebuild，1h 冷却；容器名可覆盖做金丝雀测试，覆盖名绝不进 rebuild 分支） | ~/Library/Logs/hindsight-liveness.log |
| com.noda.hindsight-llm-watchdog | 每天 03/09/15/21 | hindsight LLM 配额看门狗（zai 429/402 降级自愈） | hindsight 容器 env 切换 |
| com.noda.gate-bot-watch | 每天 08:00 | website-gate bot_watch（dc 规则残余监测） | website-gate/logs/bot-watch.log |
| com.noda.ops-rounds | 每天 03/09/15/23 | noda-social 小红书四轮运营（run_round.py，工作目录 noda-social） | noda-social xhs-ops 账本 |
| noda.weekly-maintenance | 周日 03:30 | scripts/maintenance/weekly-maintenance.sh | ~/Library/Logs/noda-maintenance.log |
| com.noda.ops-close | 每 5 分钟（RunAtLoad） | noda 任务清单自动关单 B 档消费者（#290；脚本本体仓内 `consumers/ops-task-close-consumer.sh`，install.sh 部署到 `~/Library/Application Support/noda/` 供 plist 绝对路径调用） | ~/Library/Logs/noda-ops-task-close/launchd.{out,err}.log |
| noda.social.archive-sweep | 每天 09:30 | noda-social 档案清扫（`uv run social archive sweep`，cd noda-social） | noda-social xhs-ops/archive-sweep.log |
| noda.social.journal-watchdog | 每小时 | noda-social journal watchdog（`scripts/journal_watchdog.py`，WorkingDirectory noda-social） | noda-social xhs-ops/watchdog.log |
| com.noda.wiki-fetch | 每天 13:30（缺省，待业主定） | 百科 browser 模式取页（noda-apps/ops/wiki-fetch，#604；凭据 ~/.config/noda/wiki-fetch.env） | ~/.config/noda/wiki-fetch.log / .launchd.log |

`reeval-timers/` 下是带日期的一次性复评提醒（TG 通知 noda-apps issue 数据窗到期），火过即失效，仅存档不复用。

07:50/08:00 双件错峰的原设计（ga4 落盘报告由 check 的 git 提交顺带入库）已于 2026-11-11 在部署位合并为单件 com.noda.gate-weekly（07:50 串行 ga4→check→git 推送，同分钟 git 竞争随之消失）；#30（2026-12-13）按在役形态收敛入库。

## 操作

```bash
# 安装/刷新（幂等）
sh deploy/launchd-mac/install.sh

# 手动触发一次（验证用；会真实执行任务）
launchctl kickstart gui/$(id -u)/com.noda.gate-probe

# 查看状态
launchctl print gui/$(id -u)/com.noda.gate-probe

# 卸载单个
launchctl bootout gui/$(id -u)/com.noda.gate-probe
```

## 与原 cron 的语义差异（逐条核对过）

1. `gate-check` 原文 `date +\%F` 的 `\%` 是 **cron 转义**；bash/launchd 下还原为 `date +%F`。
2. 所有命令显式注入 PATH（launchd 默认 PATH 不含 /opt/homebrew/bin；cron 默认路径更窄，原文用的都是绝对路径，此改动为冗余兜底）。
3. 原命令的重定向 `>> ... 2>&1` 保留；plist 的 StandardOut/ErrPath 指向同一文件，兜住 cd 失败等更早的输出。

## 退役记录

原 crontab 全文存档：`crontab-retired-2026-11-05.txt`。用户终端执行
`crontab -l > ~/project/noda-infra/deploy/launchd-mac/crontab-retired-2026-11-05.txt && crontab -r`
即完成退役（launchd 验装成功后执行，避免双跑窗口）。

### 2026-12-13（#31 部署位收编巡检）

- **幽灵 bootout**：`com.noda.issue518.osmverify` 在 launchctl list 在座（last exit 2）但部署位 plist 文件已删（幽灵态）。已 `launchctl bootout gui/501/com.noda.issue518.osmverify`，复扫不在座；其脚本 `scripts/oneshot-518/verify-osm-gate.sh` 仍在仓存档。
- **残渣删除**：部署位 `com.noda.disk-guard.plist.bak-20261129`（旧 daily 07:10 版，已被 hourly 版取代）删除；删除前内容归档 `retired/com.noda.disk-guard.daily-retired.plist`（byte 一致 + plutil -lint OK）。
- **com.noda.issue522.weeklyverify exit 2 定性（豁免，不改脚本本体）**：一次性自删复验件，`verify-weekly-email.sh` line 17 的 BODY 收尾引号被误写为 `\"`，字符串不闭合 → bash `unexpected EOF`（exit 2，与 launchd LastExitStatus=512 吻合）。fail-fast 发生在 gh 评论/自删动作之前，零副作用。其验证对象 wangdianwen/noda-apps#522 已于 2026-12-01 关单，验证目的已被超越，故不修本体（修仓内文件即改在役行为，且该件已无有效触发窗口）。**建议业主拍板：bootout + rm 该 plist**；不处理则 2027-12-04 10:30 会再触发一次同名 exit 2（仍无害）。
- **install.sh 安装 glob** `com.noda.*.plist` → `*.plist`：本次收编的 `noda.social.*` 两件与既有 `noda.weekly-maintenance` 自此纳入幂等安装范围（`retired/`、`reeval-timers/` 为子目录，顶层 glob 不会误装）。
- 第三方 4 件（com.google.GoogleUpdater.wake / com.tencent.Lemon.trash / homebrew.mxcl.postgresql@17 / sh.brew.jenkins-lts）按规约只盘点不收编不动（明细见 #31 交付报告）。

### 2026-12-14（#40 launchd 遗留清尾）

- **com.noda.issue522.weeklyverify 退役三连留证**：仓内副本移入 `retired/`（byte 一致 + plutil -lint OK）；bootout 前 `launchctl print gui/501/com.noda.issue522.weeklyverify` 全量 dump 归档 `retired/com.noda.issue522.weeklyverify.launchctl-print-20261214.txt`；`launchctl bootout gui/501/com.noda.issue522.weeklyverify` exit 0 → 部署位 rm → 复扫 `launchctl list` 不在座、`launchctl print` 报 Could not find service。退役依据（exit 2 定性、#522 已关单、不退役则 2027-12-04 残触发一次）见 2026-12-13 条目。
- **ops-close 消费脚本入仓**：`ops-task-close-consumer.sh`（#290 产物）自部署位 `~/Library/Application Support/noda/` byte 一致拷入 `consumers/`（md5 双侧一致 `ac88dc05ec1a178a70f660e323f24046`，bash -n OK）。install.sh 增补 consumers/ 部署步（顶层 `*.plist` glob 不覆盖子目录）：install 时把 `consumers/*.sh` 刷新到 `~/Library/Application Support/noda/`，plist 的 ProgramArguments 保持部署位绝对路径不动（在役行为零变化），ops-close 自此可完全由本仓复现部署。
- **④ 巡检**：仓内 12 件在役 plist ↔ 部署位逐个 cmp 零漂移（gate-check/gate-ga4 两孤本 #30 已清，两侧均不存在，漂移自然消除）；已知例外：`com.noda.wiki-fetch` 未部署（README 注明待业主定）、`noda.social.*` 两件部署位缺失（#40 巡检新发现，待承接）。
