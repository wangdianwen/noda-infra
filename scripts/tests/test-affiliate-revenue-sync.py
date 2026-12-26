#!/usr/bin/env python3
"""test-affiliate-revenue-sync.py — affiliate_revenue_sync.py 逻辑单测
（#720 分项 A 验收口径；不连真库、不出网）。

跑法：
    python3 scripts/tests/test-affiliate-revenue-sync.py

覆盖：
- TOTP RFC 6238 Appendix B SHA-1 测试向量（6 位码=RFC 8 位值尾 6 位：
  mod 10^8 再 mod 10^6 ≡ mod 10^6）
- TOTP 窗口末尾避让（remaining<5s 取下一窗口码）
- TOTP secret 空格/大小写容忍
- last_completed_month 上一完成月口径（UTC 月首减一法；NZST 08:05 调度
  时刻跨月边界含元旦）
- parse_money / parse_count 解析与硬失败（绝不猜数）
- upsert_sql 幂等语句拼装（ON CONFLICT 键/value=EXCLUDED/月首日/零值落行/
  重复调用同语句）
- usd_nzd_month_end 月末日推算（含闰年/12 月；urlopen 打桩不出网）与
  无汇率硬失败
- PoliteGate 限速间隔
"""

from __future__ import annotations

import importlib.util
import io
import sys
import time
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from types import SimpleNamespace

SCRIPT = Path(__file__).resolve().parent.parent / "affiliate_revenue_sync.py"
spec = importlib.util.spec_from_file_location("affiliate_revenue_sync", SCRIPT)
mod = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = mod  # dataclass 处理需按 __module__ 回查 sys.modules
spec.loader.exec_module(mod)

PASS = 0
FAIL: list[str] = []


def check(name: str, cond: bool, detail: str = "") -> None:
    global PASS
    if cond:
        PASS += 1
        print(f"  ok  {name}")
    else:
        FAIL.append(name)
        print(f"  FAIL {name} {detail}")


def expect_sync_error(name: str, fn, *args) -> None:
    try:
        fn(*args)
    except mod.SyncError:
        check(name, True)
        return
    except Exception as exc:  # noqa: BLE001
        check(name, False, f"抛了 {type(exc).__name__}: {exc}（应为 SyncError）")
        return
    check(name, False, "未抛 SyncError")


# ------------------------------------------------------------ TOTP ----
print("[TOTP RFC 6238 Appendix B SHA-1 向量]")
SECRET_20B = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"  # ASCII "12345678901234567890"
RFC6238_SHA1 = [
    (59, "94287082"),
    (1111111109, "07081804"),
    (1111111111, "14050471"),
    (1234567890, "89005924"),
    (2000000000, "69279037"),
    (20000000000, "65353130"),
]
for at, want8 in RFC6238_SHA1:
    got = mod.totp_code(SECRET_20B, at=float(at))
    want6 = want8[-6:]  # mod 10^8 → mod 10^6 = mod 10^6（尾 6 位）
    check(f"T={at} → {want6}", got == want6, f"got={got}")

print("[TOTP secret 空格/小写容忍]")
spaced = "gezd gnbv gy3t qojq gezd gnbv gy3t qojq"
check("空格+小写同码",
      mod.totp_code(spaced, at=59.0) == mod.totp_code(SECRET_20B, at=59.0))

print("[TOTP 窗口末尾避让 remaining<5s → 下一窗口码]")
# now=2996：窗口内剩余 4s（<5）→ 应取窗口 100（at=3001）的码而非 99 的
EDGE_NOW = 2996.0
real_time = mod.time.time
try:
    mod.time.time = lambda: EDGE_NOW
    code_shifted = mod.totp_code(SECRET_20B)
finally:
    mod.time.time = real_time
code_next = mod.totp_code(SECRET_20B, at=3001.0)
code_same_window = mod.totp_code(SECRET_20B, at=2996.0)
check("边尾取下一窗口码", code_shifted == code_next,
      f"got={code_shifted} next={code_next}")
check("下一窗口码与当前窗口码不同（计数器确实翻转）",
      code_next != code_same_window,
      f"next={code_next} same={code_same_window}")

