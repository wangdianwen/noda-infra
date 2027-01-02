#!/usr/bin/env python3
"""百科取页工具·服务端容器版（noda-apps#659；契约平移自 noda-apps ops/wiki-fetch/wiki_fetch.py）。

背景（#655 业主裁定 2026-12-15）：弃 Mac 真实 Chrome 工具，统一服务端 Playwright。
r4s 本机探针实证 8 台 browser 源（ARM64 Alpine 容器 + 系统 chromium + playwright
python，700MB 限位）全部 200 无挑战——「需真实 Chrome」前提被推翻。本脚本是
Mac 版的同契约平移：管线只认两个接口，不变——

    GET  {base}/api/nearby/wiki/fetch-queue?limit=N     → {"items":[…],"queue":{…}}
    POST {base}/api/nearby/wiki/ingest                   → {"id","status","reason",…}

不伪装：普通 Playwright + Alpine 系统 chromium（headless + --no-sandbox
--disable-dev-shm-usage），不装反检测插件、不改指纹、不点验证框——命中挑战页
即记失败并上报，由服务端让这台主机进入冷却。身份自报：UA 在浏览器原生串后面
追加 `noda-wiki/1.0 (+https://noda.co.nz)`。

正文只存在于本进程内存与那一次请求体里：不落盘、不落库；容器无持久卷，本地
日志只记地址、结果与耗时。

与 Mac 版的全部差异（逐条）：
  1. BrowserFetcher 用系统 chromium（PLAYWRIGHT_EXECUTABLE_PATH，缺省
     /usr/bin/chromium-browser）替代 channel="chrome"；不再用独立持久 profile，
     profile 落 /tmp（容器一次性，--rm 即弃）。
  2. chromium 启动参数固定追加 --no-sandbox --disable-dev-shm-usage（root 容器
     + 64MB 默认 /dev/shm 的容器现实）。
  3. UA 自报形式：缺省整串替换为声明式 `noda-bot/1.0 (+https://noda.co.nz)`
     （WIKI_FETCH_UA=replace）——2026-12-16 r4s 实测：headless 原生串含
     HeadlessChrome 字样会被 Cloudflare 403（追加式 403「Just a moment」，
     整串声明式 200 全文，teara 对照实验）；声明式 bot UA 是更彻底的自报身份，
     仍零反检测（无 stealth、其余指纹不动）。Mac 版的「原生串后追加」口径
     保留为 WIKI_FETCH_UA=append（后缀仍 noda-wiki/1.0）。
  4. HARD_LIMIT 200 → 100：noda-apps#666 服务端 fetch-queue 上限 100，客户端
     硬顶同步夹紧，避免两侧口径漂移。
  5. RunConfig 缺省值面向容器：WIKI_FETCH_LOG 缺省 /dev/stdout（日志进 docker
     logs，由宿主包装器重定向 /var/log/noda-wiki-fetch.log，纳入既有 log-trim），
     WIKI_FETCH_PROFILE_DIR 缺省 /tmp/wiki-fetch-profile。
  6. #711 取页容器适配（noda-apps issue 711）：
     a. 渲染等待——goto(load) 后优先等 networkidle（网络静默 = SPA 内容面取齐的
        信号），再以正文长度轮询做停稳确认（500ms 一次、连续两次无增长提前收工）；
        封顶 15s（AC 的 ~8s 来自 CKAN 判例，但 CCC hub 内容 load 后 ~10.1s 才落地
        ——8s 封顶探针实测只得 30 字壳页，按 AC③ 硬门放宽；见 RENDER_WAIT_CAP_MS
        注）；正文还没出现期间不判稳；封顶/异常一律静默降级（拿现有形态），不报
        错不重试；4xx/410 不等（gone 页干等纯浪费）。
     b. 按主机 UA 模式表 HOST_UA_MODES——进表主机每次导航前切 UA：CKAN 预置
        append（原生 UA + noda-wiki/1.0 追加，AC② 字面形态）；CCC hub 预置
        native（纯原生不覆盖——探针实证 replace 与 append 都只渲染门户壳 30 字，
        AC② 字面的 append 形态被 CCC hub 否决）；未启用主机维持缺省整串声明式
        bot UA（replace）。同模式连续页不重发 CDP 覆盖。
     表的台账对应行在 noda-apps nearbydata/wikisources.go（UAMode 字段）——跨仓
     无自动对账，任一侧改动必须同步另一侧。
     c. 按主机 robots 间隔（issue #712）：逐主机拉一次 https://{host}/robots.txt，
        解析对本工具最适用组的 Crawl-delay（具名组 noda-bot/noda-wiki 优先，否则
        * 组），生效间隔 = max(HOST_GAP_SECONDS, HOST_GAP_FLOORS[host], Crawl-delay)
        ——robots 只能放宽，不能收紧；缺声明/取不到/异常值一律回退 HOST_GAP_SECONDS
        （CCC hub 60s、CKAN 10s 即由此生效，AC①）；按主机实现下限见 HOST_GAP_FLOORS
        （#863：Imperva 站 robots.txt 走 HTTP 通道是挑战壳、声明必取不到，台账
        FetchGap 义务在此落地）。间隔来源逐主机落一行 robots-gap 日志、probe
        JSON 报 crawlDelay/gap 字段（AC② 可观测）。
其余（同主机间隔 2s 下限、挑战即停、正文不落盘、401 即停、退出码、
--dry-run/--probe 语义）与 Mac 版逐字一致。

用法（容器内）：
    python wiki_fetch.py                     # 拉队列 → 逐页取 → 上送（默认 50 页）
    python wiki_fetch.py --limit 20
    python wiki_fetch.py --dry-run           # 只拉队列看深度，不取页、不上送
    python wiki_fetch.py --probe <url>       # 单页试取：看能否取到正文，不上送

退出码：0 正常结束（至少取回一些页；队列为空 / dry-run 同为 0）；1 接口不可用 / 意外
错误 / 整轮没有取回任何页（含全部页取页失败，issue #715 同型）；2 令牌问题（该停就停）；
3 仅 --probe：取到的是挑战页 / 取页失败。
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.request
from dataclasses import dataclass, field
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, Protocol
from urllib.parse import urlsplit

TOOL_VERSION = "noda-wiki/1.0 (+https://noda.co.nz)"
DEFAULT_BASE = "https://noda.co.nz"
DEFAULT_LIMIT = 50
# Mac 版为 200；#666 实测服务端 fetch-queue 上限 100——客户端硬顶同步夹到 100
HARD_LIMIT = 100
# 同主机两次导航之间的最小间隔（验收 AC7：每主机间隔 ≥2s；#712 起为下限——
# robots Crawl-delay 声明更大时按声明生效，见 HostGaps）
HOST_GAP_SECONDS = 2.0
# 按主机实现间隔下限表（#863）：noda-apps nearbydata/wikisources.go 的 FetchGap
# 字段跨仓对账（同 UAMode 按主机表家法，任一侧改动必须同步另一侧）。用途：
# Imperva 站 robots.txt 走 HTTP 通道是挑战壳（parse_crawl_delay 必取不到），
# 生效间隔会回退 HOST_GAP_SECONDS——台账 FetchGap 义务在此以硬下限落地。
# tenancy.govt.nz：robots 声明 Crawl-delay: 5 → 实现下限 10s（#863 纪律四件套①）。
HOST_GAP_FLOORS: dict[str, float] = {
    "tenancy.govt.nz": 10.0,
}
# robots Crawl-delay（issue #712）：本工具在 robots.txt 具名组里认领的身份 token
# （replace 串与 robots 拉取自报都用 noda-bot；append 后缀是 noda-wiki）
ROBOTS_UA_TOKENS = ("noda-bot", "noda-wiki")
# robots.txt 拉取超时与大小上限（取不到/超大一律按无声明回退，不拖慢节奏）
ROBOTS_TIMEOUT_SECONDS = 20
ROBOTS_MAX_BYTES = 262_144
# 单页观察窗：导航最多等这么久
NAV_TIMEOUT_MS = 90_000
# 正文截断（服务端只取前 12000 字进闸，这里只是别把异常巨大的页面塞进请求体）
TEXT_CAP_CHARS = 400_000
# 接收路由是同步处理（服务端上限 120s、nginx 读超时 130s），客户端留余量
INGEST_TIMEOUT_SECONDS = 180
QUEUE_TIMEOUT_SECONDS = 30

# Alpine 系统 chromium（apk chromium 包）；可用 PLAYWRIGHT_EXECUTABLE_PATH 覆盖
DEFAULT_CHROMIUM = "/usr/bin/chromium-browser"
# root 容器必须 --no-sandbox；r4s docker 默认 /dev/shm=64MB，禁用 shm 以免爆
CHROMIUM_ARGS = ("--no-sandbox", "--disable-dev-shm-usage")
# UA 自报（身份声明，非伪装）：headless 原生串带 HeadlessChrome 字样会被 CF 403
# （2026-12-16 teara 对照实验，见文件头注差异 3）——缺省整串替换为声明式 bot UA；
# append = Mac 版口径（原生串后追加 noda-wiki/1.0）；native = 纯原生不覆盖
# （#711 降级位：append 标识也触发条件渲染的主机用）。
UA_REPLACE = "replace"
UA_APPEND = "append"
UA_NATIVE = "native"
DEFAULT_UA = "noda-bot/1.0 (+https://noda.co.nz)"

# 按主机 UA 模式表（issue #711 AC②）：进表主机每次导航前切 UA，未列主机维持全局
# 缺省（WIKI_FETCH_UA，缺省 replace）。
# - CCC hub：UA 条件渲染主机——2026-12-17/18 r4s 探针 + 2026-12-18 Mac 复测：自报
#   bot UA（replace）与「原生串+noda-wiki 追加」（append）都只渲染门户壳（30 字），
#   只有纯原生 UA 才出全文（CDEM Event Point 702 字）→ 预置 native（AC②字面的
#   append 形态被探针否决，见 issue 报告）。
# - CKAN（catalogue.data.govt.nz）：#667 改道候选，Imperva 拦 HTTP 但 browser 通道
#   可读（探针 3,179 字）；无 UA 条件渲染证据 → 预置 append（原生 UA + noda-wiki
#   /1.0 追加，AC②字面形态）。
# 台账对应行：noda-apps nearbydata/wikisources.go UAMode 字段（跨仓无自动对账，
# 改一侧必同步另一侧）。
HOST_UA_MODES: dict[str, str] = {
    "opendata-christchurchcity.hub.arcgis.com": UA_NATIVE,
    "catalogue.data.govt.nz": UA_APPEND,
}

# 渲染等待（issue #711 AC①）：goto(load) 后优先等 networkidle（网络静默 = SPA 内容
# 面取齐的信号，r4s 探针实证形态），再以正文长度轮询做停稳确认（连续两次无增长）。
# 封顶 15s：AC 的 ~8s 来自 CKAN 判例（load 时 0 字、8s 后 10.8K），但 CCC hub
# 2026-12-18 Mac 复测内容 load 后 ~10.1s 才落地（壳 30 字平台期停滞 8.6s），8s
# 封顶探针实测只得 30 字壳页——按 AC③ 硬门放宽到 15s 留余量；超时降级语义不变
# （拿多少算多少，不报错不重试）。
RENDER_WAIT_CAP_MS = 15_000
RENDER_POLL_MS = 500
RENDER_STABLE_POLLS = 2
RENDER_LEN_JS = "() => (document.body ? document.body.innerText.length : 0)"

# 挑战页 / 拦截页的可见文案。只看得到的内容；命中即停，不等待、不点选。
CHALLENGE_MARKERS = (
    "just a moment",
    "attention required",
    "checking your browser",
    "enable javascript and cookies to continue",
    "verifying you are human",
    "verify you are human",
    "incapsula incident id",
    "request unsuccessful",
)
# 挑战页都很短；长正文里出现同样字样（比如在讲「Access Denied」这个话题）不算
CHALLENGE_MAX_CHARS = 3000

# 页面可见正文：优先主内容区，太短就退回整个 body。innerText 天然不含脚本与样式。
EXTRACT_JS = """
() => {
  const pick = (el) => ((el && el.innerText) || '').trim();
  let t = pick(document.querySelector('main, article, [role="main"]'));
  if (t.length < 500) t = pick(document.body);
  return t;
}
"""

# 运行日志允许出现的键——正文（text）永远不在其中
LOG_KEYS = frozenset(
    {"ts", "event", "url", "host", "purpose", "outcome", "status", "reason", "detail", "ms", "summary", "gap", "crawlDelay"}
)


class ConfigError(Exception):
    """配置缺失（没给令牌等）。"""


class TokenError(Exception):
    """接口回 401：令牌不对，或服务端没配 WIKI_FETCH_TOKEN。"""


class ApiUnavailable(Exception):
    """接口不可用（网络错误、5xx、非 2xx 的非预期状态）。"""


def is_challenge(title: str, text: str) -> bool:
    """是不是挑战页 / 拦截页：页面很短，且标题或开头带已知文案。"""
    if len(text) >= CHALLENGE_MAX_CHARS:
        return False
    head = f"{title}\n{text[:600]}".lower()
    return any(marker in head for marker in CHALLENGE_MARKERS)


def ua_for_host(
    host: str,
    *,
    table: dict[str, str],
    default_mode: str,
    native_ua: str,
    ua_suffix: str = TOOL_VERSION,
    ua_string: str = DEFAULT_UA,
) -> str | None:
    """该主机导航应生效的 UA 串；None = 不覆盖（浏览器原生串，#711）。

    进表主机按表行模式，未列主机用 default_mode（全局 WIKI_FETCH_UA）。
    append = 原生串 + noda-wiki/1.0 追加（后缀置空回退原生，Mac 版语义）；
    replace = 整串声明式 bot UA（串置空回退原生）；native = 纯原生不覆盖。
    """
    mode = table.get(host, default_mode)
    if mode == UA_NATIVE:
        return None
    if mode == UA_APPEND:
        return f"{native_ua} {ua_suffix}" if ua_suffix else None
    if mode == UA_REPLACE:
        return ua_string or None
    raise ConfigError(f"未知 UA 模式 {mode!r}（主机 {host}；只认 {UA_REPLACE}/{UA_APPEND}/{UA_NATIVE}）")


def wait_for_render(
    page: Any,
    *,
    cap_ms: int = RENDER_WAIT_CAP_MS,
    poll_ms: int = RENDER_POLL_MS,
    stable_polls: int = RENDER_STABLE_POLLS,
    clock: Callable[[], float] = time.monotonic,
    sleep: Callable[[float], None] = time.sleep,
) -> None:
    """goto 后的渲染等待（#711 AC①）：networkidle 优先 + 正文长度停稳轮询。

    先等 networkidle（网络静默 = SPA 内容面取齐的信号；CCC hub 的内容 API 在
    load 后 ~10s 才回，壳文本平台期会骗过单纯的长度轮询）；永不静默的页等满封顶
    降级。随后正文长度轮询做停稳确认：连续 stable_polls 次无增长即收工；正文还没
    出现（SPA boot 从 0 起步）期间不判稳。封顶/异常一律静默返回（降级取现有形态），
    不报错不重试。
    """
    deadline = clock() + cap_ms / 1000
    try:
        page.wait_for_load_state("networkidle", timeout=cap_ms)
    except Exception:  # noqa: BLE001 - 永不静默的页（长信标）：到点降级，不报错
        pass
    last = 0
    stable = 0
    seen = False
    while True:
        remaining = deadline - clock()
        if remaining <= 0:
            return
        sleep(min(poll_ms / 1000, remaining))
        try:
            n = page.evaluate(RENDER_LEN_JS) or 0
        except Exception:  # noqa: BLE001 - 页面已导航走/会话关闭：降级，不报错
            return
        if n > 0:
            seen = True
        if seen:
            if n <= last:
                stable += 1
                if stable >= stable_polls:
                    return
            else:
                stable = 0
        last = n


# ---------- 接口 ----------


def _open_json(req: urllib.request.Request, timeout: float) -> tuple[int, bytes]:
    """发一个请求，返回 (状态码, 响应体)。HTTP 错误状态不抛，原样返回。"""
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status, resp.read()
    except urllib.error.HTTPError as e:  # 4xx / 5xx：读出响应体交给调用方判断
        return e.code, e.read()
    except (urllib.error.URLError, TimeoutError, OSError) as e:
        raise ApiUnavailable(f"{type(e).__name__}: {e}") from e


class ApiClient:
    """noda-api 取页接收面的两个接口。"""

    def __init__(
        self,
        base: str,
        token: str,
        opener: Callable[[urllib.request.Request, float], tuple[int, bytes]] = _open_json,
        user_agent: str = TOOL_VERSION,
    ):
        self.base = base.rstrip("/")
        self.token = token
        self._open = opener
        # API 调用也自报身份：urllib 默认串（Python-urllib/3.11）会被前沿 CF 的
        # bot 规则 403（2026-12-16 实测）；容器部署缺省走 noda-network 内网直连
        # noda-api-prod:3014（NODA_API_BASE 指内网地址），公网是回退路径。
        self.user_agent = user_agent

    def _call(self, method: str, path: str, payload: dict[str, Any] | None, timeout: float):
        data = json.dumps(payload, ensure_ascii=False).encode("utf-8") if payload is not None else None
        req = urllib.request.Request(self.base + path, data=data, method=method)
        req.add_header("Authorization", f"Bearer {self.token}")
        req.add_header("User-Agent", self.user_agent)
        if data is not None:
            req.add_header("Content-Type", "application/json")
        try:
            return self._open(req, timeout)
        except ApiUnavailable as e:
            raise ApiUnavailable(f"{method} {path.split('?')[0]}: {e}") from e

    def queue(self, limit: int) -> tuple[list[dict[str, Any]], dict[str, Any]]:
        """取页队列：到期的新候选在前，其后是复核任务。"""
        status, body = self._call("GET", f"/api/nearby/wiki/fetch-queue?limit={limit}", None, QUEUE_TIMEOUT_SECONDS)
        if status == 401:
            raise TokenError("取页队列返回 401：WIKI_FETCH_TOKEN 不对，或服务端没配")
        if status != 200:
            raise ApiUnavailable(f"取页队列返回 {status}")
        doc = json.loads(body)
        return doc.get("items") or [], doc.get("queue") or {}

    def ingest(self, payload: dict[str, Any]) -> tuple[int, dict[str, Any] | None]:
        """送一页正文，或上报一次取页失败。返回 (状态码, 解析后的响应体或 None)。"""
        status, body = self._call("POST", "/api/nearby/wiki/ingest", payload, INGEST_TIMEOUT_SECONDS)
        if status == 401:
            raise TokenError("接收路由返回 401：WIKI_FETCH_TOKEN 不对，或服务端没配")
        try:
            doc = json.loads(body) if body else None
        except ValueError:
            doc = None
        return status, doc


# ---------- 取页 ----------


@dataclass
class PageFetch:
    """一页的取回结果。error 为空 = 取到了正文；否则是 challenge / gone / error。"""

    title: str = ""
    text: str = ""
    error: str = ""
    detail: str = ""  # 排障用：HTTP 状态或异常类别，不含正文
    final_url: str = ""


class Fetcher(Protocol):
    def fetch(self, url: str) -> PageFetch: ...


class BrowserFetcher:
    """Alpine 系统 chromium（headless）。普通 Playwright，不做任何伪装。"""

    def __init__(
        self,
        profile_dir: Path,
        headless: bool = True,
        ua_suffix: str = TOOL_VERSION,
        executable_path: str = DEFAULT_CHROMIUM,
        ua_mode: str = UA_REPLACE,
        ua_string: str = DEFAULT_UA,
    ):
        self.profile_dir = profile_dir
        self.headless = headless
        self.ua_suffix = ua_suffix
        self.executable_path = executable_path
        self.ua_mode = ua_mode
        self.ua_string = ua_string
        self._ctx = None
        self._page = None

    def __enter__(self) -> "BrowserFetcher":
        from playwright.sync_api import sync_playwright  # 延迟导入：单测不依赖 playwright

        self.profile_dir.mkdir(parents=True, exist_ok=True)
        self._pw = sync_playwright().start()
        self._ctx = self._pw.chromium.launch_persistent_context(
            str(self.profile_dir),
            executable_path=self.executable_path,
            headless=self.headless,
            args=list(CHROMIUM_ARGS),
        )
        self._page = self._ctx.pages[0] if self._ctx.pages else self._ctx.new_page()
        # 身份自报（只动 UA 串这一处，client hints 不动——不改其余指纹）：
        # 进场先按全局缺省模式（WIKI_FETCH_UA）铺 UA，与旧版行为一致；进表主机
        # （HOST_UA_MODES，#711）在每次 fetch 导航前按目标主机切换（_set_ua_for）。
        # replace = 整串声明式 bot UA（缺省；headless 原生串带 HeadlessChrome
        # 字样会被 CF 403）；append = Mac 版口径（原生串后追加 noda-wiki/1.0）；
        # native = 不覆盖。
        self._native_ua = self._page.evaluate("navigator.userAgent")
        self._cdp = self._ctx.new_cdp_session(self._page)
        self._applied_ua = self._native_ua  # 当前生效串（未覆盖 = 原生串）
        initial = ua_for_host(
            "", table={}, default_mode=self.ua_mode, native_ua=self._native_ua,
            ua_suffix=self.ua_suffix, ua_string=self.ua_string,
        )
        if initial is not None:
            self._cdp.send("Network.setUserAgentOverride", {"userAgent": initial})
            self._applied_ua = initial
            self._page.goto("about:blank")
        return self

    def _set_ua_for(self, host: str) -> None:
        """把会话 UA 切到该主机应生效的串（#711）；与当前一致时不动（不重发）。"""
        desired = ua_for_host(
            host, table=HOST_UA_MODES, default_mode=self.ua_mode, native_ua=self._native_ua,
            ua_suffix=self.ua_suffix, ua_string=self.ua_string,
        )
        target = self._native_ua if desired is None else desired
        if target == self._applied_ua:
            return
        self._cdp.send("Network.setUserAgentOverride", {"userAgent": target})
        self._applied_ua = target

    def __exit__(self, *exc: object) -> None:
        try:
            if self._ctx is not None:
                self._ctx.close()
        finally:
            if getattr(self, "_pw", None) is not None:
                self._pw.stop()

    def fetch(self, url: str) -> PageFetch:
        from playwright.sync_api import Error as PlaywrightError, TimeoutError as PlaywrightTimeoutError

        host = urlsplit(url).hostname or ""
        self._set_ua_for(host)  # #711：按主机切 UA（进表主机），导航前到位
        try:
            resp = self._page.goto(url, wait_until="load", timeout=NAV_TIMEOUT_MS)
        except PlaywrightTimeoutError:
            return PageFetch(error="error", detail="navigation timeout", final_url=self._page.url)
        except PlaywrightError as e:
            return PageFetch(error="error", detail=type(e).__name__, final_url=self._page.url)
        status = resp.status if resp is not None else 0
        if 200 <= status < 400:
            wait_for_render(self._page)  # #711 AC①：networkidle 优先 + 停稳轮询，封顶 15s 超时降级
        title = self._page.title()
        text = self._page.evaluate(EXTRACT_JS)
        final_url = self._page.url
        if is_challenge(title, text):
            return PageFetch(error="challenge", detail=f"http {status}", final_url=final_url)
        if status in (404, 410):
            return PageFetch(error="gone", detail=f"http {status}", final_url=final_url)
        if status >= 400:
            return PageFetch(error="error", detail=f"http {status}", final_url=final_url)
        return PageFetch(title=title[:500], text=text[:TEXT_CAP_CHARS], final_url=final_url)


