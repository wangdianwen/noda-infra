# wiki-fetch — 百科服务端取页容器（noda-apps#659）

#655 业主裁定（2026-12-15）：弃 Mac 真实 Chrome 工具（noda-apps ops/wiki-fetch +
noda-infra launchd-mac 方案），统一服务端 Playwright。r4s 本机探针实证 8 台
browser 源全部 200 无挑战（ARM64 Alpine + 系统 chromium + playwright python，
700MB 限位），「需真实 Chrome」前提被推翻；Mac 方案的队列/节奏/合规纪律原样
平移到服务端实现。

```
取页容器（一次性，--rm，挂 noda-network）
  GET  {NODA_API_BASE}/api/nearby/wiki/fetch-queue?limit=N   ← 空队列即 0 退出（不启 chromium）
  逐条：等主机间隔 ≥2s → chromium 取页 → 判挑战 → 抽正文
  POST {NODA_API_BASE}/api/nearby/wiki/ingest                ← 送正文 / 上报失败
```

API 面走 docker 内网直连 noda-api-prod:3014（`NODA_API_BASE` 指 noda-network
地址；公网路径被前沿 CF bot 规则 403——urllib 默认 UA，2026-12-16 实测——API
调用已带自报 UA 作回退，但部署口径=内网）。取页面走公网（目标源站本来就在墙外）。

退出语义（noda-apps#715 同型护栏，issue #48）：`0` 正常结束（至少取回一些页；
队列为空 / dry-run 同为 0）；`1` 接口不可用、意外错误、或整轮没有取回任何页
（含全部页取页失败）；`2` 令牌问题；`3` 仅 `--probe`：挑战页 / 取页失败。单页
异常（如 SPA 二次导航打断 page.evaluate 的「Execution context was destroyed」）
不崩轮：按取页失败上报服务端、记台账（url + 错误类 + 计数，summary 行
「单页崩溃 / 崩溃页」）后继续下一页。

合规红线（逐条复核口径）：**自报 UA**（缺省整串替换为声明式
`noda-bot/1.0 (+https://noda.co.nz)`——headless 原生串带 HeadlessChrome 字样会被
CF 403，2026-12-16 teara 对照实验实证；`WIKI_FETCH_UA=append` 可切回 Mac 版
「原生串后追加 noda-wiki/1.0」口径）、**无反检测**（普通 headless chromium，零
stealth、不点验证框、只动 UA 一处其余指纹不动）、
**挑战即停**（命中即上报 challenge，服务端让主机冷却）、**正文不落盘**（容器无
持久卷，正文只存在内存与那一次请求体；日志只记地址/结果/耗时）。内存限位
`--memory=700m` 写死在包装器——OOM 只杀取页容器，不连坐 prod。

## 文件

| 文件 | 用途 |
|---|---|
| `Dockerfile` | ARM64：python:3.11-alpine + apk chromium nodejs + pip playwright（pin 1.66.0；`PLAYWRIGHT_NODEJS_PATH=/usr/bin/node`） |
| `wiki_fetch.py` | 取页脚本（契约平移自 noda-apps ops/wiki-fetch/wiki_fetch.py；差异见文件头注） |
| `wiki-fetch-run.sh` | r4s 宿主 cron 包装器（资源守卫 + 名字锁 + 限位 + 显式 tag） |

## 构建（r4s 本地，ARM64 原生；docker root 在大盘）

```bash
tar -C deploy/wiki-fetch -cf - . | ssh r4s "docker build -t wiki-fetch:<tag> -"
```

tag 用 pin 口径（如 wiki-fetch:c5391d2 或日期版），不用 latest 漂浮——升版 = 改
env 文件里 WIKI_FETCH_IMAGE 一行再跑。

## 部署 / 配置（r4s）

```bash
# 1) 运行时脚本（真源 /mnt/mmc1-4/System/Scripts/，本目录是档案）
scp deploy/wiki-fetch/wiki-fetch-run.sh r4s:/mnt/mmc1-4/System/Scripts/
ssh r4s chmod 700 /mnt/mmc1-4/System/Scripts/wiki-fetch-run.sh

# 2) 凭据 / 配置（仓库零密钥，同 ip-ban.env 惯例）
ssh r4s 'install -m 600 /dev/null /etc/noda/wiki-fetch.env'
# 内容：
#   WIKI_FETCH_TOKEN=<Doppler noda/prd 同名 secret>
#   WIKI_FETCH_IMAGE=wiki-fetch:<tag>
#   WIKI_FETCH_LIMIT=50        # 选填，缺省 50；容器内硬顶 100（#666）
#   NODA_API_BASE=http://noda-api-prod:3014
#                              # 内网直连（容器挂 noda-network）；公网会被前沿
#                              # CF bot 规则 403（urllib 默认 UA，2026-12-16 实测）
#   WIKI_FETCH_UA=replace      # 选填，缺省 replace（声明式 bot UA）；append=Mac 口径
#   WIKI_FETCH_UA_STRING=...   # 选填，replace 模式整串 UA（缺省 noda-bot/1.0）

# 3) crontab（repo 改动合并进 main 后，r4s pull 再装，保持 repo=live 字节一致）
ssh r4s "crontab -" < deploy/crontab-r4s-host
sh deploy/cron-drift-check.sh   # 对账 0 漂移
```

节奏：每天 13:30（NZ 时区）——沿用 #655 Mac 方案既定缺省，避开 03:00-07:00
运维密集窗。心跳 `hb ok/fail r4s:wiki-fetch` 进 noda-ops:3017（admin cronjobs 页可见）。

日志：容器 stdout → `/var/log/noda-wiki-fetch.log`（docker logs 不留，--rm 即弃），
由既有 04:45 log-trim 收敛（noda-*.log >5MB 截 1MB）。

## 状态与联动（2026-12-16 部署时点）

- **取页队列为空**（`{"items":[],"queue":{"new":0,"recheck":0,"cooling":0}}`）：
  wiki_cards 无任何 browser 模式卡。根因在数据面：teara 已 Admitted 但种子清单
  未入 discovery.json（#655 已知缺口，teara 走 #655）；legislation 有种子文件
  （nearby/api/nearbydata/wikiseed/legislation-seeds.json）但未接线未准入。
  **发现班灌入 browser 候选后本班次自动开始产卡，无需容器侧改动。**
- **准入联动待办**（noda-apps 侧台账 wikisources.go）：health / civildefence /
  fishandgame / legislation 四台的 `Admitted: true` 翻转，以「容器实跑 ingest 200」
  为前置——队列空时维持不动（AND 门），本单报告只给 probe 复核证据。
- 8 源 probe 复核命令（容器内 `--probe`，不上送）：

```bash
ssh r4s "docker run --rm --memory 700m --env-file /etc/noda/wiki-fetch.env <image> --probe https://teara.govt.nz/en/new-zealand-in-brief"
```