# ---------------------------------------------- last_completed_month ----
print("[last_completed_month 上一完成月（UTC 月首减一法）]")
CASES = [
    (datetime(2026, 12, 20, 5, 0, tzinfo=timezone.utc), "2026-11"),
    (datetime(2026, 1, 1, 0, 0, 30, tzinfo=timezone.utc), "2025-12"),  # 元旦 00:00Z
    (datetime(2026, 3, 1, 0, 0, tzinfo=timezone.utc), "2026-02"),
    (datetime(2027, 1, 1, 13, 59, tzinfo=timezone.utc), "2026-12"),
    # launchd 08:05 NZDT = 前日 19:05Z：跨月首日仍指上月
    (datetime(2026, 11, 30, 19, 5, tzinfo=timezone.utc), "2026-10"),
    (datetime(2026, 12, 31, 19, 5, tzinfo=timezone.utc), "2026-11"),
]
for dt, want in CASES:
    got = mod.last_completed_month(dt)
    check(f"{dt.isoformat()} → {want}", got == want, f"got={got}")

# ------------------------------------------------- parse_money/count ----
print("[parse_money / parse_count]")
check("US$1,234.56", mod.parse_money("US$1,234.56") == 1234.56)
check("NZ$1,234", mod.parse_money("NZ$1,234") == 1234.0)
check("1,234.56", mod.parse_money("1,234.56") == 1234.56)
check("US$0.00（零收入可读）", mod.parse_money("US$0.00") == 0.0)
expect_sync_error("parse_money 空=硬失败", mod.parse_money, "")
expect_sync_error("parse_money 非数=硬失败", mod.parse_money, "N/A")
check("count 1,234", mod.parse_count("1,234") == 1234)
check("count 0", mod.parse_count("0") == 0)
expect_sync_error("count 空=硬失败", mod.parse_count, "")

# ------------------------------------------------------- upsert_sql ----
print("[upsert_sql 幂等语句]")
rows = [
    (mod.METRIC_GYG_COMMISSION, 123.456),
    (mod.METRIC_GYG_BOOKINGS, 7.0),
    (mod.METRIC_VIATOR_COMMISSION, 0.0),
    (mod.METRIC_VIATOR_BOOKINGS, 3.0),
]
sql = mod.upsert_sql("2026-11", rows)
check("ON CONFLICT 键=(site,metric,metric_date)",
      "ON CONFLICT (site, metric, metric_date) DO UPDATE" in sql)
check("冲突覆盖 value=EXCLUDED.value",
      "value = EXCLUDED.value" in sql)
check("冲突覆盖 fetched_at=now()", "fetched_at = now();" in sql)
check("metric_date=代表月首日", "DATE '2026-11-01'" in sql)
check("佣金 NZD 两位小数",
      "('noda', 'affiliate_gyg_commission_month_nzd', DATE '2026-11-01', 123.46)" in sql)
check("订单数整数",
      "('noda', 'affiliate_gyg_bookings_month', DATE '2026-11-01', 7)" in sql)
check("零收入佣金落行 0.00",
      "('noda', 'affiliate_viator_commission_month_nzd', DATE '2026-11-01', 0.00)" in sql)
check("site 全部 'noda'", sql.count("('noda',") == 4)
sql2 = mod.upsert_sql("2026-11", rows)
check("重复调用同语句（幂等可重跑）", sql == sql2)
check("目标表 ops_metrics",
      sql.startswith("INSERT INTO ops_metrics (site, metric, metric_date, value) VALUES"))

# -------------------------------------------------- usd_nzd_month_end ----
print("[usd_nzd_month_end 月末日推算（urlopen 打桩，不出网）]")


class _FakeResp(io.BytesIO):
    """最小 context-manager 响应（urlopen 打桩用）。"""

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False


def _stub_urlopen(captured: list[str], payload: bytes):
    def fake(url, timeout=0):  # noqa: ARG001
        captured.append(str(url))
        return _FakeResp(payload)
    return fake


