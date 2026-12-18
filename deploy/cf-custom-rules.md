# Cloudflare 自定义规则清单（两 zone）与 UA 规则演变

> 权威源=CF API（entrypoint ruleset, phase `http_request_firewall_custom`）。
> 本文件是留档快照；ip-ban.py 每 5 分钟 get→改黑名单/dc→put 回写，**其余规则原样透传**——
> 手工改规则走 API 或面板均可，改完无需动 ip-ban.py。
> 核验命令：见文末。

## 规则清单（2026-11-17 快照；11-07 初版见 git 历史）

### noda.co.nz（4 条自定义 + 1 条限速，按求值顺序）

| # | 描述 | action | 维护方 |
|---|---|---|---|
| 1 | ip-range-blacklist auto（28 段） | block | ip-ban.py 自动 |
| 2 | datacenter-asn-block auto（271 ASN 两分支：滥用 258 无 UA 豁免/大云 13 保留；10-26 扩容 + 11-19 HK 机房全禁批 216——AS218785 判例 + 12-19 NZ 机房批 24——AS61138 Zappie 判例，APNIC delegated 695 ASN 全量 Cymru 实锤，剔除住宅 ISP/政府/IX/非开放托管） | block | ip-ban.py 自动 |
| 3 | block empty/fake/script user agent（11-28 起收编：AHREFS 段豁免） | block | ip-ban.py 托管（2026-11-28 `apply_ua_rule` 自愈，前同手工） |
| 4 | geo-challenge merged 2026-11-07（www added 2026-11-17；Google ASN exempt 2026-11-23；AHREFS 段 exempt 2026-11-28）：admin non-NZ + web non-NZ/AU（apex+www 两 host；静态五段+Google ASN 豁免） | managed_challenge | ip-ban.py 守护（#19 `apply_geo_rule`：默认 observe 漂移只告警零回写；`GEO_RULE_MODE=enforce` 后拉回/重建；canonical 表达式 2026-11-28 更新） |
| 5 | cdn-hotlink-block（Referer 反盗链，ip-ban.py 维护） | block | ip-ban.py 自动 |
| RL | content-nav-burst-guard：150 req/10s（http_ratelimit 阶段，HTML 路径） | block | 手工（#37 放宽） |

**顺序即语义（2026-11-17 判例）**：CF 自定义规则 first-match-wins，只有第一条命中规则的
action 生效。原顺序 geo-challenge 排第 1、blacklist 排第 3 → 136.66.124.196 封禁后仍持续
匹配挑战规则（200 次 managed_challenge 事件、零 block），解掉挑战即穿透封禁名单。
同日 ip-ban.py 新增 `sort_rules_canonical`（RULE_ORDER=blacklist→dc→UA→geo→hotlink）
每轮对账重排——**手工新建规则会排到已知规则之后（未知排尾稳定）；勿手改已知规则的
description 前缀**（`ip-range-blacklist` / `datacenter-asn-block` / `block empty/fake` /
`geo-challenge` / `cdn-hotlink-block`），前缀漂移会被当作未知规则排尾（UA 规则若漂移，
headless UA 会落到挑战而非 403）；#20 起 `step_rule_guard` 每轮对账检测前缀缺失/重复并
TG 告警（分 zone 期望集，同漂移指纹去重，解除报恢复）。

**geo-challenge 表达式（11-23 现行）**：
`(http.host eq "admin.noda.co.nz" and ip.geoip.country ne "NZ") or ((not cf.client.bot) and (ip.geoip.asnum ne 15169 and ip.geoip.asnum ne 396982) and (not ip.src in {66.249.64.0/19 209.85.128.0/17 2001:4860:7::/48}) and (http.host in {"noda.co.nz" "www.noda.co.nz"}) and (not ip.geoip.country in {"NZ" "AU" "TW"}))`
——www.noda.co.nz 11-17 补入（原表达式只 match apex，www 完全无挑战=解挑战旁路；
class.noda.co.nz 已下线不补）。11-23 补 `ip.geoip.asnum ne 15169 and ip.geoip.asnum ne 396982`
（Storebot geo-crawl 判例：cf.client.bot 验不出 Google 特种爬虫，静态三段追不上
geo-crawl 新基建扩张；15169=Google proper、396982=GCP。层级保护不破——dc 大云
分支本就含 396982 且带自报 UA 豁免，非 bot 的 GCP 租户仍被 dc 分支先拦）。

**#19 收编自愈（11-22 记档）**：`apply_geo_rule` 每轮对账 canonical（上面表达式
逐字符）；observe 模式（默认）漂移只 TG 告警零回写，state `geo_guard` 留痕（11-17
至 11-22 零漂移）。**enforce 翻转自动化**：`geo-enforce-flip.sh`（crontab 年度
11-24 17:30）守卫「日志零 geo-rule 漂移/缺失」才写 `GEO_RULE_MODE=enforce` 入
`/etc/noda/ip-ban.env`（marker `/etc/noda/geo-enforce-flipped` 防重放）；翻后漂移
自动拉回 canonical、缺失自动重建（继承 hotlink 自愈语义）。回滚=删 env 行。

#### Cache Rules（http_request_cache_settings 阶段，noda.co.nz；2026-12-08 起）

| 描述 | action | 维护方 |
|---|---|---|
| swjs-cache-bypass：`(http.host eq "noda.co.nz" and http.request.uri.path eq "/sw.js")` | set_cache_settings（Bypass cache） | deploy/cf-swjs-cache-rule.py 托管（#27；**待建**——建立前本阶段为空=全默认，10-25 盘点口径不变；runbook 见变更记录 2026-12-08） |

### shuotong.wang（3 条）

| # | 描述 | action | 维护方 |
|---|---|---|---|
| 1 | ip-range-blacklist auto | block | ip-ban.py 自动 |
| 2 | datacenter-asn-block auto（两分支同 noda；10-25 升 block+拆分） | block | ip-ban.py 自动 |
| 3 | block empty/fake/script user agent（ref=ua-block；11-28 起收编：AHREFS 段豁免） | block | ip-ban.py 托管（2026-11-28 `apply_ua_rule` 自愈，前同手工） |

## UA 规则（block empty/fake/script user agent）

### v1（2026-10-24 上午，仅 noda.co.nz）
只拦**空 UA**与**截断式伪装浏览器**（自称 AppleWebKit 无 Safari/；自称 Mozilla/5.0 无任何真实引擎标记
Chrome//Safari//Gecko/AppleWebKit/Trident），站主 IP 豁免、UA 自带 bot/spider/slurp/crawler 字样豁免。
判例来源：2026-10-24 上午搜狗系伪装浏览器扫描。

### v2（2026-10-24 晚，用户裁定加严，两 zone 同步）
新增第三类拦截：**诚实自报脚本身份的 UA 一律 block**。起因=同日晚 ColoCrossing AS36352 的
`Apache-HttpClient/4.5.14 (Java/21.0.9)` 爬虫（198.46.132.34）从 UA 规则下合法穿过抵达源站——
诚实脚本 UA 不假扮浏览器，v1 射程外。