# ---------- 一轮运行 ----------


@dataclass
class RunConfig:
    base: str
    token: str
    profile_dir: Path
    log_path: Path
    headless: bool
    ua_suffix: str
    executable_path: str
    ua_mode: str
    ua_string: str

    @classmethod
    def from_env(cls, env: dict[str, str] | None = None) -> "RunConfig":
        env = os.environ if env is None else env
        token = env.get("WIKI_FETCH_TOKEN", "").strip()
        if not token:
            raise ConfigError("缺 WIKI_FETCH_TOKEN（容器由 --env-file /etc/noda/wiki-fetch.env 注入）")
        ua_mode = env.get("WIKI_FETCH_UA", UA_REPLACE).strip().lower()
        if ua_mode not in (UA_REPLACE, UA_APPEND, UA_NATIVE):
            raise ConfigError(f"WIKI_FETCH_UA 只认 {UA_REPLACE} / {UA_APPEND} / {UA_NATIVE}，收到 {ua_mode}")
        return cls(
            base=env.get("NODA_API_BASE", DEFAULT_BASE),
            token=token,
            # 容器缺省：/tmp（一次性，--rm 即弃）；Mac 版语义仍可用同名变量覆盖
            profile_dir=Path(env.get("WIKI_FETCH_PROFILE_DIR", "/tmp/wiki-fetch-profile")),
            # 容器缺省：stdout（进 docker logs → 宿主 /var/log/noda-wiki-fetch.log）
            log_path=Path(env.get("WIKI_FETCH_LOG", "/dev/stdout")),
            headless=env.get("WIKI_FETCH_HEADLESS", "") == "1",
            # append 模式的后缀（Mac 版语义：置空 = 回退原生 UA）
            ua_suffix=env.get("WIKI_FETCH_UA_SUFFIX", TOOL_VERSION),
            executable_path=env.get("PLAYWRIGHT_EXECUTABLE_PATH", DEFAULT_CHROMIUM),
            ua_mode=ua_mode,
            # replace 模式的整串 UA（声明式 bot 身份；置空 = 回退原生 UA）
            ua_string=env.get("WIKI_FETCH_UA_STRING", DEFAULT_UA),
        )