real_urlopen = mod.urllib.request.urlopen
try:
    captured: list[str] = []
    mod.urllib.request.urlopen = _stub_urlopen(
        captured, b'{"rates":{"NZD":1.7123},"date":"2026-11-30"}')
    rate, d = mod.usd_nzd_month_end("2026-11")
    check("2026-11 月末=11-30", captured and "2026-11-30" in captured[-1],
          captured[-1] if captured else "无请求")
    check("汇率解析", rate == 1.7123 and d == "2026-11-30")

    mod.urllib.request.urlopen = _stub_urlopen(
        captured, b'{"rates":{"NZD":1.9},"date":"2025-02-28"}')
    mod.usd_nzd_month_end("2025-02")
    check("平年 2 月末=02-28", "2025-02-28" in captured[-1])
    mod.usd_nzd_month_end("2024-02")
    check("闰年 2 月末=02-29", "2024-02-29" in captured[-1])
    mod.usd_nzd_month_end("2026-12")
    check("12 月末=12-31", "2026-12-31" in captured[-1])

    mod.urllib.request.urlopen = _stub_urlopen(
        captured, b'{"rates":{},"date":"2026-11-30"}')
    expect_sync_error("无 NZD 汇率=硬失败", mod.usd_nzd_month_end, "2026-11")

    def _boom(url, timeout=0):  # noqa: ARG001
        raise OSError("network down")
    mod.urllib.request.urlopen = _boom
    expect_sync_error("网络失败=硬失败", mod.usd_nzd_month_end, "2026-11")
finally:
    mod.urllib.request.urlopen = real_urlopen

# ------------------------------------------------------- PoliteGate ----
print("[PoliteGate 限速]")
gate = mod.PoliteGate(0.05)
t0 = time.monotonic()
gate.wait()
gate.wait()
gap = time.monotonic() - t0
check("两次动作间隔 ≥ min_interval", gap >= 0.05, f"gap={gap:.3f}s")

# ------------------------------------------------- tg_alert 重试 ----
# 2026-12-21 08:05 launchd 班实证：单发被瞬时 Errno 54 Connection reset
# 吞掉（WARN TG 告警发送失败）→ 加 3 次线性退避重试，全败才放弃。
print("[tg_alert 重试]")
real_sleep, real_urlopen_tg = time.sleep, mod.urllib.request.urlopen
real_tg_env, real_polite_wait = mod.load_tg_env, mod.POLITE.wait
try:
    mod.load_tg_env = lambda: ("tok", "chat")
    mod.POLITE.wait = lambda: None
    sleeps: list[float] = []
    time.sleep = lambda s: sleeps.append(s)

    tg_state = {"n": 0}

    def _flaky(req, timeout=0):  # noqa: ARG001
        tg_state["n"] += 1
        if tg_state["n"] < 3:
            raise OSError("[Errno 54] Connection reset by peer")
        return _FakeResp(b"{}")

    calls: list[int] = []
    mod.urllib.request.urlopen = lambda req, timeout=0: (
        calls.append(1), _flaky(req, timeout))[1]
    mod.tg_alert("测试：前两次抖动第三次成功")
    check("抖动后第 3 次送达", len(calls) == 3, f"calls={len(calls)}")
    check("线性退避 2s+4s", sleeps == [2.0, 4.0], f"sleeps={sleeps}")

    def _always_reset(req, timeout=0):  # noqa: ARG001
        calls.append(1)
        raise OSError("[Errno 54] Connection reset by peer")

    calls.clear()
    mod.urllib.request.urlopen = _always_reset
    try:
        mod.tg_alert("测试：三次全败不抛异常")
        check("全败=放弃且不阻断", len(calls) == 3, f"calls={len(calls)}")
    except Exception as exc:  # noqa: BLE001
        check("全败=放弃且不阻断", False, f"异常外泄: {exc}")

    mod.load_tg_env = lambda: None
    calls.clear()
    mod.tg_alert("测试：通道未配置零请求")
    check("通道未配置=零请求不阻断", calls == [], f"calls={len(calls)}")
finally:
    time.sleep = real_sleep
    mod.urllib.request.urlopen = real_urlopen_tg
    mod.load_tg_env = real_tg_env
    mod.POLITE.wait = real_polite_wait

# ------------------------------------------- safe_inner_text SVG 防护 ----
# 2026-12-21 Viator performance-trends 探针实证：[class*=filter] 命中 SVG
# 节点 inner_text 抛 "Node is not an HTMLElement" 把整轮 dump 炸掉。
print("[safe_inner_text SVG 防护]")


class _SvgNode:
    def inner_text(self):
        raise Exception("Node is not an HTMLElement")


class _HtmlNode:
    def inner_text(self):
        return "Gross Commission $0.00"


check("SVG 节点=空串不炸", mod.safe_inner_text(_SvgNode()) == "")
check("普通元素=正常取文",
      mod.safe_inner_text(_HtmlNode()) == "Gross Commission $0.00")