- 脚本 UA 名单（24 marker，与 ip-ban.py `OBVIOUS_BOT_UA` 同族+大小写变体）：
  Apache-HttpClient / HttpClient / httpclient / python-requests / python-urllib / Python-urllib /
  python-httpx / curl/ / Wget/ / wget / Go-http-client / node-fetch / axios/ / okhttp /
  Java/ / java/ / Scrapy / scrapy / aiohttp / libwww / fasthttp / HeadlessChrome /
  headlesschrome / PostmanRuntime
- 豁免（CF `contains` 区分大小写，故 bot 类豁免全列大小写成对）：
  1. `ip.src` = 47.72.103.104（站主出口；本机 curl/无头测试全走这里）
  2. `cf.client.bot`（CF 验证爬虫：googlebot/bingbot 等）
  3. 自报家门 UA：bot/Bot/spider/Spider/slurp/Slurp/crawler/Crawler +
     点名 ChatGPT-User / Claude-User / Perplexity-User / MistralAI-User / cohere-ai
     （=GEO 引用漏斗，与 dc 规则 `DC_UA_EXEMPTS` 同口径；v1 只豁免 bot 类字样，
     Claude-User/Perplexity-User 的 Mozilla 型 UA 会被 v1 误拦，v2 修正）
- 表达式（v3 现 2013 字符，noda/shuotong 同文；ref：noda=原规则 id cde18ca8a97d46509ac50029365cb7ca，
  shuotong=ua-block）：

```
(http.user_agent eq "") or (ip.src ne 47.72.103.104 and not cf.client.bot and not (
  http.user_agent contains "bot" or http.user_agent contains "Bot" or
  http.user_agent contains "spider" or http.user_agent contains "Spider" or
  http.user_agent contains "slurp" or http.user_agent contains "Slurp" or
  http.user_agent contains "crawler" or http.user_agent contains "Crawler" or
  http.user_agent contains "ChatGPT-User" or http.user_agent contains "Claude-User" or
  http.user_agent contains "Perplexity-User" or http.user_agent contains "MistralAI-User" or
  http.user_agent contains "cohere-ai")
  and ( ((AppleWebKit 无 Safari/ 且无 MicroMessenger/) or (Mozilla/5.0 无任何引擎标记)) or (脚本UA名单 OR 链) ))
```

### v3（2026-11-04，iOS 微信 webview 误拦修复，两 zone 同步：noda v104 / shuotong v45）
「AppleWebKit 无 Safari/」截断伪装条款自 v1（10-24）起把 **iOS 微信内置浏览器全部判成伪装浏览器
block**——微信 iOS webview 的 UA 天生以 `Mobile/15E148 MicroMessenger/…` 结尾、不含 `Safari/`
（Android 微信 UA 带 Chrome/+Safari/ 不受影响）。判例：2026-11-04 02:53Z 用户手机（One NZ 移动
IPv6 2407:7000:b051:ed00::/64）在微信内打开 `/zh/recipes/…` 被 block；站主出口 IP 在豁免名单内，
本机 curl 复测全部通过，误拦持续 11 天无人察觉。修复=该子句加
`and not http.user_agent contains "MicroMessenger"`（微信全端 UA 均带此 token，豁免面最小）。
伪造面评估：爬虫声明 MicroMessenger 可过 UA 条款，但 CN 来源仍被 cn-challenge 挑战、
大云 ASN 分支仍 block（MicroMessenger 不在其 UA 豁免表）、滥用 ASN 无条件 block、
ip-ban 行为闸照收——四层防线不减弱，符合 2026-10-25 三原则①「不误封正常用户」。

### v4（2026-11-28，AHREFS 段豁免 + 手工规则收编托管，两 zone 同步）
**判例**：11-26/27 misban-watch 报 9 条「Ahrefs 官方段被拦实锤」（202.8.40-43.x 打
apex `/sw.js`，UA 截断显示 Chrome Linux）——拉完整 GraphQL userAgent 实为
`HeadlessChrome/155.0.8059.84`（Ahrefs Site Audit JS 渲染器），撞本规则 HeadlessChrome
分支。此前 11-17/11-22 判例只修了源站层（AHREFS_RANGES 入 SAFETY 豁免 + sweep），边缘
这一层漏了——「官方清单=欢迎」教义必须在每层一致。修复两步：

1. **AHREFS 段全局豁免**：表达式外层包 `not ip.src in {202.8.40.0/23 202.8.42.0/23}`
   （静态注册段 2003 年起稳定，伪造面≈0：攻击者需真实 originate 在 Ahrefs 自有段内）。
   v3 三分支/三豁免语义原样保留（13 自报豁免 + 24 脚本名单 + 双伪装分支 + 站主 +
   cf.client.bot）。
2. **收编 `apply_ua_rule` 托管**（hotlink 同款自愈：漂移拉回/缺失重建/收养保原 ref；
   geo/hotlink/dc 同款模式，「改动走代码+测试」原则推广至此）。canonical=`ip-ban.py
   UA_CLAUSE`（纯函数可单测），表达式 ~2.1k 字符 < 4095 上限。

连带：**geo 规则静态豁免面镜像 AHREFS 段**（202.8.40.0/23 202.8.42.0/23 加入静态段集）
——UA 豁免后非 NZ 出口的 Ahrefs 渲染器会落到 geo managed_challenge（爬虫不解挑战=变相
拦），不镜像则边缘修复不完整（11-23 dc 死站豁免镜像 EXTRA 三段同型教训）。misban-watch
D3 加两层政策归档（死站 + vendor-ASN 真值，见变更记录 2026-11-28 七）。

## 变更记录

### 2026-12-08（noda-infra#27：/sw.js Cache Rule 旁路——CF 默认 Browser Cache TTL 4h 改写 no-cache，SW 发版换代即时性受损）

**诊断链路**（改写者=Cloudflare，origin 无辜）：

1. prod 实测（#566 验收观察项）：`curl -sI https://noda.co.nz/sw.js` →
   `cache-control: max-age=14400`、`cf-cache-status: REVALIDATED`。
2. origin 已合规：同套 nginx 配置的 preprod（nearby-preprod.noda.co.nz，无 CF 层）
   同 ETag（`6b15e883-1b35`）响应 `Cache-Control: no-cache`——apex 块 location / →
   seaweedfs-nearby-static snippet → `add_header Cache-Control $nearby_cache_control`，
   /sw.js 落 nearby.map.conf 的 default 分支（红线头注释即本口径，noda-apps#566 契约）。
3. 改写机制：`.js` 在 CF 默认可边缘缓存扩展名列表（无需 Cache Everything）；origin 头
   **不含 max-age** 时，zone Browser Cache TTL（默认 4h=14400s）被盖上**浏览器侧**
   Cache-Control。对照实验：`/_next/static/*` origin `max-age=31536000, immutable`
   原样透传（HIT、age>4h 实证不夹逼）——唯独 sw.js 被改，是因为 no-cache 无 max-age。
   cache_settings 阶段 API 盘点 not_found（无任何缓存规则，与 10-25 全量 review 一致）
   → 全默认行为，「规则缺失」即根因。
