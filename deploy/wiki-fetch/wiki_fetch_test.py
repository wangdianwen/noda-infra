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


def run(items, api, fetcher, tmp_path, clock=None):
    log = wf.JsonlLog(Path(tmp_path) / "wiki-fetch.log")
    summary = wf.process_items(
        items, api.client(), fetcher, log,
        clock=(clock or FakeClock()).now, sleep=(clock or FakeClock()).sleep,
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
    assert '"outcome": "api-400"' in lines[0] and "host not admitted" in lines[0]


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
    assert [r["event"] for r in rows] == ["item", "summary"]
    assert set(rows[0]) <= wf.LOG_KEYS
    assert rows[0]["outcome"] == "published" and rows[0]["url"] == item(1)["url"]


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