# ------------------------------------------------- month_range ----
# 2026-12-21 接续：Viator 日期控件交互需要目标月的日历头/月初/月末标签与
# 天数（en-US 界面口径硬编码，不依赖 locale）。
print("[month_range 月窗标签换算]")
r_nov = mod.month_range("2026-11")
check("2026-11 label=November 2026", r_nov.label == "November 2026",
      f"got={r_nov.label!r}")
check("2026-11 start_label=Nov 1, 2026", r_nov.start_label == "Nov 1, 2026",
      f"got={r_nov.start_label!r}")
check("2026-11 end_label=Nov 30, 2026", r_nov.end_label == "Nov 30, 2026",
      f"got={r_nov.end_label!r}")
check("2026-11 days=30", r_nov.days == 30)
r_feb_leap = mod.month_range("2024-02")
check("闰年 2024-02 days=29",
      r_feb_leap.days == 29 and r_feb_leap.end_label == "Feb 29, 2024",
      f"days={r_feb_leap.days} end={r_feb_leap.end_label!r}")
r_feb = mod.month_range("2025-02")
check("平年 2025-02 days=28",
      r_feb.days == 28 and r_feb.end_label == "Feb 28, 2024".replace("2024", "2025"),
      f"days={r_feb.days} end={r_feb.end_label!r}")
r_dec = mod.month_range("2026-12")
check("12 月 days=31", r_dec.days == 31 and r_dec.label == "December 2026")
r_jan = mod.month_range("2027-01")
check("次年 1 月 label=January 2027", r_jan.label == "January 2027")
expect_sync_error("月份越界=硬失败", mod.month_range, "2026-13")
expect_sync_error("月份非数=硬失败", mod.month_range, "2026-ab")

# ------------------------------------------- window_applied ----
# 触发器回读两种实证词形：长形（双日期）+ 短形（en dash 区间，预设项词形）；
# NBSP 归一。
print("[window_applied 窗体生效判定]")
check("长形双日期命中",
      mod.window_applied("Nov 1, 2026 Nov 30, 2026", r_nov))
check("长形双日期（NBSP 归一）命中",
      mod.window_applied("Nov\u00a01,\u00a02026 Nov\u00a030,\u00a02026", r_nov))
check("短形 en dash（预设词形）命中",
      mod.window_applied("Nov 1 \u2013 30, 2026", r_nov))
check("短形 hyphen 降级命中", mod.window_applied("Nov 1 - 30, 2026", r_nov))
check("滚动窗（未选对）不命中",
      not mod.window_applied("Nov 21, 2026 Dec 20, 2026", r_nov))
check("空文本不命中", not mod.window_applied("", r_nov))
check("跨月短形不命中 11 月窗",
      not mod.window_applied("Sep 21 \u2013 Dec 21, 2026", r_nov))

# ------------------------------------------- parse_tile_blob ----
# 12-21 探针实证：KPI 瓦=blob 单串「标题 值 0.0% vs previous period」，
# 精确标题前缀 + 首个后随 token=值（绝不猜数）。
print("[parse_tile_blob KPI 瓦 blob 解析]")
WANTED = {"Gross Commission": "commission", "Gross Bookings": "bookings"}
check("佣金瓦 blob",
      mod.parse_tile_blob("Gross Commission $0.00", WANTED)
      == {"commission": "$0.00"})
check("订单瓦 blob（带对比注）",
      mod.parse_tile_blob("Gross Bookings 0 0.0% vs previous period", WANTED)
      == {"bookings": "0"})
check("访客瓦 blob（无数值百分比前置）",
      mod.parse_tile_blob("Visitors 3 vs previous period",
                          {"Visitors": "visitors"}) == {"visitors": "3"})
check("NBSP blob 归一",
      mod.parse_tile_blob("Gross\u00a0Commission\u00a0$12.34", WANTED)
      == {"commission": "$12.34"})
expect_sync_error("标题未命中=硬失败", mod.parse_tile_blob,
                  "Unknown Tile 5", WANTED)
expect_sync_error("值 token 缺失=硬失败", mod.parse_tile_blob,
                  "Gross Commission", WANTED)
expect_sync_error("空 blob=硬失败", mod.parse_tile_blob, "", WANTED)

# ------------------------------------------- with_retry_once ----
# 12-21 任务口径：日期控件交互失败重试一次（不暴力多试）；两次全败折算
# SyncError。
print("[with_retry_once 失败重试一次]")
attempts = {"n": 0}


def _flaky_interact():
    attempts["n"] += 1
    if attempts["n"] == 1:
        raise RuntimeError("transient")
    return "ok"


