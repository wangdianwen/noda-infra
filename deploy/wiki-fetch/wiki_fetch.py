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
其余（同主机间隔 ≥2s、挑战即停、正文不落盘、401 即停、退出码、
--dry-run/--probe 语义）与 Mac 版逐字一致。

用法（容器内）：
    python wiki_fetch.py                     # 拉队列 → 逐页取 → 上送（默认 50 页）
    python wiki_fetch.py --limit 20
    python wiki_fetch.py --dry-run           # 只拉队列看深度，不取页、不上送
    python wiki_fetch.py --probe <url>       # 单页试取：看能否取到正文，不上送

退出码：0 正常结束（含队列为空）；1 接口不可用 / 意外错误；2 令牌问题（该停就停）；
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
# 同主机两次导航之间的最小间隔（验收 AC7：每主机间隔 ≥2s）
HOST_GAP_SECONDS = 2.0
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
# append = Mac 版口径（原生串后追加 noda-wiki/1.0）。
UA_REPLACE = "replace"
UA_APPEND = "append"
DEFAULT_UA = "noda-bot/1.0 (+https://noda.co.nz)"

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
    {"ts", "event", "url", "host", "purpose", "outcome", "status", "reason", "detail", "ms", "summary"}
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
        # replace = 整串声明式 bot UA（缺省；headless 原生串带 HeadlessChrome
        # 字样会被 CF 403）；append = Mac 版口径（原生串后追加 noda-wiki/1.0）。
        if self.ua_mode == UA_APPEND and self.ua_suffix:
            native = self._page.evaluate("navigator.userAgent")
            cdp = self._ctx.new_cdp_session(self._page)
            cdp.send("Network.setUserAgentOverride", {"userAgent": f"{native} {self.ua_suffix}"})
            self._page.goto("about:blank")
        elif self.ua_mode == UA_REPLACE and self.ua_string:
            cdp = self._ctx.new_cdp_session(self._page)
            cdp.send("Network.setUserAgentOverride", {"userAgent": self.ua_string})
            self._page.goto("about:blank")
        return self

    def __exit__(self, *exc: object) -> None:
        try:
            if self._ctx is not None:
                self._ctx.close()
        finally:
            if getattr(self, "_pw", None) is not None:
                self._pw.stop()

    def fetch(self, url: str) -> PageFetch:
        from playwright.sync_api import Error as PlaywrightError, TimeoutError as PlaywrightTimeoutError

        try:
            resp = self._page.goto(url, wait_until="load", timeout=NAV_TIMEOUT_MS)
        except PlaywrightTimeoutError:
            return PageFetch(error="error", detail="navigation timeout", final_url=self._page.url)
        except PlaywrightError as e:
            return PageFetch(error="error", detail=type(e).__name__, final_url=self._page.url)
        status = resp.status if resp is not None else 0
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
        if ua_mode not in (UA_REPLACE, UA_APPEND):
            raise ConfigError(f"WIKI_FETCH_UA 只认 {UA_REPLACE} / {UA_APPEND}，收到 {ua_mode}")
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
    outcomes: dict[str, int] = field(default_factory=dict)

    def line(self) -> str:
        return (
            f"本轮 {self.items} 条：取到并上送 {self.fetched}，挑战页 {self.challenge}，"
            f"源页下线 {self.gone}，取页失败 {self.fetch_error}，上送失败 {self.api_error}；"
            f"卡结局 {json.dumps(self.outcomes, ensure_ascii=False, sort_keys=True)}"
        )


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


def process_items(
    items: list[dict[str, Any]],
    api: ApiClient,
    fetcher: Fetcher,
    log: JsonlLog,
    clock: Callable[[], float] = time.monotonic,
    sleep: Callable[[float], None] = time.sleep,
) -> RunSummary:
    """逐条：等主机间隔 → 取一页 → 上送（正文或失败上报）。令牌出问题就抛 TokenError 停下。"""
    summary = RunSummary(items=len(items))
    last_nav: dict[str, float] = {}
    for it in items:
        url, purpose = it["url"], it["purpose"]
        host = urlsplit(url).hostname or ""
        wait_for_host(host, last_nav, clock=clock, sleep=sleep)
        started = clock()
        last_nav[host] = started
        got = fetcher.fetch(url)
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


def probe(url: str, cfg: RunConfig) -> int:
    """单页试取：打印标题、字数、开头与判定，不上送。"""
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
        "uaMode": cfg.ua_mode,
        "ua": cfg.ua_string if cfg.ua_mode == UA_REPLACE else cfg.ua_suffix,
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
            summary = process_items(items, api, fx, log)
    except TokenError as e:
        print(f"令牌错误，本轮中止：{e}", file=sys.stderr)
        return 2
    print(summary.line())
    return 0


if __name__ == "__main__":
    sys.exit(main())