@dataclass
class RunSummary:
    items: int = 0
    fetched: int = 0  # 取到正文并成功上送
    challenge: int = 0
    gone: int = 0
    fetch_error: int = 0
    api_error: int = 0  # 上送没成功（4xx / 5xx / 超时）；工具侧记失败、不重发
    # 单页异常崩溃（issue #715 同型）：逐页护栏接住后记台账继续；崩溃页也算取页失败
    # （fetch_error 含 crashed），台账单列供审计。
    crashed: int = 0
    crashed_pages: list[dict[str, str]] = field(default_factory=list)  # {"url","error"}：错误类 = 异常类名
    outcomes: dict[str, int] = field(default_factory=dict)

    def line(self) -> str:
        base = (
            f"本轮 {self.items} 条：取到并上送 {self.fetched}，挑战页 {self.challenge}，"
            f"源页下线 {self.gone}，取页失败 {self.fetch_error}，单页崩溃 {self.crashed}，"
            f"上送失败 {self.api_error}；"
            f"卡结局 {json.dumps(self.outcomes, ensure_ascii=False, sort_keys=True)}"
        )
        if self.crashed_pages:
            base += f"；崩溃页 {json.dumps(self.crashed_pages, ensure_ascii=False, sort_keys=True)}"
        return base


class JsonlLog:
    """运行日志（一行一条 JSON）。只允许 LOG_KEYS 里的键：正文永远不进来。"""

    def __init__(self, path: Path):
        self.path = path

    def write(self, **row: Any) -> None:
        assert set(row) <= LOG_KEYS, f"日志行带了不允许的键: {set(row) - LOG_KEYS}"
        if str(self.path) != "/dev/stdout":  # stdout 落 docker logs，不需要建目录
            self.path.parent.mkdir(parents=True, exist_ok=True)
        with self.path.open("a", encoding="utf-8") as f:
            f.write(json.dumps({"ts": now_iso(), **row}, ensure_ascii=False) + "\n")


