#!/usr/bin/env python3
"""affiliate_revenue_sync.py — GYG/Viator 联盟收入抓取器（issue #720 分项 A）。

每日 ~08:05 NZST（launchd com.noda.affiliate-revenue，错开 adsense 07:30）
在 Mac mini 跑 Playwright headless Chromium：登录两 partner 后台 → 读上一
完成月的佣金收入 + 订单数 → 折算 NZD → ssh r4s psql upsert ops_metrics
（site='noda' 4 键，幂等重写）→ admin /metrics/affiliate 联盟收入卡消费
（adminapi affiliateRevenue 块）。

口径纪律（业主 2026-12-18 拍板）：
- 只录上一完成月（照 adsense_revenue.go：日更幂等重写，当月数字次月才入账）
- 统一 NZD：GYG USD 经 frankfurter 月末汇率折算（同 adsense 汇率口径）；
  Viator 账户币种 NZD 直录（实现期核验）
- 零收入也落行（真零值与未录入显式分家——M-money gate 裁决依赖真零值证据）
- 失败=硬失败 exit 非 0 + Telegram 告警，绝不猜数写脏数；选择器失败不做
  模糊匹配兜底

凭据（零落盘零打印）：
- 本机 Doppler CLI 取 noda/prd 五键：AFFILIATE_GYG_ACCOUNT_EMAIL/PASSWORD、
  AFFILIATE_VIATOR_ACCOUNT_EMAIL/PASSWORD、AFFILIATE_GYG_TOTP_SECRET。
  经 subprocess 列表参数直取（不进 shell、不 eval——密码含 $ 特字，照
  noda-infra 2026-10-27 判例），值只在进程内存，日志/告警一律不含。
- TOTP 本地算码（HMAC-SHA1/30s/6 位），避开窗口末尾（remaining<5s 用下一
  窗口码）；GYG「Remember this device 30 days」默认勾选减少 TOTP 频率。

登录流（2026-12-18 会话实证；2026-12-19 实测修订入口）：
- GYG：partner.getyourguide.com/en-us/login（营销站 Log in 链接——Cloudflare
  挑战门把守，headless 直闯必挂，首装须 --login headed 过 CF）→
  partner-auth /u/login（邮箱→密码→回车提交）→ /u/mfa-otp-challenge（TOTP；
  「Remember this device for 30 days」复选框被 label 覆盖，须点 label 文字）
  → 落 partner-analyzer（Looker）
- Viator：partners.viator.com/login（输入框 name=email/password；回车不
  提交，须点 Sign in 按钮）→ Dashboard

登录态两级设计（launchd 无人值守优先，手动 --login 兜底）：
1. 无人值守：storage_state 有效（未过期/未被踢）直接复用；失效则用 Doppler
   凭据 + TOTP 无人值守登录。若风控/TOTP 时机导致无人值守登录不稳定，
   走 2。
2. 手动前置（--login，headed）：操作者在 Mac mini 上跑一次
   `affiliate_revenue_sync.py --login`，过 CF/风控后 storage_state 落盘
   （0600），此后 launchd 全自动复用，正文抓取保持全自动。

storage_state 路径（0600，报告只写路径不写内容）：
    $HOME/.config/noda/affiliate-revenue/storage-gyg.json
    $HOME/.config/noda/affiliate-revenue/storage-viator.json

用法：
    python3 affiliate_revenue_sync.py                # 全量同步（默认）
    python3 affiliate_revenue_sync.py --dry-run      # 只抓不写库
    python3 affiliate_revenue_sync.py --login        # headed 手动登录落会话
    python3 affiliate_revenue_sync.py --probe        # 探针：钉选择器（见下）
    python3 affiliate_revenue_sync.py --month 2026-11  # 覆盖目标月（调试）

选择器钉死流程（issue 约定：具体选择器实现期用探针脚本钉死并硬编码）：
    1) `--login` 落会话后跑 `--probe`：脚本在两后台分析/报表页 dump 候选
       瓦片/筛选器元素（tag/class/text 摘要）到 stdout（操作者本地自查）。
    2) 把钉死结果填进下方 *SELECTOR 常量（空串=未钉死，同步路径对未钉死
       选择器直接硬失败，绝不猜）。
    3) 再跑一次默认模式验证全链路。

依赖（Mac mini 一次性准备）：
    uv run --with playwright playwright install chromium
    doppler login（noda/prd 可读）+ ssh r4s 免密 + tg.env（告警通道）
调度：plist 用 uv run --with playwright python3 …（依赖不落全局）。
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import hmac
import json
import os
import re
import struct
import subprocess
import sys
import time
import urllib.parse
import urllib.request
from dataclasses import dataclass
from datetime import date, datetime, timedelta, timezone
from pathlib import Path

# ---------------------------------------------------------------- 常量 ----

DOPPLER_ARGS = ["--project", "noda", "--config", "prd"]

# ops_metrics 4 键（site='noda'，metric_date=代表月首日；adminapi #720 读侧
# 常量 nearbydata.OpsMetricAffiliate* 一字不差）
METRIC_GYG_COMMISSION = "affiliate_gyg_commission_month_nzd"
METRIC_VIATOR_COMMISSION = "affiliate_viator_commission_month_nzd"
METRIC_GYG_BOOKINGS = "affiliate_gyg_bookings_month"
METRIC_VIATOR_BOOKINGS = "affiliate_viator_bookings_month"

SSH_HOST = "r4s"
# ssh 直查 prod DB（website-gate gates/ads.py 同通道先例；SQL 走 stdin 避免引号地狱）
PSQL_ARGV = [
    "docker", "exec", "-i", "noda-infra-postgres-prod",
    "psql", "-U", "postgres", "-d", "noda_prod", "-v", "ON_ERROR_STOP=1",
]

FX_BASE_URL = "https://api.frankfurter.dev/v1"  # ECB 参考汇率（adsense 同源）

STATE_DIR = Path.home() / ".config" / "noda" / "affiliate-revenue"
STORAGE_GYG = STATE_DIR / "storage-gyg.json"
STORAGE_VIATOR = STATE_DIR / "storage-viator.json"

TG_ENV_CANDIDATES = [  # headroom-liveness/container-update-check 同源
    Path.home() / "project" / "website-gate" / "credentials" / "tg.env",
    Path.home() / "Project" / "website-gate" / "credentials" / "tg.env",
]

POLITE_MIN_INTERVAL = 2.0  # 出网限速 ≥2s/请求（会话纪律）
NAV_TIMEOUT_MS = 45_000
LOGIN_TIMEOUT_MS = 60_000
TOTP_WINDOW_MARGIN = 5  # TOTP 剩余 <5s 换下一窗口码（2026-12-18 会话做法）
TOTP_PERIOD = 30

# GYG 登录入口=营销站 Log in 链接（/en-us/login）：Cloudflare 挑战门把守，
# headless 直闯必挂（2026-12-19 实测：挑战页 "Performing security
# verification" 卡死，#username 永不出现）。首装/会话失效走 --login headed
# 过 CF（cf_clearance 随 storage_state 落盘），无人值守日更复用该会话。
# 根目录 partner.getyourguide.com/ 只是营销页（无登录表单），不可作入口。
GYG_LOGIN_URL = "https://partner.getyourguide.com/en-us/login"
VIATOR_LOGIN_URL = "https://partners.viator.com/login"

# ---- 选择器常量（2026-12-18 实证登录链 + PROBE-PENDING 待钉死项）----
# 登录链选择器已按 2026-12-18 实证 + Auth0 Universal Login 标准形钉死；
# 分析/报表页选择器为 PROBE-PENDING：空串=未钉死，同步路径硬失败。

# GYG（Auth0 /u/login：邮箱→密码→回车；OTP 页 code 框 + 回车）
GYG_EMAIL_SELECTOR = "#username"
GYG_PASSWORD_SELECTOR = "#password"
GYG_OTP_SELECTOR = "#code"
GYG_REMEMBER_LABEL_TEXT = "Remember this device for 30 days"  # 复选框被 label 覆盖，点 label 文字
# 落地判定：离开 auth0 域进入 partner-analyzer（Looker）
GYG_LANDED_URL_RE = r"partner-analyzer\.getyourguide\.com"

# GYG Analytics（Looker）：仪表盘 URL + 瓦片容器/标题/值选择器 + 月份筛选器
# PROBE-PENDING（--probe dump 候选后钉死；空串=同步硬失败）
GYG_ANALYTICS_URL = ""  # 例：https://partner-analyzer.getyourguide.com/some/dashboard/path
GYG_TILE_SELECTOR = ""  # 瓦片容器（例：[data-testid="tile"]）
GYG_TILE_TITLE_SELECTOR = ""  # 瓦片内标题元素
GYG_TILE_VALUE_SELECTOR = ""  # 瓦片内数值元素
GYG_TILE_INCOME_TITLE = "Income"  # 佣金瓦片标题（探针核对该词形）
GYG_TILE_BOOKINGS_TITLE = "Bookings"  # 订单瓦片标题
GYG_MONTH_FILTER_SELECTOR = ""  # 月份筛选器触发元素（Looker filter token）

# Viator（登录后 SPA Dashboard：Gross Commission 瓦片 + 订单瓦片/报表）
VIATOR_EMAIL_SELECTOR = 'input[name="email"]'
VIATOR_PASSWORD_SELECTOR = 'input[name="password"]'
VIATOR_SIGNIN_TEXT = "Sign in"  # 回车不提交，须点 Sign in 按钮
VIATOR_LANDED_URL_RE = r"partners\.viator\.com/(?!login)"
# PROBE-PENDING：Dashboard 瓦片定位
VIATOR_DASHBOARD_URL = ""  # 例：https://partners.viator.com/dashboard（探针核对）
VIATOR_TILE_SELECTOR = ""
VIATOR_TILE_TITLE_SELECTOR = ""
VIATOR_TILE_VALUE_SELECTOR = ""
VIATOR_COMMISSION_TITLE = "Gross Commission"  # 佣金瓦片标题
VIATOR_BOOKINGS_TITLE = "Bookings"  # 订单瓦片标题（探针核对确切词形）
VIATOR_WINDOW_VERIFIED = False  # 瓦片默认窗=上一完成月？探针核实后置 True

# ------------------------------------------------------------- 基础设施 ----


class SyncError(Exception):
    """硬失败（exit 非 0 + TG 告警）。"""


class ProbePending(SyncError):
    """选择器未钉死（PROBE-PENDING）——提示先跑 --probe。"""


class PoliteGate:
    """出网限速门：任意两次网络动作间隔 ≥ POLITE_MIN_INTERVAL 秒。"""

    def __init__(self, min_interval: float) -> None:
        self._min = min_interval
        self._last = 0.0

    def wait(self) -> None:
        now = time.monotonic()
        gap = now - self._last
        if self._last and gap < self._min:
            time.sleep(self._min - gap)
        self._last = time.monotonic()


POLITE = PoliteGate(POLITE_MIN_INTERVAL)


def log(msg: str) -> None:
    print(f"{datetime.now(timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')} {msg}",
          flush=True)


# ---------------------------------------------------------------- 凭据 ----


def doppler_secret(key: str) -> str:
    """单键取 Doppler（subprocess 列表参数，不进 shell/eval——密码含 $ 特字）。

    值不打印不落盘；失败消息只带 rc，不带任何值。"""
    try:
        proc = subprocess.run(
            ["doppler", "secrets", "get", key, "--plain", *DOPPLER_ARGS],
            capture_output=True, text=True, timeout=30, check=True,
        )
    except subprocess.CalledProcessError as exc:
        raise SyncError(f"doppler 取 {key} 失败 rc={exc.returncode}") from exc
    except (subprocess.SubprocessError, OSError) as exc:
        raise SyncError(f"doppler 取 {key} 失败: {type(exc).__name__}") from exc
    val = proc.stdout.strip()
    if not val:
        raise SyncError(f"doppler {key} 为空")
    return val


@dataclass
class GyxCredentials:
    gyg_email: str
    gyg_password: str
    gyg_totp_secret: str
    viator_email: str
    viator_password: str


def load_credentials() -> GyxCredentials:
    keys = [
        "AFFILIATE_GYG_ACCOUNT_EMAIL", "AFFILIATE_GYG_ACCOUNT_PASSWORD",
        "AFFILIATE_GYG_TOTP_SECRET",
        "AFFILIATE_VIATOR_ACCOUNT_EMAIL", "AFFILIATE_VIATOR_ACCOUNT_PASSWORD",
    ]
    vals = {k: doppler_secret(k) for k in keys}
    return GyxCredentials(
        gyg_email=vals["AFFILIATE_GYG_ACCOUNT_EMAIL"],
        gyg_password=vals["AFFILIATE_GYG_ACCOUNT_PASSWORD"],
        gyg_totp_secret=vals["AFFILIATE_GYG_TOTP_SECRET"],
        viator_email=vals["AFFILIATE_VIATOR_ACCOUNT_EMAIL"],
        viator_password=vals["AFFILIATE_VIATOR_ACCOUNT_PASSWORD"],
    )


# ---------------------------------------------------------------- TOTP ----


def totp_code(secret_b32: str, at: float | None = None) -> str:
    """RFC 6238 TOTP（HMAC-SHA1/30s/6 位）。at=None 时避开窗口末尾：
    剩余 <TOTP_WINDOW_MARGIN 秒直接用下一窗口码（2026-12-18 会话做法，
    防提交瞬间窗口翻转被拒）。"""
    clean = secret_b32.replace(" ", "").upper()
    pad = "=" * ((8 - len(clean) % 8) % 8)
    key = base64.b32decode(clean + pad)
    if at is None:
        now = time.time()
        remaining = TOTP_PERIOD - (int(now) % TOTP_PERIOD)
        at = now + (TOTP_WINDOW_MARGIN if remaining < TOTP_WINDOW_MARGIN else 0)
    counter = int(at) // TOTP_PERIOD
    digest = hmac.new(key, struct.pack(">Q", counter), hashlib.sha1).digest()
    offset = digest[19] & 0x0F
    code = (struct.unpack(">I", digest[offset:offset + 4])[0] & 0x7FFFFFFF) % 10**6
    return f"{code:06d}"


# ------------------------------------------------------------------ FX ----


def usd_nzd_month_end(month: str) -> tuple[float, str]:
    """月末 USD→NZD（frankfurter=ECB；月末日逢周末自动回落最近营业日）。
    返回 (rate, 实际生效日)——照 adsense_revenue.go fetchUsdNzdRate 口径。"""
    y, m = int(month[:4]), int(month[5:7])
    month_end = (date(y + 1, 1, 1) if m == 12 else date(y, m + 1, 1))
    month_end = date.fromordinal(month_end.toordinal() - 1)
    url = f"{FX_BASE_URL}/{month_end.isoformat()}?base=USD&symbols=NZD"
    POLITE.wait()
    try:
        with urllib.request.urlopen(url, timeout=15) as resp:
            payload = json.loads(resp.read().decode())
    except (OSError, ValueError) as exc:
        raise SyncError(f"frankfurter {month_end} 汇率抓取失败: {exc}") from exc
    rate = (payload.get("rates") or {}).get("NZD")
    if not rate or rate <= 0:
        raise SyncError(f"frankfurter {month_end} 无 NZD 汇率: {payload}")
    return float(rate), str(payload.get("date", month_end))


# ---------------------------------------------------------------- 解析 ----


_NUM_RE = re.compile(r"[^\d.,\-]")


def parse_money(text: str) -> float:
    """'US$1,234.56' / 'NZ$1,234' / '1,234.56' → float；解析不了=硬失败
    （绝不猜数）。假设千分位逗号、小数点句点（两后台英文界面口径）。"""
    raw = _NUM_RE.sub("", text.strip())
    if not raw:
        raise SyncError(f"金额解析失败（空）: {text!r}")
    try:
        return float(raw.replace(",", ""))
    except ValueError as exc:
        raise SyncError(f"金额解析失败: {text!r}") from exc


def parse_count(text: str) -> int:
    raw = _NUM_RE.sub("", text.strip()).replace(",", "")
    if not raw:
        raise SyncError(f"计数解析失败（空）: {text!r}")
    try:
        return int(float(raw))
    except ValueError as exc:
        raise SyncError(f"计数解析失败: {text!r}") from exc


# ------------------------------------------------------------- 写库/告警 ----


def upsert_sql(month: str, rows: list[tuple[str, float]]) -> str:
    """ops_metrics 月行 upsert（adminapi nearbydata.upsertOpsMetricsSQL 同语义：
    UNIQUE(site,metric,metric_date) 冲突覆盖 value + fetched_at）。
    metric_date=代表月首日；值由本进程计算（无注入面），SQL 走 stdin。
    佣金 NZD 两位小数，订单数整数。"""
    y, m = int(month[:4]), int(month[5:7])
    first = f"{y:04d}-{m:02d}-01"
    lines = []
    for metric, value in rows:
        fmt = ".2f" if metric.endswith("_nzd") else ".0f"
        lines.append(f"  ('noda', '{metric}', DATE '{first}', {value:{fmt}})")
    return (
        "INSERT INTO ops_metrics (site, metric, metric_date, value) VALUES\n"
        + ",\n".join(lines) + "\n"
        "ON CONFLICT (site, metric, metric_date) DO UPDATE SET\n"
        "  value = EXCLUDED.value,\n"
        "  fetched_at = now();\n"
    )


def db_write(sql: str) -> None:
    """ssh r4s psql（SQL 经 stdin，零引号拼装）。非零退出=硬失败。"""
    cmd = ["ssh", SSH_HOST, *PSQL_ARGV]
    proc = subprocess.run(cmd, input=sql, capture_output=True, text=True,
                          timeout=60)
    if proc.returncode != 0:
        raise SyncError(f"psql upsert 失败 rc={proc.returncode}: "
                        f"{proc.stderr.strip()[:300]}")
    log(f"DB 写入完成（{SSH_HOST} noda_prod ops_metrics）")


def load_tg_env() -> tuple[str, str] | None:
    for f in TG_ENV_CANDIDATES:
        try:
            if not f.is_file():
                continue
            vals: dict[str, str] = {}
            for line in f.read_text(encoding="utf-8").splitlines():
                line = line.strip()
                if not line or line.startswith("#") or "=" not in line:
                    continue
                k, _, v = line.partition("=")
                vals[k.strip()] = v.strip().strip('"')
            if vals.get("TELEGRAM_BOT_TOKEN") and vals.get("TELEGRAM_CHAT_ID"):
                return vals["TELEGRAM_BOT_TOKEN"], vals["TELEGRAM_CHAT_ID"]
        except OSError:
            continue
    return None


def tg_alert(text: str) -> None:
    """失败告警（Telegram 既有通道）；通道未配置只记日志不阻断（exit 码
    仍非 0——告警通道缺失本身也该被看见）。"""
    tg = load_tg_env()
    if tg is None:
        log("WARN tg.env 未找到（告警未发出；exit 仍非 0）")
        return
    token, chat_id = tg
    POLITE.wait()
    try:
        req = urllib.request.Request(
            f"https://api.telegram.org/bot{token}/sendMessage",
            data=urllib.parse.urlencode({
                "chat_id": chat_id,
                "text": text[:3800],
            }).encode(),
        )
        with urllib.request.urlopen(req, timeout=20) as resp:
            resp.read()
        log("TG 告警已送达")
    except OSError as exc:
        log(f"WARN TG 告警发送失败: {exc}")


# ------------------------------------------------------------ Playwright ----


def ensure_state_dir() -> None:
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    os.chmod(STATE_DIR, 0o700)


def _save_storage(context, path: Path) -> None:
    ensure_state_dir()
    try:
        path.chmod(0o600)
    except OSError:
        pass
    context.storage_state(path=str(path))
    os.chmod(path, 0o600)  # playwright 写入后再钉一次权限
    log(f"storage_state 已保存: {path}（0600）")


def _session_valid(page, landed_re: str, login_url_hint: str) -> bool:
    """打开入口页判定会话有效性：未被打回登录页=有效。"""
    page.goto(login_url_hint, wait_until="domcontentloaded",
              timeout=NAV_TIMEOUT_MS)
    page.wait_for_timeout(3_000)
    return re.search(landed_re, page.url) is not None


def gyg_login(page, creds: GyxCredentials) -> None:
    """GYG 登录链（2026-12-18 实证）：/u/login 邮箱→密码→回车 → OTP 页
    TOTP + 点 label 文字勾记住设备 → 落 partner-analyzer。"""
    log("GYG 登录开始")
    page.goto(GYG_LOGIN_URL, wait_until="domcontentloaded",
              timeout=NAV_TIMEOUT_MS)
    page.wait_for_selector(GYG_EMAIL_SELECTOR, timeout=LOGIN_TIMEOUT_MS)
    page.fill(GYG_EMAIL_SELECTOR, creds.gyg_email)
    POLITE.wait()
    page.fill(GYG_PASSWORD_SELECTOR, creds.gyg_password)
    POLITE.wait()
    page.press(GYG_PASSWORD_SELECTOR, "Enter")  # 回车提交（实证口径）
    # MFA OTP 页（可能因「记住设备」跳过——两种态都要处理）
    try:
        page.wait_for_selector(GYG_OTP_SELECTOR, timeout=12_000)
        code = totp_code(creds.gyg_totp_secret)
        POLITE.wait()
        page.fill(GYG_OTP_SELECTOR, code)
        # 「Remember this device for 30 days」复选框被 label 覆盖 → 点 label 文字
        try:
            page.get_by_text(GYG_REMEMBER_LABEL_TEXT, exact=True).click(
                timeout=4_000)
        except Exception:  # noqa: BLE001 — 文案改版不致命，勾选失败继续
            log("WARN 记住设备 label 未点到（继续不勾）")
        POLITE.wait()
        page.press(GYG_OTP_SELECTOR, "Enter")
    except Exception:  # noqa: BLE001 — 无 OTP 页=记住设备生效，直落
        log("无 OTP 页（记住设备生效或免 MFA），继续")
    page.wait_for_url(re.compile(GYG_LANDED_URL_RE), timeout=LOGIN_TIMEOUT_MS)
    log(f"GYG 登录完成 → {page.url[:80]}")


def viator_login(page, creds: GyxCredentials) -> None:
    """Viator 登录链（2026-12-18 实证）：name=email/password；回车不提交，
    点 Sign in 按钮。无 MFA。"""
    log("Viator 登录开始")
    page.goto(VIATOR_LOGIN_URL, wait_until="domcontentloaded",
              timeout=NAV_TIMEOUT_MS)
    page.wait_for_selector(VIATOR_EMAIL_SELECTOR, timeout=LOGIN_TIMEOUT_MS)
    page.fill(VIATOR_EMAIL_SELECTOR, creds.viator_email)
    POLITE.wait()
    page.fill(VIATOR_PASSWORD_SELECTOR, creds.viator_password)
    POLITE.wait()
    page.get_by_role("button", name=VIATOR_SIGNIN_TEXT).first.click()
    page.wait_for_url(re.compile(VIATOR_LANDED_URL_RE),
                      timeout=LOGIN_TIMEOUT_MS)
    log(f"Viator 登录完成 → {page.url[:80]}")


@dataclass
class PlatformFetch:
    commission: float      # 平台原始币种金额（GYG=USD，Viator=NZD）
    bookings: int


def _read_tiles(page, tile_sel: str, title_sel: str, value_sel: str,
                wanted: dict[str, str], portal: str) -> dict[str, str]:
    """按钉死选择器读瓦片（标题→值文本）。任一选择器未钉死或 wanted 标题
    缺席=硬失败（不做模糊匹配兜底）。"""
    if not (tile_sel and title_sel and value_sel):
        raise ProbePending(
            f"{portal} 瓦片选择器未钉死（PROBE-PENDING）——先跑 --probe 钉死并填常量")
    page.wait_for_selector(tile_sel, timeout=NAV_TIMEOUT_MS)
    found: dict[str, str] = {}
    for tile in page.locator(tile_sel).all():
        title_el = tile.locator(title_sel).first
        if title_el.count() == 0:
            continue
        title = (title_el.inner_text() or "").strip()
        target = wanted.get(title)
        if target is None:
            continue
        value_el = tile.locator(value_sel).first
        if value_el.count() == 0:
            raise SyncError(f"{portal} 瓦片 {title!r} 找到但值元素缺失（选择器 {value_sel}）")
        found[target] = (value_el.inner_text() or "").strip()
    missing = [k for k in wanted if k not in found]
    if missing:
        raise SyncError(f"{portal} 瓦片缺失: {missing}（选择器漂移——硬失败不猜数）")
    return found


def gyg_fetch(page, month: str) -> PlatformFetch:
    """GYG Analytics（Looker）：月份窗核实/应用 → Income/Bookings 瓦片
    （USD 口径）。

    数据正确性优先：月份窗未核实前硬失败。探针确认两种态后钉死——
    - 仪表默认窗=上一完成月：GYG_MONTH_FILTER_SELECTOR 钉为字面量
      "DEFAULT_OK"（记录核实结论，读默认仪表）；
    - 需要应用月筛选：钉实际选择器，并把应用月份的具体交互步骤补进
      apply_month_filter（Looker 交互经 --probe 定步骤后硬编码）。"""
    if not GYG_ANALYTICS_URL:
        raise ProbePending("GYG_ANALYTICS_URL 未钉死（PROBE-PENDING）——先跑 --probe")
    POLITE.wait()
    page.goto(GYG_ANALYTICS_URL, wait_until="domcontentloaded",
              timeout=NAV_TIMEOUT_MS)
    if not GYG_MONTH_FILTER_SELECTOR:
        raise ProbePending(
            "GYG_MONTH_FILTER_SELECTOR 未钉死（PROBE-PENDING）——月份窗未经核实"
            "不读数：默认窗=上月钉 DEFAULT_OK，需筛选则钉选择器+补 apply_month_filter")
    if GYG_MONTH_FILTER_SELECTOR != "DEFAULT_OK":
        apply_month_filter(page, month)
    tiles = _read_tiles(
        page, GYG_TILE_SELECTOR, GYG_TILE_TITLE_SELECTOR, GYG_TILE_VALUE_SELECTOR,
        {GYG_TILE_INCOME_TITLE: "income", GYG_TILE_BOOKINGS_TITLE: "bookings"},
        "GYG")
    return PlatformFetch(commission=parse_money(tiles["income"]),
                         bookings=parse_count(tiles["bookings"]))


def apply_month_filter(page, month: str) -> None:
    """Looker 月份筛选应用（PROBE-PENDING：交互步骤探针后硬编码）。"""
    raise ProbePending(
        "apply_month_filter 待探针补齐（Looker 筛选交互钉死后硬编码；"
        f"目标月={month}）")


def viator_fetch(page, month: str) -> PlatformFetch:
    """Viator Dashboard：Gross Commission/Bookings 瓦片（NZD 口径）。

    同 GYG：瓦片默认窗须探针核实为上一完成月才可读数——核实前
    VIATOR_WINDOW_VERIFIED=False 硬失败；核实后置 True（或钉 Reports/
    Exports CSV 路线，探针后定）。"""
    if not VIATOR_DASHBOARD_URL:
        raise ProbePending("VIATOR_DASHBOARD_URL 未钉死（PROBE-PENDING）——先跑 --probe")
    if not VIATOR_WINDOW_VERIFIED:
        raise ProbePending(
            "Viator 瓦片默认窗未经核实（近 30 天 vs 自然月）——不读数不猜数；"
            "--probe 核实后置 VIATOR_WINDOW_VERIFIED=True（或切 Exports CSV 路线）")
    POLITE.wait()
    page.goto(VIATOR_DASHBOARD_URL, wait_until="domcontentloaded",
              timeout=NAV_TIMEOUT_MS)
    tiles = _read_tiles(
        page, VIATOR_TILE_SELECTOR, VIATOR_TILE_TITLE_SELECTOR,
        VIATOR_TILE_VALUE_SELECTOR,
        {VIATOR_COMMISSION_TITLE: "commission",
         VIATOR_BOOKINGS_TITLE: "bookings"},
        "Viator")
    return PlatformFetch(commission=parse_money(tiles["commission"]),
                         bookings=parse_count(tiles["bookings"]))


def gyg_portal(context, page, creds: GyxCredentials | None) -> None:
    """确保 GYG 会话：storage_state 有效即复用；失效须凭据登录（无人值守
    失败则提示 --login 手动前置）。"""
    if STORAGE_GYG.is_file() and _session_valid(page, GYG_LANDED_URL_RE,
                                                GYG_LOGIN_URL):
        log("GYG 会话有效（storage_state 复用）")
        return
    if creds is None:
        raise SyncError(
            f"GYG 会话失效且未带凭据——在 Mac mini 跑 `--login` 手动落会话"
            f"（storage_state: {STORAGE_GYG}）")
    gyg_login(page, creds)
    _save_storage(context, STORAGE_GYG)


def viator_portal(context, page, creds: GyxCredentials | None) -> None:
    if STORAGE_VIATOR.is_file() and _session_valid(page, VIATOR_LANDED_URL_RE,
                                                   VIATOR_LOGIN_URL):
        log("Viator 会话有效（storage_state 复用）")
        return
    if creds is None:
        raise SyncError(
            f"Viator 会话失效且未带凭据——跑 `--login` 手动落会话"
            f"（storage_state: {STORAGE_VIATOR}）")
    viator_login(page, creds)
    _save_storage(context, STORAGE_VIATOR)


# ------------------------------------------------------------- probe 模式 ----


def probe_dump(page, url: str, portal: str) -> None:
    """dump 候选瓦片/筛选元素（tag#id.class + 文本摘要）供钉死选择器。
    仅操作者本地自查用（含业务数字，不进 TG/库）。"""
    POLITE.wait()
    page.goto(url, wait_until="domcontentloaded", timeout=NAV_TIMEOUT_MS)
    page.wait_for_timeout(8_000)  # Looker/SPA 渲染
    print(f"\n===== {portal} 探针 @ {url}（page url={page.url}）=====")
    hints = ["[data-testid]", "[class*=tile]", "[class*=Tile]",
             "[class*=kpi]", "[class*=card]", "[class*=stat]",
             "[class*=filter]", "[role=button]"]
    seen: set[str] = set()
    for hint in hints:
        for el in page.locator(hint).all()[:120]:
            txt = " ".join((el.inner_text() or "").split())[:90]
            if not txt or txt in seen:
                continue
            seen.add(txt)
            attrs = el.evaluate(
                "e => e.getAttribute('data-testid') || ''")
            cls = el.evaluate(
                "e => (e.className && e.className.baseVal !== undefined)"
                " ? e.className.baseVal : String(e.className || '')")
            cls_snip = str(cls)[:70]
            print(f"  [{hint}] testid={attrs!r} class={cls_snip!r} text={txt!r}")


# --------------------------------------------------------------- 主流程 ----


def last_completed_month(now: datetime | None = None) -> str:
    """上一完成月 YYYY-MM（UTC——adsense_revenue.go 同口径：08:05 NZST 调度
    时刻 UTC 必已进新月，月首减一法元旦当月起即正确指向上月）。"""
    now = now or datetime.now(timezone.utc)
    month_start = now.replace(day=1, hour=0, minute=0, second=0, microsecond=0)
    prev = month_start - timedelta(days=1)
    return prev.strftime("%Y-%m")


def run_sync(month: str, dry_run: bool, creds: GyxCredentials | None) -> int:
    from playwright.sync_api import sync_playwright

    gyg: PlatformFetch | None = None
    via: PlatformFetch | None = None
    rate = 0.0
    rate_date = ""
    with sync_playwright() as pw:
        browser = pw.chromium.launch(headless=True)
        try:
            ctx = browser.new_context(storage_state=str(STORAGE_GYG)
                                      if STORAGE_GYG.is_file() else None)
            page = ctx.new_page()
            gyg_portal(ctx, page, creds)
            gyg = gyg_fetch(page, month)
            POLITE.wait()
            # 保存 GYG 侧最新会话态（记住设备滚动续期）
            _save_storage(ctx, STORAGE_GYG)
            ctx.close()

            ctx = browser.new_context(storage_state=str(STORAGE_VIATOR)
                                      if STORAGE_VIATOR.is_file() else None)
            page = ctx.new_page()
            viator_portal(ctx, page, creds)
            via = viator_fetch(page, month)
            _save_storage(ctx, STORAGE_VIATOR)
            ctx.close()
        finally:
            browser.close()

    assert gyg is not None and via is not None
    # GYG USD→NZD（frankfurter 月末，adsense 同口径）；Viator NZD 直录
    rate, rate_date = usd_nzd_month_end(month)
    gyg_nzd = round(gyg.commission * rate, 2)
    rows = [
        (METRIC_GYG_COMMISSION, gyg_nzd),
        (METRIC_VIATOR_COMMISSION, round(via.commission, 2)),
        (METRIC_GYG_BOOKINGS, float(gyg.bookings)),
        (METRIC_VIATOR_BOOKINGS, float(via.bookings)),
    ]
    log(f"{month} GYG income=US${gyg.commission:.2f} × {rate:.4f}({rate_date}) "
        f"= NZ${gyg_nzd:.2f} / bookings={gyg.bookings}")
    log(f"{month} Viator commission=NZ${via.commission:.2f} "
        f"/ bookings={via.bookings}")
    sql = upsert_sql(month, rows)
    if dry_run:
        print("---- dry-run SQL（未写库）----")
        print(sql)
        return 0
    db_write(sql)
    return 0


def run_login() -> int:
    """headed 手动登录落会话（launchd 前置步骤；CF/风控/TOTP 时机兜底）。"""
    from playwright.sync_api import sync_playwright

    creds = load_credentials()
    with sync_playwright() as pw:
        browser = pw.chromium.launch(headless=False)
        ctx = browser.new_context()
        page = ctx.new_page()
        gyg_login(page, creds)
        _save_storage(ctx, STORAGE_GYG)
        page2 = ctx.new_page()
        viator_login(page2, creds)
        _save_storage(ctx, STORAGE_VIATOR)
        browser.close()
    log("两平台会话已落盘；launchd 全自动复用生效")
    return 0


def main() -> int:
    ap = argparse.ArgumentParser(description="GYG/Viator 联盟收入抓取器 #720")
    ap.add_argument("--dry-run", action="store_true", help="只抓不写库")
    ap.add_argument("--login", action="store_true",
                    help="headed 手动登录，落 storage_state（launchd 前置步骤）")
    ap.add_argument("--probe", action="store_true",
                    help="探针：dump 两后台候选选择器（钉死常量用）")
    ap.add_argument("--month", help="覆盖目标月 YYYY-MM（默认上一完成月）")
    args = ap.parse_args()

    month = args.month or last_completed_month()
    try:
        if args.login:
            return run_login()
        # probe 且两平台会话均已落盘时可不带凭据（其余一律现取）
        both_sessions = STORAGE_GYG.is_file() and STORAGE_VIATOR.is_file()
        creds: GyxCredentials | None = None if (args.probe and both_sessions) \
            else load_credentials()
        if args.probe:
            from playwright.sync_api import sync_playwright

            targets = []
            if GYG_ANALYTICS_URL:
                targets.append((GYG_ANALYTICS_URL, "GYG"))
            else:
                targets.append((GYG_LOGIN_URL, "GYG(登录后导航到 Analytics 仪表再 dump)"))
            if VIATOR_DASHBOARD_URL:
                targets.append((VIATOR_DASHBOARD_URL, "Viator"))
            else:
                targets.append(("https://partners.viator.com/", "Viator(Dashboard)"))
            with sync_playwright() as pw:
                browser = pw.chromium.launch(headless=True)
                for url, name in targets:
                    storage = STORAGE_GYG if name.startswith("GYG") else STORAGE_VIATOR
                    ctx = browser.new_context(
                        storage_state=str(storage) if storage.is_file() else None)
                    page = ctx.new_page()
                    if name.startswith("GYG"):
                        gyg_portal(ctx, page, creds)
                    else:
                        viator_portal(ctx, page, creds)
                    probe_dump(page, url, name)
                    ctx.close()
                browser.close()
            return 0
        return run_sync(month, args.dry_run, creds)
    except SyncError as exc:
        log(f"FAIL {exc}")
        tg_alert(f"[affiliate-revenue] 同步失败（{month}）\n{exc}\n"
                 f"ops_metrics 未写入脏数（硬失败口径）")
        return 1
    except Exception as exc:  # noqa: BLE001 — 顶层兜底：任何异常=告警+非 0
        log(f"FAIL 未预期异常: {type(exc).__name__}: {exc}")
        tg_alert(f"[affiliate-revenue] 同步失败（{month}）"
                 f"{type(exc).__name__}: {exc}\nops_metrics 未写入脏数")
        return 1


if __name__ == "__main__":
    sys.exit(main())