4. 影响：浏览器 4h 内直接用本地 sw.js 副本、零请求 → SW 新版本发布后最长 4h 才开始
   被更新检查，拖慢 noda-apps#566 修复（去 4s 导航超时）到达全部用户。

**修法**：`http_request_cache_settings` 阶段单条 bypass 规则（精确路径，其余静态零影响）：

- expression: `(http.host eq "noda.co.nz" and http.request.uri.path eq "/sw.js")`
- action: `set_cache_settings`，action_parameters: `[{"cache": false}]`

旁路后 CF 不缓存该路径，origin `no-cache` 原样到浏览器（cf-cache-status: DYNAMIC，
与 HTML 同路径）→ 浏览器每次导航回源校验 SW 脚本，发版即时换代；sw.js ~7KB，
逐次回源负载可忽略。nginx 侧零改动（origin 本就正确，勿加冗余 location）。

**runbook（二选一）**：

- 面板：noda.co.nz zone → Caching → Cache Rules → Create rule：name
  `swjs-cache-bypass`，匹配 `Hostname eq noda.co.nz AND URI Path equals /sw.js`，
  Then **Cache eligibility: Bypass cache**。
- API：CF_BAN_API_TOKEN 仅 WAF 域授权、对 cache 阶段 403（2026-12-08 实证）——
  doppler noda/prd 建 `CF_CACHE_API_TOKEN`（权限 Zone.Cache Rules:Edit + Zone:Read）
  后 `python3 deploy/cf-swjs-cache-rule.py ensure`（幂等；verify/delete/--dry-run
  同脚本，token 解析顺序见脚本 docstring）。

**回滚**：`python3 deploy/cf-swjs-cache-rule.py delete`（或面板删规则）。

**验收（#27 AND 门）**：`curl -sI https://noda.co.nz/sw.js | grep -iE "cache-control|cf-cache-status"`
→ `cache-control: no-cache` 且 `cf-cache-status: DYNAMIC`（不再 14400/REVALIDATED）。