def now_iso() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def wait_for_host(
    host: str,
    last_nav: dict[str, float],
    gap: float = HOST_GAP_SECONDS,
    clock: Callable[[], float] = time.monotonic,
    sleep: Callable[[float], None] = time.sleep,
) -> None:
    """同主机两次导航之间至少隔 gap 秒（进程内记账；不同主机不互相等）。"""
    last = last_nav.get(host)
    if last is not None:
        wait = gap - (clock() - last)
        if wait > 0:
            sleep(wait)


# ---------- 按主机 robots 间隔（issue #712） ----------


def parse_crawl_delay(text: str, *, tokens: tuple[str, ...] = ROBOTS_UA_TOKENS) -> float | None:
    """解析 robots.txt 全文，返回对本工具最适用组的 Crawl-delay 秒数；没有则 None。

    组语义（robots 标准）：连续 User-agent 行同组（多别名共享组规则）；Crawl-delay
    属于所在组、组内后值覆盖前值；新组开始（UA 行出现在规则行之后）后前组不外溢。
    选组：具名组含本工具 token（大小写不敏感）→ 用该组的结论（没写 Crawl-delay
    就是 None——具名组整体适用后 * 组不再看）；否则用 * 组；都没有 / 值不是正数
    （空、非数字、负数、0）→ None，调用方回退 HOST_GAP_SECONDS。
    """
    delays: dict[str, float | None] = {}
    agents: list[str] = []  # 当前组的 UA 名（小写）
    group_delay: float | None = None  # 当前组的 Crawl-delay
    saw_rule = False  # 自上一批 UA 行后是否见过规则行（区分「多别名」与「新组」）

    def flush() -> None:
        for name in agents:
            delays[name] = group_delay

    for raw in text.splitlines():
        line = raw.split("#", 1)[0].strip()  # 整行注释与行内注释都不算规则
        if not line or ":" not in line:
            continue
        field, _, value = line.partition(":")
        field = field.strip().lower()
        value = value.strip()
        if field == "user-agent":
            if saw_rule:  # 规则行之后又见 UA 行：前组收口，另起新组
                flush()
                agents, group_delay, saw_rule = [], None, False
            if value:
                agents.append(value.lower())
        elif field == "crawl-delay":
            saw_rule = True
            try:
                parsed = float(value)
            except ValueError:
                continue  # 异常值不覆盖组内已解析的合法值
            if parsed > 0:
                group_delay = parsed
        else:
            saw_rule = True  # disallow / allow / sitemap 等都算规则行
    flush()
    for token in tokens:
        if token in delays:
            return delays[token]
    return delays.get("*")