check("首败重试成功", mod.with_retry_once(_flaky_interact, "测试交互") == "ok")
check("恰好重试一次（共 2 发）", attempts["n"] == 2, f"attempts={attempts['n']}")


def _always_fail():
    attempts["n"] += 1
    raise RuntimeError("boom")


expect_sync_error("两次全败=SyncError", mod.with_retry_once,
                  _always_fail, "测试交互")
check("全败恰好两发", attempts["n"] == 4, f"attempts={attempts['n']}")

# --------------------------------------- GYG Breakdown CSV 解析 ----
# 2026-12-27 泳道 P：CSV 导出路径钉死后的解析面（列头按名定位 + 空日期
# totals 行 + 真零样本；样本形=12-27 实弹下载 CSV 原文）。
print("[parse_gyg_breakdown_csv]")
import tempfile  # noqa: E402 — 线性测试脚本内联引入

_SAMPLE = (
    "Date (Day/Week/Month),Visitors,Bookings,Conversion rate,Potential income\n"
    "2026-11-30,,,,\n"
    "2026-11-29,,,,\n"
    "2026-11-01,7,0,0.00%,0.00\n"
    ",7,0,0.00%,0.00\n"
)
_p = Path(tempfile.mkdtemp()) / "gyg-sample.csv"
_p.write_text(_SAMPLE, encoding="utf-8")
c0, b0 = mod.parse_gyg_breakdown_csv(_p)
check("真零样本 totals: commission=0.0", c0 == 0.0, f"got={c0}")
check("真零样本 totals: bookings=0", b0 == 0, f"got={b0}")

_SAMPLE2 = (
    "Date (Day/Week/Month),Visitors,Bookings,Conversion rate,Potential income\n"
    "2026-10-05,12,3,25.00%,90.50\n"
    ",19,4,21.05%,120.75\n"
)
_p2 = Path(tempfile.mkdtemp()) / "gyg-sample2.csv"
_p2.write_text(_SAMPLE2, encoding="utf-8")
c2, b2 = mod.parse_gyg_breakdown_csv(_p2)
check("非零样本 commission=120.75", c2 == 120.75, f"got={c2}")
check("非零样本 bookings=4", b2 == 4, f"got={b2}")

_p3 = Path(tempfile.mkdtemp()) / "gyg-bad.csv"
_p3.write_text("Date,Visits,Orders\n,1,2\n", encoding="utf-8")
expect_sync_error("列头漂移=硬失败", mod.parse_gyg_breakdown_csv, _p3)

_p4 = Path(tempfile.mkdtemp()) / "gyg-nototals.csv"
_p4.write_text(
    "Date (Day/Week/Month),Visitors,Bookings,Conversion rate,Potential income\n"
    "2026-11-01,7,0,0.00%,0.00\n", encoding="utf-8")
expect_sync_error("totals 缺失=硬失败", mod.parse_gyg_breakdown_csv, _p4)

_p5 = Path(tempfile.mkdtemp()) / "gyg-empty.csv"
_p5.write_text(
    "Date (Day/Week/Month),Visitors,Bookings,Conversion rate,Potential income\n"
    "2026-11-01,,,,\n,,,,\n", encoding="utf-8")
expect_sync_error("totals 空格=硬失败（语义不明不猜）",
                  mod.parse_gyg_breakdown_csv, _p5)

# ------------------------------------------- gyg_fetch 月窗守卫 ----
# Looker 相对月窗仅实证 N=1（上一完成月）；更老月份硬失败不触浏览器。
print("[gyg_fetch 月窗守卫]")
expect_sync_error("非默认月=硬失败不猜窗", mod.gyg_fetch, None, "2025-01")
check("embed 模板含 Report+Date 参数与 393 路由",
      "Report+Date=" in mod.GYG_LOOKER_EMBED_TPL
      and "dashboards/393" in mod.GYG_LOOKER_EMBED_TPL)
check("月过滤参数=1 month ago for 1 month（上一完成月口径）",
      mod.GYG_LOOKER_MONTH_PARAM == "1+month+ago+for+1+month")
check("月窗生效回读判据已钉",
      mod.GYG_MONTH_CHIP_TEXT == "is in the last 1 complete month")

# ------------------------------------------------------------- 汇总 ----
print(f"\n{PASS} passed, {len(FAIL)} failed")
if FAIL:
    print("FAILED:", ", ".join(FAIL))
    sys.exit(1)
print("ALL TESTS PASSED")