### 2026-12-06（misban-watch D3 第三层政策归档：滥用 ASN 分支——anonymous "crawler" UA 逐请求换 IP 连报）
11-28 两层归档部署后 D3 仍连报：11-28~12-06 共 11 条全部落在 ABUSE_ASNS（0 真误封），
12-06 当日 5 条（16:50–18:30 NZT 四连，用户反馈刷屏）。判例本体：UA=`Mozilla/5.0
(compatible; crawler)`（无厂商/无 URL/无联系方式的泛化自报，公开 UA 库归 unidentified
scraper），逐请求换 IP（9 事件 9 IP）打 noda.co.nz/images/attractions/*.webp，出口 6 个
滥用 ASN（212238 Datacamp×3/62874 Web2Objects×2/9009 M247×2/11798 Ace/46635
AviationAI/18779 EGIHosting）。CF 事件流实锤（firewallEventsAdaptive 补拉 ref/
description，Free 版实测可用）：近 72h 9 条 block 全部命中 `datacenter-asn-block`
（dc 规则），边缘 403，80h 源站日志该 UA 0 条=防线有效、零漏达。

根因两层：①**D3 归类缺口**——11-28 归档只写了死站与 vendor-ASN 两层，一周复查里同样
点名「政策一致」的 ABUSE ASN 类没落代码；滥用分支 10-25 用户裁定「block 且无 UA
豁免，伪造 bot 字样也 403」，自报 UA 被它拦=政策执行，ASN 入列时归属已人工审过，
「请人工复核 ASN 归属」逐 IP 提请属空转；②**冷却失效**——`misban-d3:<ip>|<source>`
按 ip 维度，对逐请求换 IP 的代理池无效（11-23 DuckAssistBot 486 出口同型教训），
事件数=告警数。

修复（仅 misban-watch，拦截面零变化）：`classify_event` 加第三层 `policy-abuse-asn`
——规则身份（ref==DC_MARKER 或 description 前缀，镜像 `apply_dc_rule` 定位口径）∧
ASN ∈ ABUSE_ASNS → 归档不告警；EVENTS_QUERY 补 `ref description`，collect_events
透传进事件项。**fail-open 边界不放松**：缺规则身份/ASN、非 dc 规则（blacklist 残留=
HubSpot 型/hotlink/UA 规则/geo）、大云分支与 persist 名单（行为派生非 ASN 裁定）
全部照旧 ⚠️ 告警；policy-fakeua 标签优先级不变。真实数据回放（部署前，72h 两 zone
4544 条 block 事件新旧分类器对照）：恰好 9 条 selfid-block→policy-abuse-asn，其余
4535 条分类逐条一致，shuotong.wang 零变化。
部署：commit push → r4s git pull → cp misban-watch.py 到 /mnt/mmc1-4/System/Scripts/ →
单跑验证。测试 237 绿（+7）。

### 2026-11-28 七（Ahrefs HeadlessChrome 判例：UA 规则收编+AHREFS 段豁免、geo 豁免镜像、misban-watch D3 政策归档两层）
一周误封复查（11-21~11-28，26 条告警）定案三件事。判例本体：misban-watch D1 报的
9 条「Ahrefs 官方段实锤」全是 Ahrefs Site Audit JS 渲染器（HeadlessChrome/155 UA，
GraphQL 完整 userAgent 拉取实锤）撞 UA 规则 HeadlessChrome 分支——D1 只看 IP 段不看
UA 的分类缺口，非真误封。源站层 11-17/11-22 已豁免（trip-exempt 日志实证正常），边缘
UA 规则是唯一还在拦的层。

1. **UA 规则收编+AHREFS 段豁免**（见 UA 规则 v4 节）：`apply_ua_rule` 两 zone 托管
   自愈，canonical 外层包 AHREFS 两个 /23。
2. **geo canonical 静态段补 AHREFS**：GEO_CLAUSE 静态三段→五段（+202.8.40.0/23
   202.8.42.0/23），GEO_DESC 同步；test_geo_clause 快照更新至 2026-11-28 版。enforce
   单次拉回（同 11-23 部署流程；env GEO_RULE_MODE=enforce 常态下 cron 也会自动拉）。
3. **misban-watch D3 政策归档两层**：①死站归档 `policy-deadhost`——DEAD_HOSTS
   （liuyao/snagme）block 非官方段自报 UA = 11-19「死站只放 verified 爬虫」政策执行，
   PerplexityBot/SERanking/CrolBot 换 IP 重报噪音归档（官方段被死站拦仍实锤告警，
   ::f4/fa 判例同型不放松）；②vendor-ASN 真值 `policy-fakeua`——自报 UA 对照
   VENDOR_ASN_TRUTH（OpenAI 全 Azure 8075、Amazonbot/Perplexity 全 AWS 16509/14618、
   Meta 32934、Ahrefs 140577/16276、DDG 8075，10-25 审计实据），事件 ASN 对不上=
   伪装假身份归档（11-23 GPTBot×2/Amazonbot/Meta 四假 UA 同分钟同页集群此后自动归档），
   对得上或缺 ASN=fail-open 仍 ⚠️ 待人工复核。EVENTS_QUERY 补 `clientAsn` 字段
   （Free 版实测可用，字符串型），D3 告警文案带 ASN。
   部署：commit push → r4s git pull → cp 两脚本到 /mnt/mmc1-4/System/Scripts/ →
   单次 enforce 拉回 + misban-watch 单跑验证。测试 187 绿（+12）。

### 2026-11-23 六（11-22 复查后官方段告警三连的收口：geo ASN 豁免 + dc 死站豁免镜像 + misban-watch lt 翻页/冷却）
### 2026-11-23 六（11-22 复查后官方段告警三连的收口：geo ASN 豁免 + dc 死站豁免镜像 + misban-watch lt 翻页/冷却）
11-22 复查部署（f5b09c3）之后 30h 内又收 6 条误封告警（4 独立事件），全查实为复查未覆盖的残留缺口，三处修复：

1. **Storebot geo-crawl geo 豁免**：34.155.98.39（AS396982 GCP，PTR geo-crawl-34-155-98-39.geo.googlebot.com 正反确认，UA 与 Google 文档逐字一致 Chrome/147 Storebot-Google/1.0）在 noda.co.nz/cdn-cgi/rum 被 geo-challenge managed_challenge 403（rule b62507ea，2026-11-22T19:26:12Z）。cf.client.bot 验不出 Storebot（与 11-07 prefetch proxy 同型），静态三段追不上 geo-crawl 新基建（googlebot.json 已收录数十个 34.x /28）。canonical 表达式补 `ip.geoip.asnum ne 15169 and ip.geoip.asnum ne 396982`（Cymru 实测 geo-crawl=396982 非 15169，两 ASN 都要豁免；dc 大云分支本就含 396982 且带自报 UA 豁免，层级保护不破）。实际伤害评估：源站 7 天 Storebot 38 访全走旧豁免段 66.249.83.x（内容页/graphql/图片全 200），仅 1 条 beacon 撞墙，Shopping 收录主链路无损——修的是结构性缺口非现症。
2. **死站分支豁免镜像 EXTRA 三段**：2001:4860:7:80b::f4/fa（IPv6 Read Aloud 族，geo 豁免同款段）在 snagme /en/wiki/* 被 dc 死站分支 block（rule 3f9673bd，11-22 03:25/03:38Z）——f0bc802 豁免集只补了 IPv4 /19 漏了 209.85.128.0/17 与 2001:4860:7::/48，违反 11-19「衰减期官方爬虫=合法流量」判据。`build_dc_expression` 的 ip_ex 由 `["66.249.64.0/19"]` 换成 EXTRA_CRAWLER_RANGES 三段镜像（abuse/cloud/dead-hosts 三分支同源，单测断言补齐）。
3. **misban-watch 可靠性收口**：① fetch_events 的 geq 含头翻页在 CF Free 虚增读数下原地重复拉行烧尽 EVENT_MAX 漏报（11-08 判例机制本轮实证：SERanking 46.4.28.29 四次 snagme robots.txt block 只报 2 条，17:45Z/20:21Z 两条被挤出截断线）——改 datetime_lt 排他翻页 + (datetime,ip,path,action,source) 行级去重，页数上限 200 兜底；② 告警按 cool_key 冷却降噪：官方段实锤同 ip+action+source 1h 只发首条（::f4/fa 13min 两条只发 1 条）、D3 自报 UA 同 ip+source 24h（SERanking 30min 重试 robots.txt 连轰），jsonl 全量记账带 suppressed 标记不丢审计，冷却过期再触发附静默计数。
   判定口径：DuckAssistBot（20.253.114.51，官方 duckduckbot.json 段 + Azure AS8075）维持 geo 挑战——10-17 AI bot 全 Block 裁定优先于「官方清单=欢迎」教义（DuckAssistBot=Duck.ai 助手 bot）；Azure ASN 不可整段豁免，UA 豁免选项留观。11-20 的 202.8.41.72（Ahrefs Site Audit 渲染器）已由 11-22 sweep_exempt_bans 清退，不属本批。
   **留观收口（同日晚）**：20.80.135.7（RDNS usw-1.crawl.duckduckgo.com，官方段+UA DuckAssistBot/1.2，sw.js）第 4 次触发「误封实锤」——出口池 486 IP 轮换、1h 冷却按 ip 维度压不住换 IP 重发。落定：维持拦截不变，misban-watch `classify_event` 加政策豁口（官方段+DuckAssistBot UA+managed_challenge → `policy-challenge` 归档不告警；action=block 仍告警兜底真异常；搜索爬虫 DuckDuckBot 是 CF verified bot 不受影响）。测试 30 绿（+3）。
   **同日晚用户拍板放行**：推翻 10-17 裁定在 DuckAssistBot 上的适用面——它是 Duck.ai 用户引用的服务端执行器（不做训练采集），与 UA 规则豁免 ChatGPT-User 等五家「GEO 引用漏斗」同构（GA 实证 chatgpt.com/ai-assistant 互动率 73% 全站最高）；managed_challenge 软面伪造 UA 仅获真人同等浏览能力，洪水/枚举有源站四闸兜底。GEO_CLAUSE web 分支加 `not http.user_agent contains "DuckAssistBot"`（admin 分支不豁；DuckDuckBot verified 本就放行），misban-watch 豁口转兜底（表达式漂移回旧版时压告警）。geo canonical 更新后 enforce 单次拉回，misban-watch 同 commit 部署。测试 175 绿。
   部署：commit push → r4s git pull → `GEO_RULE_MODE=enforce python3 deploy/ip-ban.py` 单次手动拉回（geo canonical 新表达式 + dc 死站分支新豁免一次对账），observe 守护恢复常态。

### 2026-11-17 五（#20 规则清单前缀守护 step_rule_guard：缺失/重复 TG 告警）
前缀漂移后果不对称（blacklist/dc 漂移→apply_* 新建第二条→Free 版 6/5 PUT 每轮失败；
UA-block 漂移→排尾落 geo 之后→headless UA 从 403 静默降级挑战），文档防不了手滑。
ip-ban.py 每轮 zone 对账时按分 zone 期望集校验 live 规则清单（blacklist/dc/UA 两 zone
都应在；geo/hotlink 仅 noda.co.nz，单一真值源 RULE_ORDER）：缺失/同前缀重复即 TG 告警，
文案带 zone+前缀+现场全部规则 description 清单；state `rule_guard` 指纹去重（同漂移只报
一次，变化才再报，解除报恢复）。2026-11-17 live 实弹 drill：两 zone 期望集全在位零误报。

### 2026-11-17 四（#19 geo-challenge 收编 apply_geo_rule：observe 优先零回写）
geo-challenge 收编进 ip-ban.py 自愈（此前唯一手工维护规则，已连产 11-07 顺序缺口 /
11-17 www 盲区两次事故，文档快照防不了漂移）。canonical 表达式+description+ref+action
**逐字符取自当日 CF live**（rule `b62507ea2ec243098ea2ce8eaac599e5` / ref
`geo-admin-challenge`），脚本化比对留档（获取命令，全程只读 GET）：
`ssh r4s "cat /etc/noda/ip-ban.env"` 取 DOPPLER_SERVICE_TOKEN → GET Doppler REST
`/v3/configs/config/secret?project=noda&config=prd&name=CF_BAN_API_TOKEN` → GET
`zones?name=noda.co.nz` → GET `zones/{id}/rulesets/phases/http_request_firewall_custom/entrypoint`。
模式开关 `GEO_RULE_MODE`（env 文件/env var，默认 `observe`）：observe 每轮 GET 比对，
漂移/缺失只记日志+TG 告警（文案含前后全文与首个差异定位，state 指纹去重防 5 分钟刷屏）；
enforce 漂移拉回+删除重建（继承 hotlink 自愈），跑一周零误报后才准切。仅 noda zone
（`GEO_ZONES`，复用 `HOTLINK_ZONES` 模式），shuotong.wang 不受影响。健康判定只比
expression/action/enabled，description 后缀不算漂移（desc 由 live 起步）。零写承诺的
边界：仅覆盖 expression/action/enabled 漂移与整条缺失——description **前缀**漂移不在
承诺内，该规则归「未知」落入既有 `sort_rules_canonical` 顺序收敛（排尾重排触发 PUT），
检测告警归 #20 前缀守护。
description 逐字符原文（2026-11-17 live，独立留档供比对，= 代码常量 `GEO_DESC`）：
`geo-challenge merged 2026-11-07 (www added 2026-11-17): admin non-NZ + web non-NZ/AU apex+www`

### 2026-11-04 三（iOS 微信 webview 全量误拦 11 天：UA 规则 v3 豁免修复）
用户在微信内打开 noda.co.nz 见 CF「Sorry, you have been blocked」403 页报障。取证：r4s 用
CF_REPORT_API_TOKEN 拉 firewallEventsAdaptive 48h，锁定 02:53:35Z One NZ 移动 IPv6
（2407:7000:b051:ed00::/64）UA=iPhone MicroMessenger 在 /zh/recipes 被 firewallCustom block；
对照全规则表达式，命中「AppleWebKit 无 Safari/」截断伪装条款——iOS 微信 webview UA 以
`Mobile/15E148 MicroMessenger/…` 结尾天生无 `Safari/`，**v1 上线（10-24）起全部 iOS 微信访客
持续被 block**；站主出口 IP（47.72.103.104）在豁免名单内，本机 curl 复测一直 200，故 11 天无人
察觉。修复：该子句加 `and not http.user_agent contains "MicroMessenger"`，双 zone entrypoint
整体 PUT（照 ip-ban.py 同款路由；单规则 PUT 端点对该 token 报 10405 Method not allowed），
noda v103→v104 / shuotong v44→v45，读回验证通过、其余规则原样透传。爬虫面评估见 UA 规则 v3 节
（四层防线不减弱）。教训：**改边缘拦截规则后必须用非豁免 IP 真机回归**（微信真机/移动网络），
仅本机 curl 通过是豁免 IP 假象；「拦截类规则上线看事件流而不是只看拦截量」（440 blocks/48h 全是
爬虫命中、假绿，缺真人误伤核对）。

### 2026-10-25 二（D1 事件流点亮：token 配置 + GraphQL UA 字段判例）
CF_REPORT_API_TOKEN 已配置（token 名 `cf-report-misban-watch`，Zone.Zone Read +
Zone.Analytics Read，All zones，永不过期，r4s /etc/noda/ip-ban.env）。首次真跑暴露
两个判例：
- **firewallEventsAdaptive 的 UA 字段名 = `userAgent`**——`clientRequestUserAgent`
  不存在（那是 httpRequestsAdaptiveGroups 的命名）；Free 版内省被封，且 schema
  校验**一次只报一个 unknown field**，逐字段试出来。D1 当时是无 token 盲写，首跑
  才暴露。
- token 首版从面板截图人工转抄错字符 → API 9109 Invalid access token；**Roll**
  功能重发密钥（权限保留）+ 从页面 DOM 直提不再转抄。secrets 永不经截图/人手转写。
24h 回看验证：两 zone 事件正常入库（block/managed_challenge/link_maze），官方爬虫
段命中 = 0，与 D2 心跳结论互证（bing 无误封）。

### 2026-10-25（misban-watch 首报即误报：容器重建截断，已修复）
bing 心跳告警「源站 48 小时未见官方段请求」查实为**误报**：当日 13:30 class-410
部署重建 noda-static-prod，access.log→/dev/stdout 随容器归零，13:40 轮的 48h 扫描窗
实际只剩 10 分钟数据，`last_seen is None` 分支绕过 bing 72h 阈值直接告警
（消息里的「48 小时」是窗口常量，不是观测值；bing 真实静默 ≤48h，封禁表 7 条全是
攻击封禁、UA 规则豁免 bingbot、google 心跳正常，无任何误封证据）。
修复三件套（misban-watch.py，单测 21 个全绿）：
① `canary_quiet_hours`——None 态静默按「日志实际覆盖时长」封顶，短观测窗不再虚报；
② `canary_last` 高水位入 watch-state——容器重建不丢最后到访，跨截断持续累计静默；
③ 扫描窗 48h→80h（≥ bing 阈值，零到访态也能够到 72h 判定线）。
**判例：部署重建容器 = docker logs 归零**。凡基于 docker logs 的观测（misban 心跳、
ip-ban 速率窗）都要有「覆盖时长」意识；这类哨兵的告警文案必须带真实观测时长+阈值。

### 2026-10-26（misban-watch 误封哨兵 + admin 安全报表上线）
用户需求：报表上 admin 随时看 + 主动消息 + 误封自动发现（「不要等 Google 发邮件」）。
- **报表**：已内嵌 admin 应用 UI（noda-apps admin/web `/security` 页，direct-fetch 同源 JSON）；数据端点=nginx admin 块 `/security-report/` 静态 location（**前缀不可用 /security——会遮蔽应用路由，2026-10-26 判例**），
  alias ops-logs 卷 `security-report/`，misban-watch cron */10 每轮回写 page.html+
  report.json；保护层=CF admin non-NZ challenge + robots.txt 全站 Disallow；
  无应用鉴权，数据敏感度=防御姿态摘要，v2 可迁 BFF Keycloak 后面）。