def _fetch_robots_text(host: str, timeout: float = ROBOTS_TIMEOUT_SECONDS) -> str | None:
    """拉 https://{host}/robots.txt 全文（自报 bot UA）；任何失败按无声明处理（None）。

    失败面（DNS/网络/4xx/5xx/CF 拦/超大文件）一律 None——robots 不可读只会让间隔
    回退 HOST_GAP_SECONDS，不会让节奏更激进。
    """
    req = urllib.request.Request(f"https://{host}/robots.txt")
    req.add_header("User-Agent", DEFAULT_UA)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            if resp.status != 200:
                return None
            return resp.read(ROBOTS_MAX_BYTES).decode("utf-8", errors="replace")
    except Exception:  # noqa: BLE001 - robots 取不到不是错误：回退缺省间隔
        return None


class HostGaps:
    """逐主机生效间隔（#712 AC①）：max(HOST_GAP_SECONDS, HOST_GAP_FLOORS[host],
    robots Crawl-delay)。

    robots.txt 每主机拉一次（resolve 进程内缓存）；fetch=None = 不读 robots 的
    退化位（单测/禁用语义，全部主机按缺省+下限表）。robots 只能放宽间隔、不能
    收紧——声明小于缺省/下限或缺声明时生效值就是对应下限（#863 起 Imperva 站
    的 FetchGap 义务由 HOST_GAP_FLOORS 承载）。
    """

    def __init__(
        self,
        base_gap: float = HOST_GAP_SECONDS,
        fetch: Callable[[str, float], str | None] | None = None,
        timeout: float = ROBOTS_TIMEOUT_SECONDS,
    ):
        self.base_gap = base_gap
        self.timeout = timeout
        self._fetch = fetch
        self._cache: dict[str, tuple[float | None, float]] = {}

    def resolve(self, host: str) -> tuple[float | None, float]:
        """（robots 声明的 Crawl-delay 或 None，生效间隔）。每主机只解析一次。"""
        if host not in self._cache:
            delay: float | None = None
            if self._fetch is not None:
                text = self._fetch(host, self.timeout)
                delay = parse_crawl_delay(text) if text else None
            floor = HOST_GAP_FLOORS.get(host, 0.0)
            self._cache[host] = (delay, max(self.base_gap, floor, delay or 0.0))
        return self._cache[host]

    def gap_for(self, host: str) -> float:
        return self.resolve(host)[1]


