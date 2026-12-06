#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
misban-watch.py — 误封哨兵 + admin 安全报表（2026-10-26 用户需求：报表上 admin 站
随时看 + 主动消息 + 误封自动发现「不要等 Google 发邮件」）

三个检测器（互补，一个断另一个仍活）：
- D1 事件流（需 CF_REPORT_API_TOKEN 带 Zone→Analytics→Read；CF_BAN_API_TOKEN/
  CF_API_TOKEN 均无此权限 2026-10-26 实测）：CF GraphQL firewallEventsAdaptive
  双 zone 增量拉封禁/挑战事件 → 命中官方爬虫段（googlebot.json/bingbot.json/
  66.249.64.0/19/209.85.128.0/17，IP 真值优先不看 UA）= 实锤误封 → TG 即报。
  host 过滤：admin./auth./comments./api./health. 等后台 host 被挑战是正确行为
  （robots.txt 全站 Disallow，守规矩爬虫本就不该来），不计误封。
- D2 源站心跳（零新权限，token 到位前唯一活着的哨兵）：索引中的站点必然有官方
  爬虫 IP 定期打源站；源站日志里 Googlebot 连续 GOOGLE_SILENCE_H 小时无踪 = 疑似
  边缘误封（含 GSC 之外的静默 403），TG 即报；恢复自动解除。反向价值：心跳在 =
  「Google 能进」的持续证明。
- D3 自报 UA 被 block（2026-11-22 HubSpot 判例）：官方清单之外的守规矩爬虫
  （自报 UA）被 firewallCustom block = 疑似误封（ABUSE ASN 无 UA 豁免/hotlink
  规则/blacklist 残留），⚠️告警待人工复核 ASN 归属。challenge（geo 裁定面）与
  fake UA（伪装本该拦）不报。