- **D1 事件流检测**（2026-10-25 已启用：`CF_REPORT_API_TOKEN` 在 r4s
  /etc/noda/ip-ban.env，Zone.Zone Read + Zone.Analytics Read，All zones）：
  `firewallEventsAdaptive` 双 zone 增量
  → 官方爬虫段 IP（与 ip-ban 白名单同源）被封/被挑战 = 实锤误封，TG 即时告警，
  同事件去重。admin./auth./comments./api./health. 后台 host 被挑战不计（robots
  Disallow 全站，守规矩爬虫本就不该来）。
- **D2 源站心跳**（零权限已活）：Googlebot 源站 36h、Bingbot 72h 无官方段请求
  即 TG（反向哨兵：心跳在=Google/Bing 能进的持续证明），恢复自动解除。
- 事件 schema 判例：数据集真名 `firewallEventsAdaptive`/`firewallEventsAdaptiveGroups`
  （`firewallAdaptiveEvents`/`firewallAdaptiveGroups` 不存在）；事件级**无 clientASN
  字段**（schema 校验先于 authz 报错，两个错误别混淆）；GraphQL 内省 Viewer/Zone
  类型被封（__type 返回 null），字段靠别名探测。
- 部署：deploy/misban-watch.py + security-report.html → r4s /mnt/mmc1-4/System/Scripts/；
  crontab-r4s-host + hb 心跳；nginx default.conf admin 块加 `/security/` location
  （reload 验证 200）。单测 16 个（分类/心跳/去重/报表组装）。

