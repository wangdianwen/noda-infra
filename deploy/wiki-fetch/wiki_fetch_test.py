"""百科取页工具的单测（issue #604，noda-apps 计划 D Task 8）。

不依赖 playwright：取页用假件；接口那部分起一个本地 http.server，走真实的 HTTP 路径。
真实浏览器的冒烟是手动的（不进 CI）：

    uv run python wiki_fetch.py --probe https://teara.govt.nz/en/new-zealand-in-brief
"""

import json
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

import pytest

import wiki_fetch as wf

SECRET_TEXT = "这一句是源页正文MARKER7a1，只应出现在请求体里，不应出现在任何日志行里。"
LONG_TEXT = "源页正文，讲押金怎么登记和退还。" * 300  # 远超 3000 字：不是挑战页


def item(n: int, host: str = "teara.govt.nz") -> dict[str, Any]:
    return {"url": f"https://{host}/en/page-{n}", "title": "", "purpose": "new", "attempts": 0}


def ok(text: str = LONG_TEXT) -> wf.PageFetch:
    return wf.PageFetch(title="Bond lodgement", text=text, final_url="x")


class FakeApi:
    """本地假 noda-api：可编排状态码，并记录收到的请求。"""

    def __init__(self, items: list[dict[str, Any]], ingest_status: Any = 200, queue_status: int = 200):
        self.items = items
        self.ingest_status = ingest_status
        self.queue_status = queue_status
        self.requests: list[tuple[str, str, str | None, Any]] = []
        outer = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args: Any) -> None:
                pass

            def _reply(self, status: int, doc: dict[str, Any]) -> None:
                body = json.dumps(doc).encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self) -> None:
                outer.requests.append(("GET", self.path, self.headers.get("Authorization"), None))
                if outer.queue_status == 200:
                    self._reply(200, {"items": outer.items, "queue": {"new": len(outer.items), "recheck": 0, "cooling": 0}})
                else:
                    self._reply(outer.queue_status, {"error": "unauthorized"})

            def do_POST(self) -> None:
                raw = self.rfile.read(int(self.headers.get("Content-Length") or 0))
                payload = json.loads(raw)
                outer.requests.append(("POST", self.path, self.headers.get("Authorization"), payload))
                status = outer.ingest_status(payload) if callable(outer.ingest_status) else outer.ingest_status
                if status == 200:
                    self._reply(200, {"id": "c1", "status": "published", "reason": "", "llmCalls": 2,
                                      "droppedFacts": 0, "deferred": False})
                else:
                    self._reply(status, {"error": {401: "unauthorized", 400: "host not admitted",
                                                   409: "state conflict", 504: "timeout"}.get(status, "boom")})

        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()

    @property
    def base(self) -> str:
        return f"http://127.0.0.1:{self.httpd.server_port}"

    def client(self, token: str = "sekrit") -> wf.ApiClient:
        return wf.ApiClient(self.base, token)

    def posts(self) -> list[dict[str, Any]]:
        return [r[3] for r in self.requests if r[0] == "POST"]

    def close(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()


@pytest.fixture
def api_factory():
    made: list[FakeApi] = []

    def make(items: list[dict[str, Any]], **kw: Any) -> FakeApi:
        api = FakeApi(items, **kw)
        made.append(api)
        return api

    yield make
    for api in made:
        api.close()


class FakeFetcher:
    """按顺序吐出预设结果的取页假件；同时充当 BrowserFetcher 的替身（上下文管理器）。"""

    def __init__(self, results: list[wf.PageFetch]):
        self.results = list(results)
        self.calls: list[str] = []

    def __enter__(self) -> "FakeFetcher":
        return self

    def __exit__(self, *exc: object) -> None:
        return None

    def fetch(self, url: str) -> wf.PageFetch:
        self.calls.append(url)
        return self.results.pop(0)


class FakeClock:
    """不走的钟：sleep 只记账并推进，不真等。"""

    def __init__(self) -> None:
        self.t = 1000.0
        self.sleeps: list[float] = []

    def now(self) -> float:
        return self.t

    def sleep(self, seconds: float) -> None:
        self.sleeps.append(seconds)
        self.t += seconds


def run(items, api, fetcher, tmp_path, clock=None, gaps=None):
    log = wf.JsonlLog(Path(tmp_path) / "wiki-fetch.log")
    summary = wf.process_items(
        items, api.client(), fetcher, log,
        clock=(clock or FakeClock()).now, sleep=(clock or FakeClock()).sleep,
        gaps=gaps,
    )
    return summary, log


# ---------- 节奏 ----------


def test_host_gap_waits_two_seconds_on_same_host(api_factory, tmp_path):
    clock = FakeClock()
    api = api_factory([])
    items = [item(1), item(2), item(3, host="netsafe.org.nz")]
    fx = FakeFetcher([ok(), ok(), ok()])
    run(items, api, fx, tmp_path, clock)
    # 同主机的第二条要等满 2 秒；换主机不用等
    assert len(clock.sleeps) == 1
    assert clock.sleeps[0] == pytest.approx(wf.HOST_GAP_SECONDS)
    assert fx.calls == [i["url"] for i in items]  # 顺序不变，每条都取


def test_host_gap_is_measured_from_previous_navigation(api_factory, tmp_path):
    clock = FakeClock()
    api = api_factory([])
    fx = FakeFetcher([ok(), ok()])

    class SlowFetcher(FakeFetcher):
        def fetch(self, url):
            clock.t += 1.4  # 这一页取了 1.4 秒
            return super().fetch(url)

    run([item(1), item(2)], api, SlowFetcher([ok(), ok()]), tmp_path, clock)
    assert clock.sleeps == pytest.approx([0.6])  # 只补差额


# ---------- 挑战页检测 ----------


@pytest.mark.parametrize(
    "title,text",
    [
        ("Just a moment...", "Enable JavaScript and cookies to continue"),
        ("Attention Required! | Cloudflare", "Please enable cookies."),
        ("Incapsula", "Request unsuccessful. Incapsula incident ID: 123-000"),
        ("Verifying you are human", "This may take a few seconds."),
    ],
)
def test_is_challenge_recognises_challenge_pages(title, text):
    assert wf.is_challenge(title, text) is True


@pytest.mark.parametrize(
    "title,text",
    [
        ("Bond lodgement", LONG_TEXT),
        ("Tenancy", "押金应在 23 个工作日内登记。" * 20),
    ],
)
def test_is_challenge_ignores_normal_pages(title, text):
    assert wf.is_challenge(title, text) is False


def test_is_challenge_ignores_marker_deep_in_a_long_page():
    # 长正文里出现同样字样（比如文章在引用这句话）不算挑战页
    assert wf.is_challenge("A history of the web", "正文。" * 400 + " Just a moment of your time.") is False


# ---------- 接口契约 ----------


def test_queue_request_carries_bearer_and_limit(api_factory):
    api = api_factory([item(1)])
    items, depth = api.client().queue(7)
    method, path, auth, _ = api.requests[-1]
    assert (method, auth) == ("GET", "Bearer sekrit")
    assert path == "/api/nearby/wiki/fetch-queue?limit=7"
    assert items == [item(1)]
    assert depth["new"] == 1


def test_success_posts_the_page_payload(api_factory, tmp_path):
    api = api_factory([])
    page = ok(text=LONG_TEXT + SECRET_TEXT)
    summary, _ = run([item(1)], api, FakeFetcher([page]), tmp_path)
    method, path, auth, body = api.requests[-1]
    assert (method, path, auth) == ("POST", "/api/nearby/wiki/ingest", "Bearer sekrit")
    assert set(body) == {"url", "title", "text", "fetchedAt", "purpose"}
    assert body["url"] == item(1)["url"]  # 原样回传队列给的地址
    assert body["text"] == page.text and body["title"] == "Bond lodgement"
    assert body["purpose"] == "new" and "T" in body["fetchedAt"]
    assert summary.fetched == 1 and summary.outcomes == {"published": 1}


@pytest.mark.parametrize(
    "page,error",
    [
        (wf.PageFetch(error="challenge", title="Just a moment...", text="Enable JavaScript and cookies to continue"), "challenge"),
        (wf.PageFetch(error="gone", detail="http 404"), "gone"),
        (wf.PageFetch(error="error", detail="navigation timeout"), "error"),
    ],
)
def test_fetch_failures_are_reported_without_text(api_factory, tmp_path, page, error):
    api = api_factory([])
    summary, _ = run([item(1)], api, FakeFetcher([page]), tmp_path)
    body = api.posts()[-1]
    assert set(body) == {"url", "purpose", "error"}
    assert body["error"] == error
    assert summary.fetched == 0
    assert summary.outcomes == {f"reported:{error}": 1}


def test_queue_401_is_a_token_error(api_factory):
    api = api_factory([], queue_status=401)
    with pytest.raises(wf.TokenError):
        api.client().queue(5)


def test_ingest_401_stops_the_run(api_factory, tmp_path):
    api = api_factory([], ingest_status=401)
    fx = FakeFetcher([ok(), ok(), ok()])
    with pytest.raises(wf.TokenError):
        run([item(1), item(2), item(3)], api, fx, tmp_path)
    assert len(fx.calls) == 1  # 令牌有问题：停下，不把剩下的都打成失败


def test_ingest_400_logs_failure_and_continues(api_factory, tmp_path):
    api = api_factory([], ingest_status=lambda p: 400 if p["url"].endswith("page-1") else 200)
    fx = FakeFetcher([ok(), ok()])
    summary, log = run([item(1), item(2)], api, fx, tmp_path)
    assert summary.api_error == 1 and summary.fetched == 1
    assert len(api.posts()) == 2 and fx.calls == [item(1)["url"], item(2)["url"]]
    lines = log.path.read_text(encoding="utf-8").splitlines()
    item_rows = [l for l in lines if '"event": "item"' in l]  # #712：首行是 robots-gap
    assert '"outcome": "api-400"' in item_rows[0] and "host not admitted" in item_rows[0]


def test_ingest_504_is_logged_as_timeout_and_not_resent(api_factory, tmp_path):
    api = api_factory([], ingest_status=504)
    summary, log = run([item(1)], api, FakeFetcher([ok()]), tmp_path)
    assert summary.api_error == 1 and len(api.posts()) == 1  # 不重发
    assert '"outcome": "timeout"' in log.path.read_text(encoding="utf-8")


# ---------- 日志纪律 ----------


def test_log_never_contains_page_text(api_factory, tmp_path):
    api = api_factory([])
    page = ok(text=LONG_TEXT + SECRET_TEXT)
    run([item(1)], api, FakeFetcher([page]), tmp_path)
    raw = (Path(tmp_path) / "wiki-fetch.log").read_text(encoding="utf-8")
    assert SECRET_TEXT not in raw and "MARKER7a1" not in raw
    rows = [json.loads(line) for line in raw.splitlines()]
    assert [r["event"] for r in rows] == ["robots-gap", "item", "summary"]  # #712：主机首条先记间隔
    assert all(set(r) <= wf.LOG_KEYS for r in rows)
    item_row = next(r for r in rows if r["event"] == "item")
    assert item_row["outcome"] == "published" and item_row["url"] == item(1)["url"]


def test_log_writer_refuses_unexpected_keys(tmp_path):
    log = wf.JsonlLog(Path(tmp_path) / "x.log")
    with pytest.raises(AssertionError):
        log.write(event="item", text="正文不该进来")


# ---------- 上限与配置 ----------


@pytest.mark.parametrize(
    "requested,env,want",
    [
        (None, {}, 50),
        (None, {"WIKI_FETCH_LIMIT": "20"}, 20),
        (None, {"WIKI_FETCH_LIMIT": "500"}, 100),  # 硬顶（服务端版：#666 服务端上限 100）
        (10, {"WIKI_FETCH_LIMIT": "20"}, 10),  # 命令行优先
        (500, {}, 100),  # 硬顶（服务端版：#666）
    ],
)
def test_limit_resolution(requested, env, want):
    assert wf.resolve_limit(requested, env) == want


def test_limit_must_be_positive():
    with pytest.raises(wf.ConfigError):
        wf.resolve_limit(0, {})


def test_config_requires_token():
    with pytest.raises(wf.ConfigError):
        wf.RunConfig.from_env({})
    cfg = wf.RunConfig.from_env({"WIKI_FETCH_TOKEN": " t "})
    assert cfg.token == "t" and cfg.base == wf.DEFAULT_BASE and cfg.ua_suffix == wf.TOOL_VERSION


def test_config_can_fall_back_to_native_ua():
    cfg = wf.RunConfig.from_env({"WIKI_FETCH_TOKEN": "t", "WIKI_FETCH_UA_SUFFIX": ""})
    assert cfg.ua_suffix == ""


# ---------- 整轮 ----------


def test_main_runs_a_whole_round(api_factory, tmp_path, monkeypatch):
    api = api_factory([item(1), item(2)])
    monkeypatch.setenv("WIKI_FETCH_TOKEN", "sekrit")
    monkeypatch.setenv("NODA_API_BASE", api.base)
    monkeypatch.setenv("WIKI_FETCH_LOG", str(Path(tmp_path) / "run.log"))
    monkeypatch.setattr(wf, "BrowserFetcher", lambda *a, **k: FakeFetcher([ok(), ok()]))
    monkeypatch.setattr(wf, "robots_gaps", lambda: wf.HostGaps())  # #712：单测不真拉 robots
    assert wf.main(["--limit", "2"]) == 0
    assert api.requests[0][1] == "/api/nearby/wiki/fetch-queue?limit=2"
    assert len(api.posts()) == 2


def test_main_dry_run_fetches_the_queue_only(api_factory, tmp_path, monkeypatch):
    api = api_factory([item(1)])
    monkeypatch.setenv("WIKI_FETCH_TOKEN", "sekrit")
    monkeypatch.setenv("NODA_API_BASE", api.base)
    monkeypatch.setenv("WIKI_FETCH_LOG", str(Path(tmp_path) / "run.log"))

    def boom(*a: Any, **k: Any) -> Any:
        raise AssertionError("dry-run 不该启动浏览器")

    monkeypatch.setattr(wf, "BrowserFetcher", boom)
    assert wf.main(["--dry-run"]) == 0
    assert [r[0] for r in api.requests] == ["GET"]


def test_main_without_token_exits_2(monkeypatch, tmp_path):
    monkeypatch.setenv("WIKI_FETCH_TOKEN", "")
    monkeypatch.setenv("WIKI_FETCH_LOG", str(Path(tmp_path) / "run.log"))
    assert wf.main([]) == 2


def test_main_stops_with_exit_2_on_queue_401(api_factory, tmp_path, monkeypatch):
    api = api_factory([], queue_status=401)
    monkeypatch.setenv("WIKI_FETCH_TOKEN", "wrong")
    monkeypatch.setenv("NODA_API_BASE", api.base)
    monkeypatch.setenv("WIKI_FETCH_LOG", str(Path(tmp_path) / "run.log"))
    assert wf.main([]) == 2


# ---------- 按主机 UA 模式（issue #711） ----------

# 容器内 headless chromium 的原生串形态（含 HeadlessChrome 字样）
NATIVE_UA = (
    "Mozilla/5.0 (X11; Linux aarch64) AppleWebKit/537.36 (KHTML, like Gecko) "
    "HeadlessChrome/140.0.7339.0 Safari/537.36"
)

# 8 台既有 browser 源（noda-apps wikisources.go 台账 Admitted=true 的 browser 行）
EXISTING_BROWSER_HOSTS = [
    "teara.govt.nz",
    "nzhistory.govt.nz",
    "getready.govt.nz",
    "netsafe.org.nz",
    "health.govt.nz",
    "civildefence.govt.nz",
    "fishandgame.org.nz",
    "legislation.govt.nz",
]


def ua_for(host: str, mode: str = "replace", **kw: Any) -> str | None:
    return wf.ua_for_host(
        host,
        table=kw.pop("table", wf.HOST_UA_MODES),
        default_mode=mode,
        native_ua=NATIVE_UA,
        **kw,
    )


def test_host_table_lists_only_preset_enabled_rows():
    """按主机 UA 配置表只落预置启用行（CCC hub + CKAN，#711）。

    CCC hub = native（UA 条件渲染：replace 与 append 都只出壳，2026-12-18 探针
    实测 30 字；只有纯原生串出全文）。CKAN = append（Imperva 拦 HTTP 但 browser
    通道可读、无 UA 条件渲染证据，按 AC② 字面形态落）。台账对应行在 noda-apps
    nearbydata/wikisources.go（UAMode 字段）——跨仓无自动对账，任一侧改动必须
    同步另一侧并在两侧注释里互相指路。
    """
    assert wf.HOST_UA_MODES == {
        "opendata-christchurchcity.hub.arcgis.com": wf.UA_NATIVE,
        "catalogue.data.govt.nz": wf.UA_APPEND,
    }


def test_ua_matrix_existing_hosts_keep_replace_bot_ua():
    """8 台既有 browser 源 + 未登记主机：维持缺省整串声明式 bot UA（零回归面）。"""
    for host in EXISTING_BROWSER_HOSTS + ["example.org", "www.govt.nz"]:
        assert ua_for(host) == wf.DEFAULT_UA


def test_ua_matrix_ckan_gets_native_plus_suffix():
    """CKAN（启用行）：原生 UA + noda-wiki/1.0 追加——表行覆盖全局缺省（replace）。"""
    expected = f"{NATIVE_UA} {wf.TOOL_VERSION}"
    assert ua_for("catalogue.data.govt.nz", mode="replace") == expected
    assert ua_for("catalogue.data.govt.nz", mode="append") == expected


def test_ua_matrix_ccc_hub_gets_pure_native():
    """CCC hub（启用行）：纯原生 UA 不覆盖——append 追加串也会触发它的条件渲染。"""
    assert ua_for("opendata-christchurchcity.hub.arcgis.com") is None
    assert ua_for("opendata-christchurchcity.hub.arcgis.com", mode="append") is None


def test_ua_matrix_native_mode_means_no_override():
    """native 模式 = 不做任何 UA 覆盖（纯原生串）——UA 条件渲染主机的降级位。"""
    table = {"opendata-christchurchcity.hub.arcgis.com": wf.UA_NATIVE}
    assert ua_for("opendata-christchurchcity.hub.arcgis.com", table=table) is None
    # 未进表主机不受影响
    assert ua_for("teara.govt.nz", table=table) == wf.DEFAULT_UA


def test_ua_matrix_empty_values_fall_back_to_native():
    """append 后缀置空 / replace 串置空都回退原生 UA（Mac 版既有语义）。"""
    assert ua_for("catalogue.data.govt.nz", ua_suffix="") is None
    assert ua_for("teara.govt.nz", ua_string="") is None


def test_ua_matrix_unknown_mode_is_a_config_error():
    with pytest.raises(wf.ConfigError):
        ua_for("teara.govt.nz", mode="bogus")


def test_runconfig_accepts_native_and_rejects_unknown_mode():
    cfg = wf.RunConfig.from_env({"WIKI_FETCH_TOKEN": "t", "WIKI_FETCH_UA": "native"})
    assert cfg.ua_mode == wf.UA_NATIVE
    with pytest.raises(wf.ConfigError):
        wf.RunConfig.from_env({"WIKI_FETCH_TOKEN": "t", "WIKI_FETCH_UA": "stealth"})


# ---------- 渲染等待（issue #711） ----------


class FakeRenderPage:
    """假页面：networkidle 可编排（立即达成 / 延时达成 / 永不），evaluate 按序吐 body 长度。"""

    def __init__(
        self,
        lengths: list[int],
        clock: "FakeClock | None" = None,
        idle: str = "ok",
        idle_after_s: float = 0.0,
        error_after: int | None = None,
    ):
        self.lengths = lengths
        self.clock = clock
        self.idle = idle
        self.idle_after_s = idle_after_s
        self.error_after = error_after
        self.polls = 0
        self.idle_calls: list[tuple[str, float]] = []

    def wait_for_load_state(self, state: str, timeout: float) -> None:
        self.idle_calls.append((state, timeout))
        if self.idle == "timeout":
            if self.clock is not None:
                self.clock.sleep(timeout / 1000)  # 真 playwright：等满 timeout 才抛
            raise RuntimeError(f"Timeout {timeout}ms exceeded")
        if self.clock is not None and self.idle_after_s:
            self.clock.sleep(self.idle_after_s)  # 真 playwright：静默达成前的真实耗时

    def evaluate(self, js: str) -> int:
        assert js == wf.RENDER_LEN_JS
        self.polls += 1
        if self.error_after is not None and self.polls > self.error_after:
            raise RuntimeError("Execution context was destroyed")
        return self.lengths[min(self.polls - 1, len(self.lengths) - 1)]


def wait_render(page: FakeRenderPage, clock: FakeClock, cap_ms: int = 60_000) -> list[float]:
    wf.wait_for_render(page, cap_ms=cap_ms, clock=clock.now, sleep=clock.sleep)
    return clock.sleeps


def test_render_wait_asks_networkidle_once_with_cap():
    clock = FakeClock()
    page = FakeRenderPage([1000], clock=clock)
    wait_render(page, clock, cap_ms=15_000)
    assert page.idle_calls == [("networkidle", 15_000)]


def test_render_wait_stops_after_two_stable_polls():
    """正文在 networkidle 时已齐（静态页）：连续两次无增长即收工，不等封顶。"""
    clock = FakeClock()
    page = FakeRenderPage([1000], clock=clock)
    wait_render(page, clock)
    assert page.polls == 3  # 首查 + 两次无增长确认


def test_render_wait_grows_then_stops():
    """增长 → 停：停稳后两次确认收工（networkidle 后仍在补漆的长页）。"""
    clock = FakeClock()
    page = FakeRenderPage([0, 3000, 8000, 10800], clock=clock)
    wait_render(page, clock)
    assert page.polls == 6


def test_render_wait_after_late_idle_full_content():
    """CCC hub 判例形态：内容 API ~10s 才回（networkidle 延时达成），正文取齐即收。"""
    clock = FakeClock()
    page = FakeRenderPage([699], clock=clock, idle="late", idle_after_s=10.3)
    wait_render(page, clock, cap_ms=15_000)
    assert page.polls == 3
    assert clock.t == 1000.0 + 10.3 + 3 * 0.5  # idle 耗时 + 三次轮询，未到封顶


def test_render_wait_does_not_stop_while_body_still_empty():
    """0 长度期间不得判稳（SPA boot 从 0 起步）：停稳规则只认正文出现之后。"""
    clock = FakeClock()
    page = FakeRenderPage([0], clock=clock)
    wait_render(page, clock, cap_ms=2000)
    assert page.polls == 4  # 2000ms 封顶 / 500ms 轮询：全程等待后降级，不提前放弃


def test_render_wait_degrades_on_idle_timeout_without_extra_polls():
    """永不静默的页（长信标）：networkidle 等满封顶 → 到点即降级，不再多轮询。"""
    clock = FakeClock()
    page = FakeRenderPage([30], clock=clock, idle="timeout")
    wait_render(page, clock, cap_ms=2000)
    assert page.polls == 0
    assert clock.t == 1000.0 + 2.0


def test_render_wait_degrades_silently_on_evaluate_error():
    """页面导航走 / 会话关闭等异常：静默降级（拿现有形态），不报错。"""
    clock = FakeClock()
    page = FakeRenderPage([500], clock=clock, error_after=2)
    wait_render(page, clock)  # 不抛
    assert page.polls == 3


def test_render_wait_respects_cap():
    """正文一直增长的长页：到封顶即收工，不无限等。"""
    clock = FakeClock()
    page = FakeRenderPage([1000, 2000, 3000, 4000, 5000, 6000, 7000, 8000], clock=clock)
    wait_render(page, clock, cap_ms=2000)
    assert page.polls == 4


# ---------- 取页路径桩：按主机 UA 切换 + 渲染等待挂接（issue #711） ----------


class FakeCdp:
    def __init__(self, events: list[tuple[str, str]]):
        self.events = events

    def send(self, method: str, params: dict[str, str]) -> None:
        assert method == "Network.setUserAgentOverride"
        self.events.append(("ua", params["userAgent"]))


class FakeResp:
    def __init__(self, status: int):
        self.status = status


class StubPage:
    """最小 page 桩：记录 goto 时序；正文够长（非挑战页）。"""

    def __init__(self, events: list[tuple[str, str]], status: int = 200):
        self.events = events
        self.status = status
        self.url = "https://stub/final"

    def goto(self, url: str, wait_until: str = "load", timeout: int = 0) -> FakeResp:
        self.events.append(("goto", url))
        return FakeResp(self.status)

    def title(self) -> str:
        return "Bond lodgement"

    def evaluate(self, js: str) -> str:
        return "源页正文。" * 200  # 远超挑战页阈值


def stub_fetcher(events: list[tuple[str, str]], status: int = 200) -> wf.BrowserFetcher:
    """不走 __enter__（不依赖 playwright）：手工铺内部状态后直接测 fetch 路径。"""
    fx = wf.BrowserFetcher(profile_dir=Path("/tmp/wiki-fetch-stub"))
    fx._native_ua = NATIVE_UA
    fx._cdp = FakeCdp(events)
    fx._page = StubPage(events, status=status)
    fx._applied_ua = wf.DEFAULT_UA  # 进场已按全局缺省（replace）铺好
    return fx


def test_fetch_switches_ua_per_host_before_each_navigation(monkeypatch):
    """teara（缺省 replace）→ CCC hub（表行 native）→ CKAN（表行 append）→ teara：
    UA 在每次导航前切到位；同模式连续页不重发覆盖。"""
    monkeypatch.setattr(wf, "wait_for_render", lambda page, **kw: None)
    events: list[tuple[str, str]] = []
    fx = stub_fetcher(events)
    urls = [
        "https://teara.govt.nz/en/a",
        "https://opendata-christchurchcity.hub.arcgis.com/content/b",
        "https://catalogue.data.govt.nz/dataset/c",
        "https://teara.govt.nz/en/d",
    ]
    for url in urls:
        got = fx.fetch(url)
        assert got.error == ""
    assert events == [
        ("goto", urls[0]),  # replace 已在效：不重发
        ("ua", NATIVE_UA),  # CCC hub = native：覆盖串撤回原生串
        ("goto", urls[1]),
        ("ua", f"{NATIVE_UA} {wf.TOOL_VERSION}"),  # CKAN = append
        ("goto", urls[2]),
        ("ua", wf.DEFAULT_UA),  # 回 teara：恢复缺省 bot 串
        ("goto", urls[3]),
    ]


def test_fetch_runs_render_wait_on_ok_status_only(monkeypatch):
    """渲染等待只在 2xx/3xx 后跑；4xx/410 直接取现有形态（gone 页等 8s 纯浪费）。"""
    waited: list[str] = []
    monkeypatch.setattr(wf, "wait_for_render", lambda page, **kw: waited.append("x"))
    events: list[tuple[str, str]] = []
    assert stub_fetcher(events, status=200).fetch("https://teara.govt.nz/en/a").error == ""
    assert stub_fetcher(events, status=404).fetch("https://teara.govt.nz/en/b").error == "gone"
    assert stub_fetcher(events, status=503).fetch("https://teara.govt.nz/en/c").error == "error"
    assert len(waited) == 1


def test_fetch_existing_hosts_outcomes_unchanged(monkeypatch):
    """8 台既有 browser 源回归面：UA 维持缺省 bot 串、正文照常抽出、无 error。"""
    monkeypatch.setattr(wf, "wait_for_render", lambda page, **kw: None)
    for host in EXISTING_BROWSER_HOSTS:
        events: list[tuple[str, str]] = []
        fx = stub_fetcher(events)
        got = fx.fetch(f"https://{host}/page")
        assert got.error == "" and "源页正文" in got.text
        assert events == [("goto", f"https://{host}/page")]  # UA 未被切换


# ---------- robots Crawl-delay 解析（issue #712） ----------

# 真实文件形态（2026-12-18 实拉）：CCC hub 是 * 组 + Crawl-delay: 60 + Sitemap 行；
# CKAN 是 * 组、Crawl-Delay: 10（大写 D、位于组尾 Disallow 之后）
CCC_ROBOTS = (
    "User-agent: *\n"
    "Crawl-delay: 60\n"
    "Disallow: /sites/\n"
    "Sitemap: https://opendata-christchurchcity.hub.arcgis.com/sitemap.xml\n"
)
CKAN_ROBOTS = (
    "User-agent: *\n"
    "Disallow: /dataset/rate/\n"
    "Disallow: /api/\n"
    "Crawl-Delay: 10\n"
)


@pytest.mark.parametrize(
    "text,want",
    [
        ("", None),  # 空文件 = 无声明
        (CCC_ROBOTS, 60.0),  # CCC hub 真实形态
        (CKAN_ROBOTS, 10.0),  # CKAN 真实形态（大小写不敏感、组尾也认）
        ("User-agent: *\nCrawl-delay: 60 # be nice\n", 60.0),  # 行内注释剥掉
        ("USER-AGENT: *\nCRAWL-DELAY: 30\n", 30.0),  # 字段大小写不敏感
        ("User-agent: *\nCrawl-delay:\n", None),  # 空值 = 无声明
        ("User-agent: *\nCrawl-delay: abc\n", None),  # 非数字 = 异常值降级
        ("User-agent: *\nCrawl-delay: -3\n", None),  # 负数 = 异常值降级
        ("User-agent: *\nCrawl-delay: 0\n", None),  # 0 = 没有意义的间隔
        ("User-agent: *\nCrawl-delay: 1.5\n", 1.5),  # 小数按声明认
        ("# 只有注释\n\n", None),  # 注释与空行不算规则
        ("User-agent: *\nDisallow: /\n", None),  # 没有 Crawl-delay 行
        ("garbage line without colon\n", None),  # 非法行跳过，不炸
    ],
)
def test_parse_crawl_delay(text, want):
    assert wf.parse_crawl_delay(text) == want


def test_parse_crawl_delay_named_group_wins_over_star():
    """具名组（本工具 token）优先于 * 组——robots 标准：匹配的具名组整体适用。"""
    text = "User-agent: noda-bot\nCrawl-delay: 5\nUser-agent: *\nCrawl-delay: 60\n"
    assert wf.parse_crawl_delay(text) == 5.0


def test_parse_crawl_delay_all_tool_tokens_recognised():
    """两个身份 token 都认（replace 串 noda-bot / append 后缀 noda-wiki）。"""
    assert wf.parse_crawl_delay("User-agent: noda-wiki\nCrawl-delay: 7\n") == 7.0


def test_parse_crawl_delay_named_group_without_delay_shadows_star():
    """具名组匹配上但没写 Crawl-delay → None（不偷看 * 组的 60——具名组整体适用）。"""
    text = "User-agent: noda-bot\nDisallow: /private/\nUser-agent: *\nCrawl-delay: 60\n"
    assert wf.parse_crawl_delay(text) is None


def test_parse_crawl_delay_multi_alias_group_shared():
    """连续 User-agent 行同组：多别名组共享组规则。"""
    text = "User-agent: noda-bot\nUser-agent: noda-wiki\nUser-agent: *\nCrawl-delay: 12\n"
    assert wf.parse_crawl_delay(text) == 12.0


def test_parse_crawl_delay_is_group_local():
    """Crawl-delay 只属于所在组：新组（无声明）开始后前组的值不外溢。"""
    text = "User-agent: *\nCrawl-delay: 60\nUser-agent: otherbot\nDisallow: /\n"
    assert wf.parse_crawl_delay(text, tokens=("otherbot",)) is None
    assert wf.parse_crawl_delay(text, tokens=("otherbot", "noda-bot")) is None


# ---------- 逐主机生效间隔矩阵（issue #712 AC①③） ----------


def make_gaps(table: dict[str, str | None], base: float = wf.HOST_GAP_SECONDS) -> wf.HostGaps:
    """假 robots 源：table[host] 缺键/None = robots 取不到（网络/4xx/CF 拦语义）。"""
    return wf.HostGaps(base_gap=base, fetch=lambda host, timeout: table.get(host))


def test_robots_gap_matrix_per_host():
    """逐主机生效矩阵：生效间隔 = max(HOST_GAP_SECONDS, 声明)；无声明/取不到维持 2s。"""
    table = {
        "opendata-christchurchcity.hub.arcgis.com": CCC_ROBOTS,  # 声明 60
        "catalogue.data.govt.nz": CKAN_ROBOTS,  # 声明 10
        "teara.govt.nz": "User-agent: *\nDisallow: /\n",  # robots 可读但无声明
        "netsafe.org.nz": None,  # robots 取不到
        "small.example": "User-agent: *\nCrawl-delay: 1\n",  # 声明 < 缺省
    }
    gaps = make_gaps(table)
    want = {
        "opendata-christchurchcity.hub.arcgis.com": 60.0,
        "catalogue.data.govt.nz": 10.0,
        "teara.govt.nz": wf.HOST_GAP_SECONDS,
        "netsafe.org.nz": wf.HOST_GAP_SECONDS,
        "small.example": wf.HOST_GAP_SECONDS,
    }
    for host, gap in want.items():
        crawl_delay, effective = gaps.resolve(host)
        assert effective == gap, host
    # 生效间隔永不低于缺省 2s：robots 只能放宽，不能收紧
    assert all(g >= wf.HOST_GAP_SECONDS for g in want.values())


def test_robots_gap_takes_max_with_base_gap():
    """base_gap 更大时仍取大者（HOST_GAP_SECONDS 是下限不是定值）。"""
    gaps = make_gaps({"a.example": CCC_ROBOTS}, base=90.0)
    crawl_delay, effective = gaps.resolve("a.example")
    assert crawl_delay == 60.0 and effective == 90.0


def test_host_gap_floor_enforced_when_robots_is_challenge_shell():
    """#863 按主机下限（FetchGap 跨仓对账）：tenancy 的 robots.txt 走 HTTP 通道是
    Incapsula 挑战壳（取不到声明），实现下限 10s 仍强制生效——间隔义务由台账行
    承载的形态在容器侧落地。"""
    gaps = make_gaps({"tenancy.govt.nz": None})  # 挑战壳=robots 取不到语义
    crawl_delay, effective = gaps.resolve("tenancy.govt.nz")
    assert crawl_delay is None
    assert effective == wf.HOST_GAP_FLOORS["tenancy.govt.nz"] == 10.0


def test_host_gap_floor_is_floor_not_ceiling():
    """#863 下限只收紧不放宽：robots 声明更小（5s）仍取下限 10s；声明更大（60s）
    按声明生效（robots 只能放宽的 #712 语义不被下限破坏）。"""
    smaller = make_gaps({"tenancy.govt.nz": "User-agent: *\nCrawl-delay: 5\n"})
    assert smaller.resolve("tenancy.govt.nz")[1] == 10.0
    larger = make_gaps({"tenancy.govt.nz": "User-agent: *\nCrawl-delay: 60\n"})
    assert larger.resolve("tenancy.govt.nz")[1] == 60.0
    # 无下限主机不受影响：robots 声明 5s 按声明放宽（#712 语义）
    plain = make_gaps({"other.example": "User-agent: *\nCrawl-delay: 5\n"})
    assert plain.resolve("other.example")[1] == 5.0


def test_robots_gap_fetches_once_per_host():
    """robots.txt 每主机只拉一次（进程内缓存）：多页同主机不重复请求。"""
    calls: list[str] = []

    def fetch(host: str, timeout: float) -> str | None:
        calls.append(host)
        return CCC_ROBOTS

    gaps = wf.HostGaps(fetch=fetch)
    host = "opendata-christchurchcity.hub.arcgis.com"
    assert gaps.gap_for(host) == 60.0
    assert gaps.gap_for(host) == 60.0
    assert calls == [host]


def test_robots_gap_disabled_fetch_is_pure_base():
    """fetch=None 退化位：不碰网络，全部主机按缺省（单测/禁用语义）。"""
    crawl_delay, gap = wf.HostGaps().resolve("teara.govt.nz")
    assert crawl_delay is None and gap == wf.HOST_GAP_SECONDS


# ---------- 逐主机间隔 × 一轮运行（issue #712 AC②③） ----------


def test_process_items_waits_crawl_delay_on_same_host(api_factory, tmp_path):
    """同主机第二页等满 robots 声明的 60s（CCC hub 形态——AC④ 的机制面）。"""
    clock = FakeClock()
    api = api_factory([])
    gaps = make_gaps({"opendata-christchurchcity.hub.arcgis.com": CCC_ROBOTS})
    fx = FakeFetcher([ok(), ok()])
    ccc = "opendata-christchurchcity.hub.arcgis.com"
    run([item(1, host=ccc), item(2, host=ccc)], api, fx, tmp_path, clock, gaps)
    assert clock.sleeps == [60.0]  # 首页不等，第二页等满 60


def test_process_items_mixed_hosts_wait_independently(api_factory, tmp_path):
    """CCC→CCC→CKAN→CKAN→CCC：各主机间隔各自记账、从该主机上次导航起算（换主机
    的时间也计入），换主机本身不等待。"""
    clock = FakeClock()
    api = api_factory([])
    gaps = make_gaps(
        {
            "opendata-christchurchcity.hub.arcgis.com": CCC_ROBOTS,
            "catalogue.data.govt.nz": CKAN_ROBOTS,
        }
    )
    ccc = "opendata-christchurchcity.hub.arcgis.com"
    ckan = "catalogue.data.govt.nz"
    hosts = [ccc, ccc, ckan, ckan, ccc]
    fx = FakeFetcher([ok() for _ in hosts])
    run([item(i, host=h) for i, h in enumerate(hosts)], api, fx, tmp_path, clock, gaps)
    # t=1000 起：item2 等 60 → t=1060；item4（CKAN 首条后 0s）等 10 → t=1070；
    # item5 距 CCC 上次导航（t=1060）已过 10s，补差额 50 → t=1120
    assert clock.sleeps == [60.0, 10.0, 50.0]


def test_process_items_existing_hosts_keep_two_second_gap(api_factory, tmp_path):
    """无声明主机回归面：退化位（fetch=None）下既有 2s 间隔行为零变化。"""
    clock = FakeClock()
    api = api_factory([])
    fx = FakeFetcher([ok(), ok(), ok()])
    run([item(1), item(2), item(3, host="netsafe.org.nz")], api, fx, tmp_path, clock, gaps=wf.HostGaps())
    assert clock.sleeps == [wf.HOST_GAP_SECONDS]


def test_process_items_logs_effective_gap_per_host(api_factory, tmp_path):
    """AC②：每主机首条落一行 robots-gap 日志（声明值 crawlDelay + 生效值 gap）。"""
    clock = FakeClock()
    api = api_factory([])
    gaps = make_gaps({"opendata-christchurchcity.hub.arcgis.com": CCC_ROBOTS, "teara.govt.nz": None})
    fx = FakeFetcher([ok() for _ in range(3)])
    ccc = "opendata-christchurchcity.hub.arcgis.com"
    items = [item(1, host=ccc), item(2, host=ccc), item(3, host="teara.govt.nz")]
    run(items, api, fx, tmp_path, clock, gaps)
    rows = [json.loads(line) for line in (Path(tmp_path) / "wiki-fetch.log").read_text().splitlines()]
    gap_rows = [r for r in rows if r["event"] == "robots-gap"]
    assert len(gap_rows) == 2  # 每主机一行；同主机第二页不重复
    by_host = {r["host"]: r for r in gap_rows}
    assert by_host[ccc]["crawlDelay"] == 60.0
    assert by_host[ccc]["gap"] == 60.0
    assert by_host["teara.govt.nz"]["crawlDelay"] is None
    assert by_host["teara.govt.nz"]["gap"] == wf.HOST_GAP_SECONDS


# ---------- probe 间隔可观测（issue #712 AC②） ----------


class StubProbeFetcher:
    """probe 的 BrowserFetcher 替身（不依赖 playwright）。"""

    _applied_ua = wf.DEFAULT_UA

    def __init__(self, *a: Any, **k: Any) -> None:
        pass

    def __enter__(self) -> "StubProbeFetcher":
        return self

    def __exit__(self, *exc: object) -> None:
        return None

    def fetch(self, url: str) -> wf.PageFetch:
        return wf.PageFetch(title="Bond lodgement", text=LONG_TEXT, final_url=url)


def test_probe_reports_effective_gap(monkeypatch, capsys):
    """probe JSON 报 crawlDelay（声明值）与 gap（生效值）字段——CCC hub 形态。"""
    monkeypatch.setattr(wf, "BrowserFetcher", StubProbeFetcher)
    cfg = wf.RunConfig.from_env({"WIKI_FETCH_TOKEN": "t"})
    gaps = make_gaps({"opendata-christchurchcity.hub.arcgis.com": CCC_ROBOTS})
    rc = wf.probe("https://opendata-christchurchcity.hub.arcgis.com/content/x", cfg, gaps=gaps)
    out = json.loads(capsys.readouterr().out)
    assert rc == 0
    assert out["crawlDelay"] == 60.0
    assert out["gap"] == 60.0


def test_probe_without_declaration_reports_base_gap(monkeypatch, capsys):
    """无声明主机：crawlDelay=None、gap=缺省 2s（观测面能区分两种来源）。"""
    monkeypatch.setattr(wf, "BrowserFetcher", StubProbeFetcher)
    cfg = wf.RunConfig.from_env({"WIKI_FETCH_TOKEN": "t"})
    rc = wf.probe("https://teara.govt.nz/en/x", cfg, gaps=wf.HostGaps())
    out = json.loads(capsys.readouterr().out)
    assert rc == 0
    assert out["crawlDelay"] is None
    assert out["gap"] == wf.HOST_GAP_SECONDS


# ---------- main 装配（issue #712 AC① 装配面） ----------


def test_main_wires_robots_gaps_into_the_run(api_factory, tmp_path, monkeypatch):
    """生产入口装配 robots_gaps()：main 路径若落退化位，本测试红。"""
    api = api_factory([item(1)])
    monkeypatch.setenv("WIKI_FETCH_TOKEN", "sekrit")
    monkeypatch.setenv("NODA_API_BASE", api.base)
    monkeypatch.setenv("WIKI_FETCH_LOG", str(Path(tmp_path) / "run.log"))
    monkeypatch.setattr(wf, "BrowserFetcher", lambda *a, **k: FakeFetcher([ok()]))
    sentinel = wf.HostGaps(fetch=lambda host, timeout: CCC_ROBOTS)  # teara 也得 60
    monkeypatch.setattr(wf, "robots_gaps", lambda: sentinel)
    assert wf.main(["--limit", "1"]) == 0  # 单条首页：不触发任何 sleep
    rows = [json.loads(l) for l in (Path(tmp_path) / "run.log").read_text().splitlines()]
    assert any(r.get("event") == "robots-gap" and r.get("gap") == 60.0 for r in rows)


# ---------- 单页护栏（issue #715 同型：noda-apps ops/wiki-fetch 已落，此处对齐） ----------


class ExecutionContextDestroyed(Exception):
    """模拟 SPA 二次导航打断 page.evaluate 时从取页器冒出的异常（issue #715）。"""


class CrashyFetcher(FakeFetcher):
    """指定 url 一律崩（提取被打断），其余页照常吐预设结果。"""

    def __init__(self, results: list[wf.PageFetch], crash_url: str, exc: Exception):
        super().__init__(results)
        self.crash_url = crash_url
        self.exc = exc

    def fetch(self, url: str) -> wf.PageFetch:
        self.calls.append(url)
        if url == self.crash_url:
            raise self.exc
        return self.results.pop(0)


class AllCrashFetcher:
    """每一页都崩的取页假件（整轮全失败的极端面）。"""

    def __init__(self, exc: Exception):
        self.exc = exc
        self.calls: list[str] = []

    def __enter__(self) -> "AllCrashFetcher":
        return self

    def __exit__(self, *exc: object) -> None:
        return None

    def fetch(self, url: str) -> wf.PageFetch:
        self.calls.append(url)
        raise self.exc


CRASH_MSG = "Execution context was destroyed, most likely because of a navigation"


def test_single_page_crash_does_not_kill_the_round(api_factory, tmp_path):
    # SPA 二次导航打断提取：只废掉那一页，其余页照常取回、上送
    api = api_factory([])
    crash_url = item(2)["url"]
    fx = CrashyFetcher([ok(), ok()], crash_url, ExecutionContextDestroyed(CRASH_MSG))
    summary, _ = run([item(1), item(2), item(3)], api, fx, tmp_path)
    assert fx.calls == [i["url"] for i in [item(1), item(2), item(3)]]  # 崩了也继续下一页
    assert summary.fetched == 2
    assert summary.crashed == 1
    # 崩溃页按取页失败上报服务端（error="error"，服务端照常收到并退避），不吞掉
    posts = api.posts()
    assert len(posts) == 3
    assert posts[1] == {"url": crash_url, "purpose": "new", "error": "error"}
    assert summary.outcomes.get("reported:error") == 1


def test_spa_crash_is_contained_in_browser_fetcher_fetch_loop(api_factory, tmp_path, monkeypatch):
    # 走真实 BrowserFetcher.fetch + 假 page：evaluate 中途抛异常冒泡出 fetch，被逐页护栏接住。
    # infra 版 fetch 面：goto 前有 _set_ua_for、goto 后有 wait_for_render——前者手动铺内部
    # 状态（stub_fetcher 同款），后者按既有桩惯例 monkeypatch 掉。
    api = api_factory([])

    class CrashyStubPage(StubPage):
        """evaluate 阶段在指定页崩（SPA 二次导航打断）。"""

        def __init__(self, events: list[tuple[str, str]], crash_url: str):
            super().__init__(events)
            self.crash_url = crash_url
            self.current = ""

        def goto(self, url: str, wait_until: str = "load", timeout: int = 0) -> FakeResp:
            self.current = url
            return super().goto(url, wait_until, timeout)

        def evaluate(self, js: str) -> str:
            if self.current == self.crash_url:
                raise ExecutionContextDestroyed(CRASH_MSG)
            return super().evaluate(js)

    events: list[tuple[str, str]] = []
    fx = wf.BrowserFetcher(profile_dir=Path("/tmp/wiki-fetch-stub"))
    fx._native_ua = NATIVE_UA
    fx._cdp = FakeCdp(events)
    fx._page = CrashyStubPage(events, item(2)["url"])
    fx._applied_ua = wf.DEFAULT_UA
    monkeypatch.setattr(wf, "wait_for_render", lambda page, **kw: None)
    summary, _ = run([item(1), item(2), item(3)], api, fx, tmp_path)
    assert summary.fetched == 2
    assert summary.crashed == 1
    assert [p["url"] for p in api.posts()] == [i["url"] for i in [item(1), item(2), item(3)]]


def test_crash_ledger_lands_in_report(api_factory, tmp_path):
    # 失败页清单可审计：台账（url + 错误类 + 计数）进 summary 行与运行日志
    api = api_factory([])
    crash_url = item(2)["url"]
    fx = CrashyFetcher([ok(), ok()], crash_url, ExecutionContextDestroyed(CRASH_MSG))
    summary, log = run([item(1), item(2), item(3)], api, fx, tmp_path)
    assert summary.crashed_pages == [{"url": crash_url, "error": "ExecutionContextDestroyed"}]
    line = summary.line()
    assert "单页崩溃 1" in line
    assert crash_url in line and "ExecutionContextDestroyed" in line
    rows = [json.loads(x) for x in log.path.read_text(encoding="utf-8").splitlines()]
    crashed_rows = [r for r in rows if r.get("outcome") == "crashed"]
    assert len(crashed_rows) == 1
    assert crashed_rows[0]["url"] == crash_url
    assert "ExecutionContextDestroyed" in crashed_rows[0]["detail"]
    assert set(crashed_rows[0]) <= wf.LOG_KEYS  # 日志纪律：崩了也不许把正文带出来
    summary_rows = [r for r in rows if r["event"] == "summary"]
    assert crash_url in summary_rows[-1]["summary"]


def test_all_pages_crash_counts_every_page(api_factory, tmp_path):
    api = api_factory([])
    fx = AllCrashFetcher(ExecutionContextDestroyed(CRASH_MSG))
    summary, _ = run([item(1), item(2)], api, fx, tmp_path)
    assert summary.fetched == 0
    assert summary.crashed == 2
    assert [e["url"] for e in summary.crashed_pages] == [item(1)["url"], item(2)["url"]]
    assert len(api.posts()) == 2  # 每一页的失败都上报了服务端


def test_main_all_pages_crash_exits_nonzero(api_factory, tmp_path, monkeypatch):
    # 整轮成功语义 = 至少取回一些页；全崩时非零退出，让调度面看见。
    # 两页分属不同主机：不触发真实 2s 间隔 sleep。
    api = api_factory([item(1), item(2, host="netsafe.org.nz")])
    monkeypatch.setenv("WIKI_FETCH_TOKEN", "sekrit")
    monkeypatch.setenv("NODA_API_BASE", api.base)
    monkeypatch.setenv("WIKI_FETCH_LOG", str(Path(tmp_path) / "run.log"))
    monkeypatch.setattr(wf, "BrowserFetcher", lambda *a, **k: AllCrashFetcher(ExecutionContextDestroyed(CRASH_MSG)))
    monkeypatch.setattr(wf, "robots_gaps", lambda: wf.HostGaps())
    assert wf.main(["--limit", "2"]) != 0


def test_main_partial_crash_still_exits_zero(api_factory, tmp_path, monkeypatch):
    # 部分失败仍算整轮成功：崩一页、取回一页 → exit 0
    api = api_factory([item(1), item(2, host="netsafe.org.nz")])
    monkeypatch.setenv("WIKI_FETCH_TOKEN", "sekrit")
    monkeypatch.setenv("NODA_API_BASE", api.base)
    monkeypatch.setenv("WIKI_FETCH_LOG", str(Path(tmp_path) / "run.log"))
    monkeypatch.setattr(wf, "BrowserFetcher", lambda *a, **k: CrashyFetcher([ok()], item(1)["url"], ExecutionContextDestroyed(CRASH_MSG)))
    monkeypatch.setattr(wf, "robots_gaps", lambda: wf.HostGaps())
    assert wf.main(["--limit", "2"]) == 0
    assert api.posts()[0] == {"url": item(1)["url"], "purpose": "new", "error": "error"}
    assert len(api.posts()) == 2