def robots_gaps() -> HostGaps:
    """生产装配位：真的去读 robots.txt（main / probe 用；单测 monkeypatch 这一缝）。"""
    return HostGaps(fetch=_fetch_robots_text)


def process_items(
    items: list[dict[str, Any]],
    api: ApiClient,
    fetcher: Fetcher,
    log: JsonlLog,
    clock: Callable[[], float] = time.monotonic,
    sleep: Callable[[float], None] = time.sleep,
    gaps: HostGaps | None = None,
) -> RunSummary:
    """逐条：解析本主机生效间隔 → 等主机间隔 → 取一页 → 上送（正文或失败上报）。

    gaps 缺省退化位（不读 robots，全部 2s）；生产入口 main() 传 robots_gaps()
    （#712）。每主机首条落一行 robots-gap 日志：声明值 crawlDelay + 生效值 gap
    （AC② 可观测；同主机后续页不重复记）。

    取页器抛异常（如 SPA 二次导航打断 evaluate 的「Execution context was destroyed」，
    issue #715 同型）只废掉那一页：记台账（url + 错误类）、按取页失败上报服务端，
    继续下一页。
    """
    summary = RunSummary(items=len(items))
    last_nav: dict[str, float] = {}
    gaps = gaps if gaps is not None else HostGaps()
    for it in items:
        url, purpose = it["url"], it["purpose"]
        host = urlsplit(url).hostname or ""
        crawl_delay, gap = gaps.resolve(host)
        if host not in last_nav:
            log.write(event="robots-gap", host=host, crawlDelay=crawl_delay, gap=gap)
        wait_for_host(host, last_nav, gap=gap, clock=clock, sleep=sleep)
        started = clock()
        last_nav[host] = started
        try:
            got = fetcher.fetch(url)
        except Exception as e:  # noqa: BLE001 - 单页护栏（#715 同型）：一页崩，整轮不崩
            summary.crashed += 1
            summary.crashed_pages.append({"url": url, "error": type(e).__name__})
            log.write(
                event="item", url=url, host=host, purpose=purpose, outcome="crashed",
                detail=f"{type(e).__name__}: {str(e)[:200]}", ms=int((clock() - started) * 1000),
            )
            got = PageFetch(error="error", detail=f"crashed {type(e).__name__}")
        if got.error:
            payload: dict[str, Any] = {"url": url, "purpose": purpose, "error": got.error}
        else:
            payload = {
                "url": url,  # 原样回传队列给的地址：服务端按它找卡（重定向后的地址不拿来顶替）
                "title": got.title,
                "text": got.text,
                "fetchedAt": now_iso(),
                "purpose": purpose,
            }
        try:
            status, body = api.ingest(payload)
        except TokenError:
            raise  # 令牌问题：停下，别把剩下的都打成失败
        except ApiUnavailable as e:
            summary.api_error += 1
            log.write(event="item", url=url, host=host, purpose=purpose, outcome="api-error", detail=str(e)[:300], ms=int((clock() - started) * 1000))
            continue
        error = (body or {}).get("error") if isinstance(body, dict) else None
        if status == 200:
            card_status = (body or {}).get("status", "?")
            reason = (body or {}).get("reason") or ""
            if got.error in ("challenge", "gone", "error"):
                outcome = f"reported:{got.error}"
                if got.error == "challenge":
                    summary.challenge += 1
                elif got.error == "gone":
                    summary.gone += 1
                else:
                    summary.fetch_error += 1
                summary.outcomes[outcome] = summary.outcomes.get(outcome, 0) + 1
            else:
                summary.fetched += 1
                summary.outcomes[card_status] = summary.outcomes.get(card_status, 0) + 1
                outcome = card_status
            log.write(event="item", url=url, host=host, purpose=purpose, outcome=outcome, status=card_status, reason=reason, detail=got.detail, ms=int((clock() - started) * 1000))
            continue
        # 非 2xx：工具侧记失败、继续下一条、不重发。504 时服务端已给卡补记退避。
        summary.api_error += 1
        outcome = "timeout" if status == 504 else f"api-{status}"
        log.write(event="item", url=url, host=host, purpose=purpose, outcome=outcome, detail=str(error or "")[:300], ms=int((clock() - started) * 1000))
    log.write(event="summary", summary=summary.line())
    return summary