### 2026-10-25（ALLOW_CIDRS 撤成员：150.249.214.0/24 回归正常闸门）
用户裁定「不能走白名单，该怎么封怎么封」：日本 So-net 家宽段（AS2527，10-23 误封
判例入列 ALLOW_CIDRS）撤出硬白名单——白名单=该段永久免疫，真被滥用反而无手段；
10-25 枚举闸 OR→AND 修复已关死当年纯 paths 误触发通道，家宽共享出口回归正常闸门
管辖，误封风险由 AND 结构承担。dc 规则 ip_ex 现仅 `66.249.64.0/19 + 站主 IP`；
机制空置保留。双 zone 读回验证：表达式无 150.249，unsynced 空。

### 2026-10-25 深夜二（黑名单精简：30→7 段，dc 名单 18→19）
用户裁定：已有机房 ASN 全量挑战，黑名单可精简。30 段逐一解析 ASN：
- **移除 23 段**（22 段 ASN 已在 dc 挑战名单：GCP 396982×16 / AWS×4 / Alibaba 国际
  AS45102×1 / Datacamp AS212238×1 + 185.177.72.69——其 ASN 211590 Bucklog 本轮
  按判例补进 dc 名单）。机器人过不了挑战→到不了源站→黑名单 block 完全重复；
  即便真人在 VPS 上点过挑战回访，洪水/攻击/UA/限速四闸仍会自动重封，自愈闭环。
- **保留 7 段**（无其他防线覆盖）：205.169.39.0/24（AS3356 Level3/Lumen 主干传输，
  **绝不可整段挑战**——承载真实用户，只能 /24 精封）、45.88.217.88（AS206092）、
  176.65.132.251（AS197170）、47.102.184.31（AS37963 阿里中国云——CN 规则在 noda
  覆盖但 shuotong 无 CN 规则，保留）、169.40.142.177（AS215599）、93.123.109.107
  （AS48090）、143.244.57.86（AS60068 手动 wp-probe）。全部自然到期自清。
- 教训：黑名单是历史自动封禁的堆积面，dc 名单每扩一家 ASN 就应回头清一次
  被覆盖的存量段；state.bans 与 CF 必须同删（unsynced 强制下轮 PUT）。

### 2026-10-25 深夜（第三轮 review：运行态+证据复盘）
1. **persist 判据反向失效修复（关键）**：实测爬虫家族昨天拉满 `_next/static×89
   +geo.json×3`（JS 执行≠真人）——原判据把 BROWSER_SIGNAL_RE（含 _next）当真人
   否决信号，目标家族会被反向豁免，永不进名单；而真实老用户资产全走 CF/浏览器
   缓存（源站 1-3 条/天、零信号）反而会被累积误伤——方向完全反了。重构：
   否决信号改 PERSIST_VETO_RE 只认 PWA 生命周期端点（sw.js/manifest/offline，
   家族实测零触碰）；PERSIST_MIN_REQS 8→40（真人日访源站 1-3 条 14 天最多 ~40，
   家族每天整页冷加载 45+ 条 4 天即 180）。
2. **平台链接预览抓取器豁免（原则①）**：persist 档案实测混入 Meta 2a03:2880::/32
   段 facebookexternalhit（UA 无 bot 字样被归 human）——4 天后将误挑战 FB/WhatsApp
   分享预览。SELFID_MARKERS 补 externalhit/meta-externalagent/whatsapp/telegram/
   skypeuripreview（Twitterbot/Slackbot/Discordbot/LinkedInBot 带 bot 已覆盖）。
3. 家族指纹留档：UA=Chrome/125.0.0.0（2024 年中版本；真实现网 145/142）——
   暂不做 UA 版本拦截（误伤真实老旧浏览器），CHROME_VER_RE<100 门槛维持。
4. 尺寸回归测试：dc 表达式在 MAX_PERSIST_LIST=48×最长压缩 /64（24 字符）下
   =2752 字符 < 4095-200 余量。
5. **盘点补遗：noda zone 另有一条 http_ratelimit 阶段规则**（此前文档漏记）：
   `content-nav-burst-guard`：150 req/10s block，`not cf.client.bot`，覆盖
   //zh//en//item//city//category//login HTML 路径（2026-10-24 #37 放宽，
   ip-ban 源站闸兜底）。与全规则体系无豁免冲突（150/10s 远超任何礼貌爬虫速率）。
6. 其余清查全净：两 zone 无其他规则阶段内容（cache_settings=default 无规则）、
   遗留 firewall access_rules/lockdowns/ua_rules 全 0；state unsynced=[]、
   verify 空、黑名单 30 段、tracks 141/500、persist 20 条全 days=1。
   第三轮未再发现新问题，review 收敛。

### 2026-10-25 晚（全量规则 review 轮，review 至无新问题）
逐条复审两 zone 全部表达式 + 黑名单 30 段理由 + ip-ban.py 各判定闸，修复 5 处：
1. **persist 名单并入 dc 规则**（严重）：Free 版自定义规则上限 5 条，实测第 6 条
   PUT 报 50001 "exceeded the maximum number of rules: 6 out of 5"——独立
   persistent-visitor-challenge 规则建不出来，首名单出现时将永远同步失败。
   现 OR 进 dc 规则表达式（同 managed_challenge 语义），MAX_PERSIST_LIST=48
   （2026-11-19 HK 机房批 216 ASN 后从 80 重平衡）保护单规则 4095 字符表达式上限。
2. **/24 枚举闸 OR→AND**（误封通道）：原 `低资源 OR botua≥50% OR paths≥15`
   允许纯 paths 单独触发——Google Mediapartners 段（assets 76%/paths 35）与
   2026-10-21 日本家宽共享出口正是此通道误封。改 `(低资源 OR botua) AND paths≥15`
   纯函数 decide_enum24 + 6 测试。存量 205.169.39.0/24 复核=Palo Alto Networks
   扫描段（hosting）保留；47.79.13.0/24=Alibaba SG 保留。