- D3 政策归档两层（2026-11-28 判例三修三）：①死站归档——DEAD_HOSTS（liuyao/
  snagme）block 非官方段自报 UA = 死站只放 verified 爬虫的政策执行（11-19
  判据），PerplexityBot/SERanking 换 IP 重报的噪音归档；②vendor-ASN 真值
  核验——自报 UA 对照 VENDOR_ASN_TRUTH（10-25 审计实据：OpenAI 全 Azure
  AS8075、Amazonbot/Perplexity 全 AWS、Meta 32934、Ahrefs 140577/16276、
  DDG 8075），ASN 对不上=伪装假身份归档（11-23 GPTBot 四假 UA 同分钟同页
  集群自动归档），ASN 对得上或缺 ASN=仍 ⚠️ 待人工复核（fail-open，证据足才
  归档）。官方段被 block 照旧实锤告警（D1 不变；UA 规则 AHREFS 段豁免同步
  上线，2026-11-28 Ahrefs HeadlessChrome 判例，ip-ban.py UA_CLAUSE/GEO_CLAUSE）。
  ③滥用 ASN 分支归档（2026-12-06 判例，补齐 11-28 一周复查点名的第三类）——
  dc 规则（ref/description 命中 DC_MARKER）∧ ASN ∈ ABUSE_ASNS = 10-25 用户裁定
  「滥用 ASN 撤 UA 豁免，伪造 bot 字样也 403」的政策执行非误封 → policy-abuse-
  asn 归档不告警；ASN 归属入列时已人工审过，逐 IP 提请复核属空转（判例：
  anonymous "crawler" UA 逐请求换 IP 打 /images/attractions/*.webp，按 ip 冷却
  压不住，事件数=告警数）。EVENTS_QUERY 补 ref/description 取规则身份；非 dc
  规则/大云分支/persist 名单/缺字段 fail-open 仍告警。
- 可靠性收口（2026-11-23 判例）：CF Free 虚增读数下原 datetime_geq 含头翻页
  会原地重复拉同一批行烧尽 EVENT_MAX 漏报（SERanking 4 事件只报 2，11-08 判例
  机制本轮实证）——fetch_events 改 datetime_lt 排他翻页 + 行级去重；D1/D3 告警
  按 cool_key 冷却（官方段 1h、D3 24h：SERanking 30min 重试 robots.txt 连轰，
  ::f4/fa 13min 两条实锤只发首条），jsonl 全量记账不丢审计。
- 政策豁口（2026-11-23 DuckAssistBot 判例）：官方段+DuckAssistBot UA+managed_challenge
  = 10-17 AI bot 全 Block 裁定面的政策执行非误封 → policy-challenge 归档不告警
  （486 个 Azure 出口轮换不再轮番触发「误封实锤」；action=block 仍告警兜底）。
  2026-10-25 判例：部署重建容器会截断 docker logs（access.log→stdout，随容器归零），
  48h 扫描窗瞬间只剩几分钟数据，「窗口内零到访」被误报成「48 小时未见」——修复
  三件套：① None 态静默按「日志实际覆盖时长」封顶；② canary_last 高水位入
  watch-state（跨容器重建存活）；③ 扫描窗 80h ≥ bing 阈值 72h，零到访态够得到判定线。

报表：ops-logs/security-report/{report.json, page.html, alerts.jsonl}
  ops-logs 卷已挂 noda-static-prod:/var/log/rl429 → nginx admin server 块
  /security/ 静态伺服（admin.noda.co.nz/security/，CF admin non-NZ challenge
  保护；robots.txt 全站 Disallow）。
通知：误封/心跳静默即时 TG；事件源缺失仅提示一次（state 记账，配置好自动消）。
复用 ip-ban.py：官方网段/is_crawler_ip/load_crawler_ranges/tg/env/LINE_RE。
state：security-report/watch-state.json（last_run/告警去重/一次性提示记账）。
cron：*/10（deploy/crontab-r4s-host，带 hb 心跳）。
"""

import importlib.util
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
IPB_PATH = os.path.join(SCRIPT_DIR, "ip-ban.py")
REPORT_DIR = os.path.join("/opt/noda/noda-infra/docker/volumes/ops-logs",
                          "security-report")
PAGE_SRC = os.path.join(SCRIPT_DIR, "security-report.html")
WATCH_STATE = os.path.join(REPORT_DIR, "watch-state.json")
ALERTS_JSONL = os.path.join(REPORT_DIR, "alerts.jsonl")
MAX_ALERTS = 200
MAX_DEDUP = 500

WINDOW_CAP = 24 * 3600        # 事件回看窗口上限（Free 版事件留存仅 ~3 天）
WINDOW_DEFAULT = 600          # 首跑/状态缺失回看 10 分钟
CRON_STEP = 600
GOOGLE_SILENCE_H = 36         # Googlebot 源站心跳静默阈值（正常数小时一访）
BING_SILENCE_H = 72           # bing 抓取节奏慢，阈值放宽
PAGE_FETCH_WINDOW = 80        # 心跳扫描窗口（小时）——必须 ≥ BING_SILENCE_H，
                              # 否则「窗口内零到访」态永远够不到 bing 判定线
HW_MAX_AGE = 14 * 86400       # 心跳高水位保留期（超期视为失忆，重新观测）
EVENT_PAGE_LIMIT = 50         # GraphQL 单页事件数（稳妥）
EVENT_MAX = 1000              # 单轮回看事件上限（防首次回灌刷屏；截断记进报表）
EVENT_MAX_PAGES = 200         # lt 翻页页数上限（虚增读数下页数兜底防异常死循环）
D1_COOL_H = 1                 # 官方段实锤冷却（同 ip+action+source；11-23 ::f4/fa
                              # 13min 两条只发首条——衰减爬虫连访属正常高频）
D3_COOL_H = 24                # D3 自报 UA 冷却（同 ip+source；SERanking 30min
                              # 重试 robots.txt 连轰判例，复核后无告警价值）
COOL_MAX_AGE = 14 * 86400     # 冷却记账保留期（watch-state 防无限膨胀）
DASH_URL = "https://admin.noda.co.nz/security/"

# 后台 host 前缀：被挑战/封禁=正确行为，不计误封（robots.txt 全站 Disallow 在位）
NON_CONTENT_PREFIX = ("admin.", "auth.", "comments.", "api.", "health.",
                      "localhost.", "www-preprod.", "admin-preprod.",
                      "auth-preprod.")
CONTENT_SUFFIX = ("noda.co.nz", "shuotong.wang")
WATCH_ACTIONS = ("block", "managed_challenge", "challenge", "js_challenge")

# 官方段+managed_challenge 政策豁口 UA（小写 contains；2026-11-23 DuckAssistBot
# 判例：10-17 AI bot 全 Block 裁定优先，geo 挑战属政策执行非误封，见 classify_event）
# 同日晚用户拍板放行——GEO_CLAUSE web 分支加 DuckAssistBot UA 豁免后 geo 不再拦它，
# 本豁口转兜底（表达式漂移回旧版时仍压告警不刷屏；block 类事件照常告警）。
POLICY_CHALLENGE_UAS = ("duckassistbot",)

# 自报 UA 的 vendor-ASN 真值表（小写 contains 匹配 UA；值=该 vendor 官方爬虫
# 实际运行所在 ASN，10-25 cf-custom-rules.md 审计实据 + 11-23 DuckAssistBot
# 判例）。事件 ASN 对不上=伪装假身份 → policy-fakeua 归档（「伪装本该拦」
# 教义的可执行化）；对得上或事件缺 ASN → 维持 ⚠️ 待人工复核（fail-open）。
VENDOR_ASN_TRUTH = {
    "gptbot": (8075,),              # OpenAI 全家 Azure AS8075
    "chatgpt-user": (8075,),
    "oai-searchbot": (8075,),
    "duckassistbot": (8075,),       # DuckAssistBot 486 个 Azure 出口（11-23 判例）
    "amazonbot": (16509, 14618),    # Amazonbot 全 AWS
    "perplexitybot": (16509, 14618),  # PerplexityBot 全 AWS（18.97.9.x 实据）
    "meta-externalagent": (32934,),   # Meta 自有 AS32934
    "ahrefsbot": (140577, 16276),   # Ahrefs 自有段 + OVH 主力
}

EVENTS_QUERY = """query($z: String!, $since: Time!, $lt: Time) {
  viewer { zones(filter: {zoneTag: $z}) {
    firewallEventsAdaptive(limit: %d, orderBy: [datetime_DESC],
      filter: {datetime_geq: $since, datetime_lt: $lt}) {
      action source datetime clientIP clientAsn clientCountryName
      clientRequestHTTPHost clientRequestPath userAgent ref description
    } } } }""" % EVENT_PAGE_LIMIT


def log(msg):
    print(time.strftime("%F %T"), msg, flush=True)


def load_ipb():
    spec = importlib.util.spec_from_file_location("ipb_shared", IPB_PATH)
    m = importlib.util.module_from_spec(spec)
    sys.modules["ipb_shared"] = m
    spec.loader.exec_module(m)
    return m


def tg(ipb, msg):
    ipb.tg("[misban-watch] " + msg)


def alert(ipb, state, key, msg, alerts, cool_key=None, cool_h=0):
    """去重告警：同 key 只发一次（state.alerted 记账），全部落 alerts.jsonl。
    cool_key/cool_h（2026-11-23）：TG 按 cool_key 冷却——窗口内只发首条，后续
    事件静默记账（jsonl 带 suppressed 标记计数，不丢审计）；冷却窗过后再触发
    时把静默计数并入消息后清零。无 cool_key 保持原语义。"""
    if key in state.get("alerted", []):
        return
    state.setdefault("alerted", []).append(key)
    now = int(time.time())
    if cool_key and cool_h:
        cool = state.setdefault("cooldown", {})
        sup = state.setdefault("cool_suppressed", {})
        last = cool.get(cool_key, 0)
        if last and now - last < cool_h * 3600:
            sup[cool_key] = sup.get(cool_key, 0) + 1
            rec = {"t": now, "key": key, "msg": msg, "suppressed": True}
            alerts.append(rec)
            with open(ALERTS_JSONL, "a") as f:
                f.write(json.dumps(rec, ensure_ascii=False) + "\n")
            return
        n = sup.pop(cool_key, 0)
        if n:
            msg += "（冷却窗内另有 %d 次同类事件，已静默记账）" % n
        cool[cool_key] = now
    rec = {"t": now, "key": key, "msg": msg}
    alerts.append(rec)
    with open(ALERTS_JSONL, "a") as f:
        f.write(json.dumps(rec, ensure_ascii=False) + "\n")
    tg(ipb, msg)


def is_content_host(host):
    h = (host or "").lower()
    return (any(h == s or h.endswith("." + s) for s in CONTENT_SUFFIX)
            and not h.startswith(NON_CONTENT_PREFIX))


def ua_class(ua, ipb):
    """事件 UA 分类（官方段判定在外层，这里只看 UA 自身）：fake=点名伪装
    googlebot/bingbot；selfid=自报家门；script=诚实脚本/空 UA；human=其余"""
    u = (ua or "").lower()
    if "googlebot" in u or "bingbot" in u:
        return "fake"
    if any(m in u for m in ipb.SELFID_MARKERS):
        return "selfid"
    if not u.strip() or any(m in u for m in ipb.OBVIOUS_BOT_UA):
        return "script"
    return "human"


def classify_event(ev, ipb):
    """事件 → (类别, 是否误封)。官方段 IP 命中即 misban（IP 真值优先，与
    ip-ban.py 白名单同源）；UA 类别只作计数归档。
    政策豁口（2026-11-23 DuckAssistBot 判例，cf-custom-rules.md 同日节）：
    DuckAssistBot=Duck.ai AI 助手爬虫（duckduckbot.json 官方段收录其 Azure
    出口），10-17「AI bot 全 Block」裁定优先于「官方清单=欢迎」教义——geo-challenge
    managed_challenge 拦它属政策执行非误封，486 个 Azure 出口轮换不该轮番触发
    「误封实锤」。豁口只对 managed_challenge 生效；action=block（如撞 blacklist）
    仍告警兜底真异常。搜索爬虫 DuckDuckBot 是 CF verified bot（cf.client.bot），
    geo 规则豁免放行，不受本豁口影响。
    D3（2026-11-22 HubSpot 判例）：官方清单外的自报 UA 被 block = 疑似误封
    （ABUSE ASN 无 UA 豁免/hotlink 规则/blacklist 残留都可能拦到守规矩爬虫）
    → 告警待人工复核。challenge 不算（geo-challenge 用户裁定面）；fake UA
    （伪装 googlebot/bingbot 字样）不算（本就该拦）。
    D3 政策归档（2026-11-28 判例三修三）：①死站——DEAD_HOSTS block 非官方段
    自报 UA = 死站只放 verified 爬虫的政策执行（11-19 判据，PerplexityBot/
    SERanking 换 IP 重报噪音归档；官方段被死站拦仍走上方 misban——豁免漂移
    才拦得到官方段，11-22 ::f4/fa 判例同型）；②vendor-ASN 真值——自报 UA 对
    照 VENDOR_ASN_TRUTH，ASN 对不上=伪装假身份归档（伪装本该拦），对得上或
    缺 ASN=fail-open 仍告警待人工复核。
    D3 政策归档第三层（2026-12-06 判例）：滥用 ASN 分支——dc 规则（DC_MARKER）的
    ABUSE 分支按 10-25 用户裁定「block 且无 UA 豁免，伪造 bot 字样也 403」，自报
    UA 被它拦=政策执行非误封；ASN 入列时归属已人工审过，逐 IP 提请复核属空转
    （判例：anonymous "crawler" UA 逐请求换 IP 打景点图，事件数=告警数，按 ip
    冷却压不住）。归档判据=规则身份（ref==DC_MARKER 或 description 前缀，镜像
    ip-ban.apply_dc_rule 定位口径——收养的 live 规则 ref 可不同）∧ ASN ∈
    ABUSE_ASNS；非 dc 规则（blacklist 残留=HubSpot 型/hotlink/UA 规则/geo）、
    大云分支与 persist 名单（行为派生非 ASN 裁定）、缺规则身份/ASN 一律 fail-open
    仍告警。"""
    if ev.get("_official_ip"):
        u = (ev.get("ua") or "").lower()
        if (any(marker in u for marker in POLICY_CHALLENGE_UAS)
                and (ev.get("action") or "").lower() == "managed_challenge"):
            return "policy-challenge", False
        return "misban", True
    cls = ua_class(ev.get("ua") or "", ipb)
    if (cls == "selfid" and (ev.get("action") or "").lower() == "block"
            and (ev.get("source") or "").startswith("firewallCustom")):
        if (ev.get("host") or "").lower() in getattr(ipb, "DEAD_HOSTS", ()):
            return "policy-deadhost", False
        asn = ev.get("asn") or 0
        if asn:
            u = (ev.get("ua") or "").lower()
            for marker, truths in VENDOR_ASN_TRUTH.items():
                if marker in u:
                    if asn not in truths:
                        return "policy-fakeua", False
                    break
        # ③滥用 ASN 分支（2026-12-06 判例）：只在「dc 规则 ∧ ABUSE ASN」双证齐时
        # 归档——ASN 单证不归档（blacklist 残留等其余路径靠规则身份区分）
        if (asn in ipb.ABUSE_ASNS
                and (str(ev.get("ref") or "") == ipb.DC_MARKER
                     or str(ev.get("desc") or "").startswith(ipb.DC_MARKER))):
            return "policy-abuse-asn", False
        return "selfid-block", True
    return cls, False


def fetch_events(cf_token, zone_id, since_iso):
    """GraphQL 增量事件（datetime_lt 排他翻页 + 行级去重，上限 EVENT_MAX）。

    2026-11-23 判例修正：CF Free 版 firewallEventsAdaptive 读数虚增（11-08 判例：
    同一窗口三轮读数 99/4000/49 条）叠加原 datetime_geq 含头边界，虚增窗口里
    翻页会原地重复拉同一批行烧尽 EVENT_MAX，真实事件被挤出截断线漏报（本轮
    SERanking 4 事件只报 2）。改 lt 排他前进（DESC 末条=最旧，下一页排除它，
    页边界必然前移）+ (datetime,clientIP,path,action,source) 去重，重复行不再
    挤占配额；页数上限 EVENT_MAX_PAGES 兜底 API 异常。"""
    out, seen = [], set()
    boundary = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    for _ in range(EVENT_MAX_PAGES):
        req = urllib.request.Request(
            "https://api.cloudflare.com/client/v4/graphql",
            data=json.dumps({"query": EVENTS_QUERY,
                             "variables": {"z": zone_id, "since": since_iso,
                                           "lt": boundary}}).encode(),
            headers={"Authorization": "Bearer " + cf_token,
                     "Content-Type": "application/json"})
        r = json.load(urllib.request.urlopen(req, timeout=30))
        if r.get("errors"):
            raise RuntimeError("graphql: %s" % json.dumps(r["errors"])[:200])
        evs = r["data"]["viewer"]["zones"][0]["firewallEventsAdaptive"]
        if not evs:
            break
        for ev in evs:
            k = (ev.get("datetime"), ev.get("clientIP"),
                 ev.get("clientRequestPath"), ev.get("action"), ev.get("source"))
            if k in seen:
                continue
            seen.add(k)
            out.append(ev)
        if len(evs) < EVENT_PAGE_LIMIT:
            break
        boundary = evs[-1]["datetime"]     # DESC 末条=最旧，lt 排他前进
        if len(out) >= EVENT_MAX:
            out = out[:EVENT_MAX]
            break
    return out


def origin_crawler_scan_ts(ipb, since_epoch):
    """D2 源站心跳扫描：扫 nginx 日志统计官方爬虫段 IP 的最后到访（google/bing
    分族，行级时间戳），同时记录本轮解析到的最早日志行时刻——容器重建截断日志时
    用它识别「真实观测窗」。返回 (last_by_fam, earliest_epoch|None)"""
    try:
        out = subprocess.run(
            ["docker", "logs", "--since", str(since_epoch), ipb.NGINX_CONTAINER],
            capture_output=True, text=True, timeout=300)
    except Exception as e:
        log("origin scan failed: %s" % e)
        return {}, None
    import re as _re
    TS = _re.compile(r"\[(\d{2})/(\w{3})/(\d{4}):(\d{2}):(\d{2}):(\d{2}) ([+-]\d{4})\]")
    MON = {m: i for i, m in enumerate(
        "Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec".split(), 1)}
    last = {}
    earliest = None
    for line in (out.stdout + out.stderr).splitlines():
        m = ipb.LINE_RE.match(line)
        if not m:
            continue
        ts = TS.search(line)
        if ts:
            d, mon, y, hh, mm, ss, tz = ts.groups()
            off = (int(tz[1:3]) * 3600 + int(tz[3:5]) * 60) * (1 if tz[0] == "+" else -1)
            import calendar as _cal
            epoch = _cal.timegm((int(y), MON[mon], int(d), int(hh), int(mm),
                                 int(ss), 0, 0, 0)) - off
            earliest = epoch if earliest is None else min(earliest, epoch)
        else:
            epoch = since_epoch
        ip = ipb.client_ip_from_xff(m.group(6))
        if not ip or not ipb.is_crawler_ip(ip):
            continue
        fam = "bing" if ipb.in_nets(ip, ipb.BING_NETS) else (
            "google" if (ipb.in_nets(ip, ipb.GOOGLE_NETS)
                         or ipb.in_nets(ip, ipb.EXTRA_CRAWLER_NETS)) else "other")
        last[fam] = max(last.get(fam, 0), epoch)
    return last, earliest


def threshold_of(fam):
    if fam == "google":
        return GOOGLE_SILENCE_H
    if fam == "bing":
        return BING_SILENCE_H
    return None


def canary_quiet_hours(scan_last, hw_last, earliest_line, now):
    """心跳真实静默时长（小时）→ (quiet_h, 有效最后到访或 None)。
    有效到访取「本轮扫描 ↔ 高水位」较大者（高水位跨容器重建存活）；两者皆无
    （窗口内零到访）时静默按「日志实际覆盖时长」封顶，不再把截断后的短观测窗
    夸大成满窗（2026-10-25 判例：10 分钟观测被误报成 48 小时未见）。"""
    seen = [x for x in (scan_last, hw_last) if x]
    if seen:
        eff = max(seen)
        return (now - eff) / 3600.0, eff
    win_start = now - PAGE_FETCH_WINDOW * 3600
    cover_from = max(win_start, earliest_line or win_start)
    return (now - cover_from) / 3600.0, None


def decide_canary(fam, quiet_h):
    """D2 判定（纯函数）：真实静默超阈值 → True。bing 节奏慢阈值放宽；
    google 是 SEO 主命脉用严阈值。"""
    th = threshold_of(fam)
    return th is not None and quiet_h > th


def build_report(now, state, bans, ipb, canary, events_digest):
    iso = lambda t: time.strftime("%F %T", time.localtime(t)) if t else None
    canary_out = {}
    for fam in ("google", "bing"):
        d = canary.get(fam) or {}
        canary_out[fam] = {
            "last_seen": iso(d.get("scan_last")),
            "last_seen_epoch": d.get("scan_last"),
            "high_water": iso(d.get("high_water")),
            "high_water_epoch": d.get("high_water"),
            "hours_quiet": d.get("quiet_h"),
            "threshold_h": threshold_of(fam),
            "status": d.get("status")}
    return {
        "generated_at": iso(now), "generated_epoch": now, "tz": "NZ",
        "events": events_digest,
        "canary": canary_out,
        "bans": [{"cidr": c, "reason": b.get("reason", ""),
                  "until": iso(b["until"]), "ttl_days": b.get("ttl", 0) // 86400,
                  "banned_at": iso(b.get("banned_at", 0))}
                 for c, b in sorted(bans.items(), key=lambda kv: kv[1]["until"])],
        "blacklist": "%d/%d" % (len(bans), ipb.MAX_ENTRIES),
        "persist_listed": state.get("persist_listed") or [],
        "persist_tracked": len(state.get("persist") or {}),
        "verify": state.get("verify") or {},
        "history_count": len(state.get("history") or {}),
        "tracks": len(state.get("tracks") or {}),
        "zones": list(ipb.ZONES),
    }


def write_page():
    os.makedirs(REPORT_DIR, exist_ok=True)
    dst = os.path.join(REPORT_DIR, "page.html")
    try:
        with open(PAGE_SRC, "rb") as s:
            data = s.read()
    except FileNotFoundError:
        log("page template missing: %s" % PAGE_SRC)
        return
    try:
        with open(dst, "rb") as d:
            same = d.read() == data
    except FileNotFoundError:
        same = False
    if not same:
        with open(dst, "wb") as d:
            d.write(data)
        os.chmod(dst, 0o644)


def main():
    ipb = load_ipb()
    now = int(time.time())
    os.makedirs(REPORT_DIR, exist_ok=True)
    try:
        state = json.load(open(WATCH_STATE))
    except Exception:
        state = {}
    since = max(state.get("last_run", now - WINDOW_DEFAULT), now - WINDOW_CAP)

    ipb.load_crawler_ranges()
    ipb._crawler_ip_cache.clear()

    alerts = []

    # ---- D1 事件流（token 缺失则降级，只提示一次）----
    cf_token = ipb.env_settings().get("CF_REPORT_API_TOKEN")
    events_digest = {"available": False, "window_hours": round((now - since) / 3600, 1),
                     "counts": {}, "recent": [], "note": ""}
    if cf_token:
        events_digest = collect_events(ipb, cf_token, since, now, state, alerts)
    else:
        if not state.get("no_token_notified"):
            tg(ipb, "事件流误封检测未启用（CF_REPORT_API_TOKEN 未配置，"
                    "需 Zone→Analytics→Read；D2 源站心跳哨兵已独立运行）。"
                    "token 步骤见 deploy/cf-custom-rules.md")
            state["no_token_notified"] = True
            alerts.append({"t": now, "key": "no-token",
                           "msg": "events source unavailable"})
            with open(ALERTS_JSONL, "a") as f:
                f.write(json.dumps(alerts[-1], ensure_ascii=False) + "\n")
        events_digest["note"] = "CF_REPORT_API_TOKEN 未配置"

    # ---- D2 源站心跳 ----
    scan_last, earliest_line = origin_crawler_scan_ts(
        ipb, now - PAGE_FETCH_WINDOW * 3600)
    hw = state.setdefault("canary_last", {})
    for fam in ("google", "bing"):
        if scan_last.get(fam):
            hw[fam] = max(hw.get(fam, 0), scan_last[fam])
    for fam in [f for f, t in hw.items() if now - t > HW_MAX_AGE]:
        hw.pop(fam)
    canary = {}
    for fam in ("google", "bing"):
        quiet_h, eff = canary_quiet_hours(
            scan_last.get(fam), hw.get(fam), earliest_line, now)
        th = threshold_of(fam)
        silent = decide_canary(fam, quiet_h)
        canary[fam] = {"scan_last": scan_last.get(fam),
                       "high_water": hw.get(fam),
                       "quiet_h": round(quiet_h, 1),
                       "status": "SILENT" if silent else "ok"}
        k = "canary:%s" % fam
        if silent:
            alert(ipb, state, k,
                  "%s 心跳消失：源站 %.1f 小时未见官方段请求（阈值 %dh），"
                  "疑似边缘误封，查 CF Security Events %s"
                  % (fam, quiet_h, th, DASH_URL), alerts)
        elif k in state.get("alerted", []):        # 恢复自动解除
            state["alerted"].remove(k)
            if eff:
                text = ("%s 心跳恢复（最后到访 %s，静默 %.1fh<%dh）——解除误封怀疑"
                        % (fam, time.strftime("%F %T", time.localtime(eff)),
                           quiet_h, th))
            else:
                text = ("%s 心跳解除：窗口内零到访但静默 %.1fh 未超阈值 %dh"
                        "（日志覆盖不足防误报）——解除误封怀疑" % (fam, quiet_h, th))
            tg(ipb, text)
            with open(ALERTS_JSONL, "a") as f:     # 解除也落账，报表列表自带闭环
                f.write(json.dumps({"t": now, "key": k, "msg": text,
                                    "resolved": True}, ensure_ascii=False) + "\n")

    state["last_run"] = now
    if len(state.get("alerted", [])) > MAX_DEDUP:
        state["alerted"] = state["alerted"][-MAX_DEDUP:]
    prune_cooldown(state, now)

    ipb_state = ipb.load_state()
    report = build_report(now, ipb_state, ipb_state["bans"], ipb,
                          canary, events_digest)
    report["alerts"] = alerts_tail()
    tmp = os.path.join(REPORT_DIR, "report.json.tmp")
    with open(tmp, "w") as f:
        json.dump(report, f, ensure_ascii=False, separators=(",", ":"))
    os.replace(tmp, os.path.join(REPORT_DIR, "report.json"))
    write_page()
    with open(WATCH_STATE, "w") as f:
        json.dump(state, f, ensure_ascii=False, separators=(",", ":"))
    log("report ok: canary=%s events_avail=%s bans=%d alerts_this_run=%d"
        % ({k: v["status"] for k, v in report["canary"].items()},
           events_digest["available"], len(ipb_state["bans"]), len(alerts)))


def alerts_tail(n=50):
    try:
        with open(ALERTS_JSONL) as f:
            lines = f.readlines()[-n:]
        return [json.loads(l) for l in reversed(lines)]
    except FileNotFoundError:
        return []


def prune_cooldown(state, now):
    """冷却记账过期清理（2026-11-23）：超 COOL_MAX_AGE 的冷却位清掉，静默计数
    随冷却位一起清（计数只对活跃冷却位有意义），watch-state 不无限膨胀"""
    cool = state.get("cooldown") or {}
    if cool:
        state["cooldown"] = {k: t for k, t in cool.items()
                             if now - t < COOL_MAX_AGE}
        sup = state.get("cool_suppressed") or {}
        state["cool_suppressed"] = {k: v for k, v in sup.items()
                                    if k in state["cooldown"]}


def collect_events(ipb, cf_token, since, now, state, alerts):
    """D1 主逻辑：双 zone 拉事件 → 分类 → 误封告警 → 聚合 digest"""
    digest = {"available": True, "window_hours": round((now - since) / 3600, 1),
              "counts": {}, "recent": [], "note": "", "truncated": False}
    per_class = {}
    by_source = {}
    recent = []
    misban_seen = 0
    for zname in ipb.ZONES:
        try:
            zid = json.load(urllib.request.urlopen(urllib.request.Request(
                "https://api.cloudflare.com/client/v4/zones?name=" + zname,
                headers={"Authorization": "Bearer " + cf_token}),
                timeout=30))["result"][0]["id"]
            evs = fetch_events(cf_token, zid, time.strftime(
                "%Y-%m-%dT%H:%M:%SZ", time.gmtime(since)))
        except Exception as e:
            log("events fetch failed for %s: %s" % (zname, e))
            digest["note"] = "fetch failed: %s" % str(e)[:120]
            continue
        for ev in evs:
            host = ev.get("clientRequestHTTPHost") or ""
            if not is_content_host(host):
                continue
            if (ev.get("action") or "").lower() not in WATCH_ACTIONS:
                continue
            ip = ev.get("clientIP") or ""
            official = ipb.is_crawler_ip(ip) if ip else False
            try:
                asn = int(ev.get("clientAsn") or 0)
            except (TypeError, ValueError):
                asn = 0
            item = {"zone": zname, "action": ev.get("action"),
                    "source": ev.get("source"), "ts": ev.get("datetime"),
                    "ip": ip, "asn": asn,
                    "country": ev.get("clientCountryName"),
                    "host": host, "path": (ev.get("clientRequestPath") or "")[:120],
                    "ua": (ev.get("userAgent") or "")[:120],
                    # 规则身份（2026-12-06 滥用 ASN 分支归档判据；Free 版实测可用）
                    "ref": ev.get("ref") or "",
                    "desc": (ev.get("description") or "")[:100],
                    "_official_ip": official}
            cls, misban = classify_event(item, ipb)
            item.pop("_official_ip", None)
            item["_cls"] = cls
            per_class[cls] = per_class.get(cls, 0) + 1
            src = item["source"] or "?"
            by_source[src] = by_source.get(src, 0) + 1
            recent.append(item)
            if misban:
                misban_seen += 1
                if cls == "selfid-block":
                    alert(ipb, state,
                          "misban:%s|%s|%s|%s" % (item["ts"], ip, item["action"], src),
                          "⚠️疑似误封（D3 自报UA被block）：IP %s (ASN %s) UA=%s "
                          "被 %s/%s 拦截（%s%s）——不在官方段，请人工复核 ASN 归属！%s"
                          % (ip, item["asn"], item["ua"][:60], zname, src, host,
                             item["path"], DASH_URL), alerts,
                          cool_key="misban-d3:%s|%s" % (ip, src),
                          cool_h=D3_COOL_H)
                else:
                    alert(ipb, state,
                          "misban:%s|%s|%s|%s" % (item["ts"], ip, item["action"], src),
                          "🚨误封实锤：官方爬虫段 IP %s 被 %s/%s 拦截（%s%s UA=%s）"
                          "——查豁免！%s" % (ip, zname, src, host, item["path"],
                                            item["ua"][:60], DASH_URL), alerts,
                          cool_key="misban-ip:%s|%s|%s" % (ip, item["action"], src),
                          cool_h=D1_COOL_H)
    recent.sort(key=lambda x: x["ts"] or "", reverse=True)
    digest["counts"] = per_class
    digest["by_source"] = by_source
    digest["recent"] = recent[:30]
    digest["misban_total"] = misban_seen
    if sum(per_class.values()) >= EVENT_MAX:
        digest["truncated"] = True
    return digest


if __name__ == "__main__":
    main()