def resolve_limit(requested: int | None, env: dict[str, str] | None = None) -> int:
    """本次运行的页数上限：命令行 > 环境变量 WIKI_FETCH_LIMIT > 默认 50；硬顶 100（#666）。"""
    env = os.environ if env is None else env
    raw = requested if requested is not None else int(env.get("WIKI_FETCH_LIMIT", DEFAULT_LIMIT) or DEFAULT_LIMIT)
    if raw < 1:
        raise ConfigError(f"上限必须是正整数，收到 {raw}")
    return min(raw, HARD_LIMIT)


def probe(url: str, cfg: RunConfig, gaps: HostGaps | None = None) -> int:
    """单页试取：打印标题、字数、开头与判定，不上送。"""
    host = urlsplit(url).hostname or ""
    gaps = gaps if gaps is not None else robots_gaps()
    crawl_delay, gap = gaps.resolve(host)  # AC②：生效间隔进报告（探针不做多页等待）
    with BrowserFetcher(
        cfg.profile_dir,
        headless=cfg.headless,
        ua_suffix=cfg.ua_suffix,
        executable_path=cfg.executable_path,
        ua_mode=cfg.ua_mode,
        ua_string=cfg.ua_string,
    ) as fx:
        got = fx.fetch(url)
    report = {
        "url": url,
        "finalUrl": got.final_url,
        "error": got.error,
        "detail": got.detail,
        "challenge": is_challenge(got.title, got.text),
        "title": got.title,
        "chars": len(got.text),
        "head": got.text[:300],
        # 该主机实际生效的 UA 模式与串（#711：进表主机可能与全局缺省不同）
        "uaMode": HOST_UA_MODES.get(host, cfg.ua_mode),
        "ua": fx._applied_ua,
        # 该主机生效间隔与其来源（#712 AC②）：crawlDelay=None = robots 无声明/取不到
        "crawlDelay": crawl_delay,
        "gap": gap,
    }
    print(json.dumps(report, ensure_ascii=False, indent=2))
    return 0 if not got.error else 3


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="noda 百科取页工具（服务端容器版：browser 模式源页面的取页与上送）")
    ap.add_argument("--limit", type=int, help=f"本次最多处理多少页（默认 {DEFAULT_LIMIT}，硬顶 {HARD_LIMIT}）")
    ap.add_argument("--dry-run", action="store_true", help="只拉队列看深度，不取页、不上送")
    ap.add_argument("--probe", metavar="URL", help="单页试取（看能否取到正文），不上送")
    ap.add_argument("--headless", action="store_true", help="无头运行（容器缺省即无头，兼容 Mac 版用法保留此开关）")
    args = ap.parse_args(argv)

    try:
        cfg = RunConfig.from_env()
        limit = resolve_limit(args.limit)
    except ConfigError as e:
        print(f"配置错误：{e}", file=sys.stderr)
        return 2
    if args.headless:
        cfg.headless = True

    if args.probe:
        try:
            return probe(args.probe, cfg)
        except Exception as e:  # noqa: BLE001 - 命令行入口：任何异常都要落成人话
            print(f"探针失败：{type(e).__name__}: {e}", file=sys.stderr)
            return 1

    api = ApiClient(cfg.base, cfg.token)
    log = JsonlLog(cfg.log_path)
    try:
        items, depth = api.queue(limit)
    except TokenError as e:
        print(f"令牌错误：{e}", file=sys.stderr)
        return 2
    except ApiUnavailable as e:
        print(f"接口不可用：{e}", file=sys.stderr)
        return 1
    print(
        f"取页队列：本次 {len(items)} 条（上限 {limit}）；深度 新候选 {depth.get('new', '?')} / "
        f"待复核 {depth.get('recheck', '?')} / 冷却中的源 {depth.get('cooling', '?')}"
    )
    log.write(event="queue", summary=f"items={len(items)} limit={limit} depth={json.dumps(depth, sort_keys=True)}")
    if args.dry_run or not items:
        return 0

    try:
        with BrowserFetcher(
            cfg.profile_dir,
            headless=cfg.headless,
            ua_suffix=cfg.ua_suffix,
            executable_path=cfg.executable_path,
            ua_mode=cfg.ua_mode,
            ua_string=cfg.ua_string,
        ) as fx:
            summary = process_items(items, api, fx, log, gaps=robots_gaps())
    except TokenError as e:
        print(f"令牌错误，本轮中止：{e}", file=sys.stderr)
        return 2
    print(summary.line())
    # issue #715 同型：整轮成功语义 = 至少取回一些页。单页崩溃不崩轮；但一页都没取回
    # （全崩 / 全 challenge / 全 gone / 全上送失败）时以非零退出，让调度面看见。
    return 0 if summary.fetched > 0 else 1


if __name__ == "__main__":
    sys.exit(main())