3. **CN 规则补 cf.client.bot 豁免**：原 `ip.geoip.country eq "CN"` 裸表达式会
   挑战 Baiduspider 等 CF 验证爬虫（违反原则①）。现 `(CN) and not cf.client.bot`。
   Sogou/Bytespider 等无验证标记 CN 爬虫仍按 CN 政策挑战（Bytespider 处置仍留用户裁定）。
4. **UA 规则空 UA 条款补豁免**（两 zone）：原首条款 `(ua eq "")` 无条件 block，
   不吃站主 IP 与 cf.client.bot 豁免。现 `((ua eq "") and not cf.client.bot
   and ip.src ne 47.72.103.104) or …`。
5. **假 bingbot 归类修正**：classify 只点名假 googlebot，bingbot 伪装 UA 会经
   SELFID "bot" 字样溜成 skip（不计入速率统计）。现 googlebot/bingbot 伪装均归 bot。
黑名单 30 段逐段复核：22 攻击路径 + 6 洪水 + 2 enum + 1 手动 wp-probe，全部有实据。
无 RSS feed（/feed 等全 404）→ RSS 阅读器 UA 无误封面。admin.noda.co.nz DNS 在位。
第二遍全文复审未再发现新问题，review 收敛。

### 2026-10-25（下午：坚持不懈来访者挑战网，用户三原则）
用户定三原则：①不误封 SEO/GEO/守规矩爬虫 ②不误封正常用户 ③机器访问/机房攻击/
天天坚持来的访客皆可疑。新增 ip-ban.py 第 6 条自动规则 **persistent-visitor-challenge**：
- 档案只收 classify=human 的源站流量（官方爬虫段/自报家门 UA/白名单 skip 从不入档）；
  键=v4 /32、v6 /64（家宽 v6 后缀逐日轮换追得上）
- 判定=14 天窗口 ≥4 个不同到访日 + 累计 ≥8 请求 + 全程零浏览器生命周期信号
  （sw.js/manifest/_next chunk/geo.json 一个不拉）+ 零 304（真浏览器缓存校验必回源，
  无头族每天全新上下文永不发 If-None-Match）；signals/304 任一非零=真人铁证永不挑战
- action=managed_challenge（真人一键可过）；cf.client.bot+站主 IP 表达式双豁免；
  名单空=规则不创建/自动 disable；进名单 TG 通报
- 背景：Mac-UA 深链低慢速爬虫家族每天换代理出口（已挑战其已知 ASN 212238/46635/62874），
  此网收口「下一次换到未知 ASN/家宽出口」的场景；同日上午核实 07:30 美国 IP=AS14618
  AWS 敲门，全部被 dc 规则边缘挑战、零源站命中——面板里的美国事件=拦截成功记录非漏防

### 2026-10-25（次日全天复查判例）
- **误封 Google /24 已回滚**：10-24 23:35 ip-ban 的 24h-enum 闸把 209.85.238.0/24 拉黑 7 天——
  实为 Mediapartners-Google（AdSense 官方爬虫，AS15169），不在 googlebot.json、UA 无 bot 字样，
  classify 归 human（与 10-23 误封 66.249.73.0/24 同型）。处置=state 摘除+CF 黑名单同步清两 zone；
  判据修复=EXTRA_CRAWLER_RANGES 补 209.85.128.0/17 + SELFID_MARKERS 补 Google 特种爬虫 UA
  （mediapartners-google/apis-google/feedfetcher/google-read-aloud/googleother/google-safety/
  google-inspectiontool），apply_safety 现会 veto 该段提案，tests 53 绿。
- 机房 ASN 规则 15→18：补 AS212238（Datacamp/CDN77，单日 browser-burst 豁免×2 + Mac-UA 低慢速
  爬虫出口共 5 次现身）、AS46635（AviationAI 代理出口）、AS62874（Web2Objects 代理出口）。
- 边缘实测（Security Events, last 24h, Country=US）：美国命中事件全部=dc 规则 Managed Challenge
  （AWS 出口 34.x/44.x/3.232.x/98.84.x/100.5x），无一漏到源站的恶意美国 IP；Singapore 47.79.x
  script UA 被 UA 规则 Block；AI Labyrinth 正常喂爬虫。

### 2026-10-24
- 机房 ASN 规则补 AS36352（ColoCrossing，Java 爬虫实证）→ noda-infra `5260c88`。
- 内置层实测快照：AI Labyrinth=开（工作正常）；Bot Fight Mode=关
  （**勿开**：免费版无 IP 豁免，会拦站主自有 HeadlessChrome 测试栈）；AI bot policies 4 条配置。

### 2026-10-25（DC_ACTION managed_challenge → block，用户裁定）
起因：GA「今天 2 条美国数据」复核=800x600 家族（9.151.196.78/AS46635 + 172.252.155.132/AS212238，
都能过 managed_challenge）。用户裁定：机房 IP 直接 ban、UA 拦截路线不做（易伪造）。
前提实证：
- 家族 12h 内 9 个出口**全部**落在已列 19 个机房 ASN（AS212238×7——含伪装成 BR/TR/IT ISP 的
  注册段 201.24.178.0/23、189.104.106.0/23、189.81.226.0/23；AS62874/AS46635 各 1）。
- 12h 日志 234 个浏览器 UA 的 IP 落在 19 ASN 上=**0**（机房零真人，block 误伤面空）。
- GEO/SEO 爬虫实测全靠豁免存活（豁免原样保留）：GPTBot/ChatGPT-User/OAI-SearchBot 全 Azure
  (AS8075，OpenAI 跑 Azure)；Amazonbot/PerplexityBot 全 AWS；AhrefsBot 主力 OVH(AS16276)+
  自有 AS140577；Bravebot Hetzner。cf.client.bot 覆盖 Googlebot(GCP)/Bingbot(Azure)。
- UA 豁免的伪造面今天已存在（豁免本就跳过挑战），block 不扩大暴露；家族实测素浏览器 UA。
残余代价：云 VPN 真人从一键可过变 403（用户原则 3 接受）。persist 名单继承 block
（PERSIST_ACTION 常量删除）。API 读回双 zone action=block、四层豁免完整。noda-infra commit 见 git。

### 2026-10-25 第二步（ABUSE/CLOUD 拆分，用户裁定「攻击者伪造 UA 是否能漏进来」后）
漏洞：UA 加 "bot" 字样可绕过 dc block + UA 规则豁免 + 源站全部六道闸（classify skip）。
拆分：ABUSE_ASNS 6 个（18779/36352/212238/46635/62874/211590）**撤 UA 豁免**——伪造
bot UA 也 403；CLOUD_ASNS 13 个保留 UA 豁免（GEO/SEO 爬虫实证全在此）。仍是同一条规则。
安全依据（研究结论）：①OpenAI/Perplexity 官方 IP 清单 260 段 0 命中滥用 ASN（全 Azure/
AWS）；②12h 普查滥用 ASN 零欢迎爬虫零真人；③7 天动作日志滥用 ASN 段唯一痕迹=家族；
④cf.client.bot/官方段/站主豁免两分支都保留。家族 12h 内 9 出口 100% 在滥用 6 ASN。
监控盲区：若未来有欢迎爬虫迁到滥用 ASN 会被 403 且源站看不到——月度抽查 CF Security
Events 滥用 ASN 的 block 事件 UA 列。残余不可关死：搬大云+伪造 bot UA+低速率=与真 SEO
爬虫不可区分。73 测试绿，API 读回双 zone 两分支生效（滥用分支零 UA 豁免验证过）。

### 2026-10-26（dc 名单 17+13：GA「美国 Direct」溯源定案 + 小运营商全禁用户令）
- 溯源链：GA 当日 6 用户 = 4 US Direct（headless 全 JS 层）+ HK/UK organic（真人，
  源站 PWA 三件套坐实）。按「JS 资产>0 + HTML 1-2 页 + 无外链 referer」从源站日志
  筛 12 候选 → Team Cymru BGP 定 ASN。GA 4×3=12 事件与 4 IP 各 1 页完美对账。
- **判例：whois OrgName 不可信（陈旧注册数据）**——195.40.x 注册名 Code200 实为
  FDCservers 宣告、189.104.x netname "US_TX_internet" 实为 M247（LT 注册 RO 宣告）、
  152.163.x 误标 RIPE 实为 LeaseWeb-SFO；定 ASN 一律 Cymru BGP。
- 用户令（10-26）：小运营商完全不允许（ABUSE=block 无 UA 豁免）；大云有 bot 的可进
  （CLOUD=block+UA 自报家门豁免）——与 10-25 拆分同构，落实为名单扩容。
- 新入 ABUSE 11 家（当日实证 8 + 立案候选 3）：M247 9009 / Latitude.sh 262287 /
  Ace 11798 / HostRoyale 203020 / Host Universal 136557 / FDCservers 30058 /
  LeaseWeb 7203+60781 / Contabo 51167 / GCore 199524 / CDN77 二号牌 60068。
- 不动：Charter 11426（家宽，206.232.103.197 出口老 Edge iPhone 存真人可能）、
  Starlink 14593、Dimension Data 20011、Lumen 骨干 3561、Google 15169。
- 模式判例：家族按「不在册托管商」轮换租出口（Bucklog 10-24 → M247/Latitude/Ace
  10-26），名单扩张只是抬对方换租成本；主力防线=PWA 三件套判据/速率闸/persist 档案。
- GA 新口径：用户数=headless+真人混合体（对方一直 headless 执行 JS），真人下限=
  源站 PWA 三件套会话数（当日≈10）；「GA 某天无某国」无信号价值。
- 部署：双 zone 读回 dc 规则 30 ASNs block、新 11 家命中 11/11、unsynced 空、
  表达式 850 字符；94 测试绿（17+13 分区锁 + 11 家回归锁）。

### 2026-11-07（geo-challenge merged 上线 + 首例边缘误封：官方 Google 段豁免补齐）

- **geo-challenge merged 上线（当日早）**：admin non-NZ 挑战 + web 非 NZ/AU 挑战
  两分支合并为单规则 `b62507ea2ec243098ea2ce8eaac599e5`（managed_challenge，7 天
  观察期），替换原 CN 单国规则；表达式
  `(http.host eq "admin.noda.co.nz" and ip.geoip.country ne "NZ") or ((not cf.client.bot) and (http.host eq "noda.co.nz") and (not ip.geoip.country in {"NZ" "AU"}))`。
- **首例边缘误封（misban-watch D1 当日即报，口号兑现）**：66.249.82.98
  （66.249.64.0/19，PTR google-proxy-…google.com，UA=Chrome Privacy Preserving
  Prefetch Proxy，抓 /.well-known/traffic-advice——该服务标准行为）与
  2001:4860:7:510::fd（2001:4860:7::/48 Read Aloud 文档段，全引擎 Chrome/156 UA，
  打 /zh-TW item 页）双双 geo=TW 被该规则 managed_challenge（无人值守服务解不了
  挑战=403）。WHOIS 双双 GOOGLE LLC；firewallEventsAdaptive 定罪 ruleId=b62507ea
  同秒双杀。
  **根因**：边缘新规则只带 cf.client.bot 豁免——这两族官方流量 UA 无 bot 字样，
  CF 不认 cf.client.bot；而源站 ip-ban.py 白名单早有 IP 真值豁免
  （EXTRA_CRAWLER_RANGES）。边缘与源站豁免不对齐=上线缺口。
  **修复**：web 分支插 `not ip.src in {66.249.64.0/19 209.85.128.0/17 2001:4860:7::/48}`
  （三段=EXTRA_CRAWLER_RANGES 全量：prefetch/AdSense-Mediapartners/Read Aloud；
  AS15169 本就不在 dc 名单，UA 规则对两类 UA 均不命中，读回 version 135）。
  admin 分支不动（官方爬虫本不该来后台，挑战正确）。
- **判例**：CF verified-bot 位（cf.client.bot）覆盖不了「官方段+无 bot UA」族
  （Prefetch Proxy/Read Aloud/GoogleOther 类）——凡新上边缘拦截/挑战规则，豁免
  条件必须从源站白名单整体移植（cf.client.bot **加** EXTRA_CRAWLER_RANGES IP 段），
  不能只抄一半。
- **顺手修**：r4s crontab misban-watch 条目 10-26 追加时失手插了两处（52 行残缺块
  混进 hermes 看门狗注释中间 + 149 行完整块），同分钟双跑 dedup 竞态 → 每个 IP
  告警发两遍；删残缺块，恢复单跑（misban 脚本行 2→1，hermes 行完好）。
- 观察项：7 天观察期口径不变——geo 挑战量应逐日衰减；D1 对官方段零新命中即豁免
  生效实证（Traffic-advice 会被周期性重抓，当晚即可见）。

## 核验命令（r4s 上跑）
```bash
python3 - <<'PYEOF'
import sys, importlib.util, urllib.request, json
spec = importlib.util.spec_from_file_location("ipb", "/mnt/mmc1-4/System/Scripts/ip-ban.py")
m = importlib.util.module_from_spec(spec); sys.modules["ipb"]=m; spec.loader.exec_module(m)
cf = m.load_cf_token()
def api(url):
    req = urllib.request.Request(url, headers={"Authorization": "Bearer %s" % cf})
    return json.load(urllib.request.urlopen(req, timeout=30))
for z in m.ZONES:
    zid = api("https://api.cloudflare.com/client/v4/zones?name=" + z)["result"][0]["id"]
    for r in m.get_rules(cf, zid):
        print(z, "|", r.get("description", "")[:80], "|", r.get("action"), "| enabled:", r.get("enabled"))
PYEOF
# sw.js 缓存口径（#27）：期望 cache-control: no-cache 且 cf-cache-status: DYNAMIC
curl -sI https://noda.co.nz/sw.js | grep -iE 'cache-control|cf-cache-status'
# cache 阶段规则盘点（CF_CACHE_API_TOKEN 就绪后；token 缺权时走面板核对）
python3 /mnt/mmc1-4/System/Scripts/cf-swjs-cache-rule.py verify
```
