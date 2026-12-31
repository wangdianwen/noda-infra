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

登录流（2026-12-18 会话实证；2026-12-19/20 实测修订）：
- GYG：partner.getyourguide.com/en-us/login（营销站 Log in 链接——Cloudflare
  挑战门把守，headless 直闯必挂（带 cookie 也挂，2026-12-20 实测），首装须
  --login headed 过 CF）→ partner-auth /u/login（邮箱→密码→回车提交）→
  /u/mfa-otp-challenge（TOTP；「Remember this device for 30 days」复选框被
  label 覆盖，须点 label 文字）→ 落 partner-analyzer；
  headed 真 Chrome 2026-12-20 复验全链通过，storage_state 会话复用通过
- Viator：partners.viator.com/login（输入框 name=email/password；提交=
  表单域 button[type=submit]「Sign in」——get_by_role 宽匹配 2026-12-20
  实测点后 60s 无导航，表单域选择器一次过）→ /dashboard；真 Chrome
  persistent profile 2026-12-20 复验通过且会话持久（再访 /login 直接弹回
  /dashboard）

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

反爬突破泳道（issue-720-crawler 2026-12-19，逐级降级）：
    ... --browser-channel chrome --headless false \
        --user-data-dir ~/.noda/affiliate-crawler-profile   # 真 Chrome+常驻 profile
    ... --browser-channel chrome                            # 同上但 headless（launchd 优先态）
    ... --cdp-spawn                                         # 第三级：独立真 Chrome 9222 CDP
    配 --platform gyg|viator 逐平台限次（每平台 ≤3 次/会话，失败即停不暴力重试）；
    --no-alert 手动调试不发 TG；登录/取数证据截图落 ~/.config/noda/affiliate-revenue/evidence/

选择器钉死流程（issue 约定：具体选择器实现期用探针脚本钉死并硬编码）：
    1) `--login` 落会话后跑 `--probe`：脚本在两后台分析/报表页 dump 候选
       瓦片/筛选器元素（tag/class/text/svg-text/表格 摘要）到 stdout
       （操作者本地自查）。Looker 帧定向 dump 用
       `--probe-url <门户页> --frame-goto <looker-frame-url（可带过滤参数）>`。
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
import csv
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
SYNC_GATE_FILE = STATE_DIR / "last-sync-success-day"  # 一天最多同步一次闸

# 真 Chrome 通道泳道（issue-720-crawler 2026-12-19）：内置 Chromium 指纹被
# GYG CF Turnstile / Viator DataDome 拦死（#720 A 部判例）——真 Chrome 二进制
# （channel='chrome'）+ 常驻 profile（登录态/「记住设备」cookie 常驻，Chrome
# 自行加密落盘，非明文）。CDP 端口仅第三级降级用（独立 profile，非用户日常
# 实例）；--disable-blink-features=AutomationControlled 使 navigator.webdriver
# 回归真实浏览器值（CF/DataDome 强信号）。
CRAWLER_PROFILE_DIR = Path.home() / ".noda" / "affiliate-crawler-profile"
CDP_PROFILE_DIR = Path.home() / ".noda" / "affiliate-crawler-cdp"
CDP_PORT = 9222
EVIDENCE_DIR = STATE_DIR / "evidence"
CHROME_APP = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"

TG_ENV_CANDIDATES = [  # headroom-liveness/container-update-check 同源
    Path.home() / "project" / "website-gate" / "credentials" / "tg.env",
    Path.home() / "Project" / "website-gate" / "credentials" / "tg.env",
]

POLITE_MIN_INTERVAL = 2.0  # 出网限速 ≥2s/请求（会话纪律）

# TG 告警重试（2026-12-21 08:05 launchd 班实证：单发可被瞬时 Errno 54
# Connection reset 吞掉——告警是「#720 未闭环」的可见信号，送达优先）
TG_ALERT_ATTEMPTS = 3
TG_ALERT_BACKOFF_S = 2.0  # 线性退避：2s、4s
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
# 落地判定：进入 partner-analyzer（2026-12-19 实测两种形态都存在：子域
# partner-analyzer.getyourguide.com 与路径 partner.getyourguide.com/<loc>/
# partner-analyzer——headed 真 Chrome 实测落后者；词串唯一，宽匹配安全）
GYG_LANDED_URL_RE = r"partner-analyzer"
# 会话有效性判据（_session_valid 用，与落地判定分开——判据来源 2026-12-19
# History 实证）：有效会话访问 /en-us/login 被 SSO 链弹回门户，落点是
# redirect-home / /en-us/（partner-analyzer 只是链路中途 <1s 的过路站，
# 1s 轮询基本必漏——旧判据因此恒 False，见 #720 会话复用判例）。负向语义：
# 命中=「在门户且脱离登录流」。排除 /en-us/login（还在登录页）与 ?code=
# 回调（交换未完成，中途导航会打断 sess cookie 落盘）。
GYG_SESSION_URL_RE = (
    r"https://partner\.getyourguide\.com/"
    r"(?!en-us/login)(?![^?]*\?(?:[^#]*&)?code=)")

# GYG Analytics（Looker 393「General performance」）取数路径——2026-12-27
# 泳道 P 钉死：CSV 导出路径（瓦片 DOM 路线判死，比选结论见下）。
#
# 路径比选（2026-12-27 实弹探针 5 轮，evidence/20261226T18*.png）：
# 1) 瓦片 DOM 路线：判死。GYG 平台数据层事故自 2026-12-20 起持续 7+ 天
#    （12-20 泳道 17 第 4+ 次、12-21 第 5+ 次、12-27 本泳道第 6+ 次复验）：
#    Income/Bookings KPI 瓦不在 DOM，payout 瓦「Current tech. issue」原文
#    未变；12-27 发现 393 仪表构成有变（新现 Conversion rate/Potential
#    income/Chart 瓦）但 Income 瓦仍缺席，且新瓦 inner_text 渲染时序不稳
#    （同日两轮 dump 一次有描述文本一次全空、svg text=0）——无稳定选择器
#    可钉。月过滤 chip「Report Date is in the last 1 complete month」三日均
#    照常渲染=过滤机制稳定，坏的只是瓦片渲染层。
# 2) CSV 导出路线：胜出。Looker embed 的查询层与渲染层解耦——瓦片渲染坏
#    但查询返回真数据（12-27 实证：Breakdown 瓦 Download data → Format
#    选 CSV → 下载成功，2026-11 合计行 Visitors=7/Bookings=0/Conversion
#    0.00%/Potential income=0.00，与 Viator 11 月真零互洽）。仪表级
#    Dashboard actions 的 Download 是整板 PDF 导出（12-27 实测）不可用；
#    瓦级 Download data 才是数据 CSV。
# 口径 caveat（诚实披露）：CSV 收入列词形=「Potential income」——Income
# KPI 瓦事故缺席期平台唯一收入测度。零订单月（2026-11：Bookings=0）三信号
# 互洽（Bookings=0 + Potential income=0.00 + 转化 0.00%）=真零可信；非零
# 订单月该列是「本可赚得的佣金」投影口径，与实收佣金（payout 瓦/monthly
# bill 口径）可能分叉——平台恢复 Income 瓦后应复钉真收入源（探针发现写回
# 本注即可续）。
# 交互链（钉死）：门户 overview 页 → 393 iframe goto 月窗 embed URL（chip
# 回读核验月窗生效）→ Breakdown 瓦 Tile actions（a11y label 为
# VisuallyHidden 节点，常规 Playwright click 被 overlay/sticky header 拦，
# 走 JS evaluate 直点父级 button）→ 菜单 Download data → 对话框 Format
# 自定义 select 点开选 CSV → Download → Playwright expect_download 落盘
# evidence/ → 解析空日期 totals 行。
GYG_ANALYTICS_URL = "https://partner.getyourguide.com/en-us/dashboard/overview"
# 393 iframe 最终态 URL 判据（SSO 中转态 login/embed/%2F...%2F393 不命中）
GYG_LOOKER_FRAME_RE = r"looker\.getyourguide\.com/embed/dashboards/393"
# 月窗=Looker embed URL 参数（12-20/12-27 两日实证 chip 渲染「last 1
# complete month」=上一完成月口径；embed_domain=门户域保持）。仅支持默认
# 目标月（N=1 语义已实证）；更老月份的「N months ago」相对窗词形未实证
# （N≥2 会变区间窗，「第 N 前个单月」词形未核实）——硬失败拒跑不猜窗。
GYG_LOOKER_MONTH_PARAM = "1+month+ago+for+1+month"
GYG_LOOKER_EMBED_TPL = (
    "https://looker.getyourguide.com/embed/dashboards/393"
    "?Report+Date={rel}&Chart+%2B+Table+View=Month"
    "&embed_domain=partner.getyourguide.com&sdk=2")
GYG_MONTH_CHIP_TEXT = "is in the last 1 complete month"  # 月窗生效回读判据
# CSV 导出交互链词形（2026-12-27 实弹五轮全过；漂移=硬失败不猜）
GYG_CSV_TILE_TITLE = "Breakdown"            # 目标表瓦（inner_text 含词）
GYG_CSV_MENU_TEXT = "Download data"         # 瓦菜单下载项
GYG_CSV_FORMAT_OPTION_TEXT = "CSV"          # 对话框格式选项（li 词形）
GYG_CSV_CONFIRM_TEXT = "Download"           # 对话框确认钮（精确文本匹配）
GYG_CSV_BOOKINGS_HEADER = "Bookings"        # CSV 列头（12-27 实证词形）
GYG_CSV_INCOME_HEADER = "Potential income"  # CSV 列头（口径 caveat 见上）

# Viator（登录后 SPA Dashboard：Gross Commission 瓦片 + 订单瓦片/报表）
VIATOR_EMAIL_SELECTOR = 'input[name="email"]'
VIATOR_PASSWORD_SELECTOR = 'input[name="password"]'
# 提交钮=表单域 submit（2026-12-20 表单 dump 实证：唯一 form（action
# /login#）内 name=email/password + button[type=submit]「Sign in」+ Show
# 可见性切换钮；get_by_role 宽匹配实测点后 60s 无导航——弃用）
VIATOR_SIGNIN_SELECTOR = 'form button[type="submit"]'
VIATOR_LANDED_URL_RE = r"partners\.viator\.com/(?!login)"
# PROBE-PENDING：月度取数源。2026-12-20 实证——
# - 账户币种 NZD 已核验：dashboard 头部「Noda - NZD - P00328287」
# - /dashboard 瓦片窗=「last 30 days」（Visitors/Gross Bookings/Gross
#   Commission 等 5 瓦）≠ 上一完成月——窗口不符，不得用（VIATOR_WINDOW_
#   VERIFIED 维持 False 的实据）
# - /dashboard/reports 直达路由 45s 渲染全空（0 控件 0 链接）——月度报表/
#   Exports 真实入口待钉（疑需从门户内导航进入，或报表区在 Performance/
#   Finance 下拉；--probe 会在登录后 dump 导航链接可续查）
# - DataDome 挑战墙再立（2026-12-20 12:12-12:52 NZDT 泳道17 实测）：真
#   Chrome headed persistent profile 会话判定失效（访问 /login 不弹回
#   /dashboard），登录页渲染 geo.captcha-delivery.com 交互挑战（正文空、
#   无表单、25s 不自解）；storage_state 路由同窗同拦。23 分钟冷却后单轮
#   重试（150s 耐心自解窗）仍拦——本泳道留痕收工（平台侧时间门；反复
#   自动化重试只会加重 DataDome 评分，恢复靠时间+人工首登窗口）。
#   证据快照 scripts/tests/fixtures/viator-datadome-20261220.json
# - 转机 2026-12-21 08:10-08:13 NZDT（headed 真 Chrome persistent profile
#   三连探针，当日预算 3/3 用满）：DataDome 已放行——会话复用零挑战直进
#   /dashboard 与 /reports/performance-trends，无 captcha-delivery 痕迹。
#   月报源落点已现形但交互未钉：performance-trends 副题明示「Select date
#   ranges based on the time of booking」（KPI 对比项=previous period，
#   非 30 天硬窗），页内 Export to CSV (Raw Data) 出口在位，Finance 独立
#   路由 /finance 也在导航 dump——下一批探针（1-2 次）钉日期范围控件+
#   瓦片/CSV 选择器，再置 VIATOR_WINDOW_VERIFIED。当前窗 KPI 全零
#   （Visitors 2/Bookings 0/Commission $0.00）=账号起步期实态，2026-11
#   月值仍须读月窗实据不推零。证据截图 evidence/20261220T191014Z、
#   20261220T191313Z-probe-viator.png
VIATOR_DASHBOARD_URL = ""  # /dashboard 瓦=last 30 days 硬窗（12-20/21 实证）不用
# 月报源=performance-trends（2026-12-21 早泳道实证：副题「Select date ranges
# based on the time of booking」+ KPI 对比=vs previous period + Export to CSV
# (Raw Data) 出口 + /finance 独立路由）。默认窗=滚动 30 天（OCR 证据：
# 触发器文本「Nov 21, 2026 Dec 20, 2026」），须交互选上一完成月。
VIATOR_TRENDS_URL = "https://partners.viator.com/reports/performance-trends"
VIATOR_TILE_SELECTOR = "[class*=\"_gridItem_\"]"  # trends 页 KPI 瓦容器
    # （12-21 探针实证：role=button div._gridItem_mlxag_43，文本=blob
    # 「标题 值 0.0% vs previous period」——viator_read_tiles 按精确标题
    # 前缀解析，title/value 子选择器无独立元素可钉故置空不用）
VIATOR_TILE_TITLE_SELECTOR = ""  # blob 单串形态无独立标题元素（保留兼容）
VIATOR_TILE_VALUE_SELECTOR = ""  # 同上
VIATOR_COMMISSION_TITLE = "Gross Commission"  # 佣金瓦片标题（OCR 12-21 实证词形）
VIATOR_BOOKINGS_TITLE = "Gross Bookings"  # 订单数瓦片标题（OCR 12-21：计数瓦；
    # 「Gross Booking Value」才是金额瓦，勿混——探针复核后钉死）
VIATOR_WINDOW_VERIFIED = True  # 2026-12-21 interact 探针实测：Last Month 预设
    # 点选即生效（触发器回读 Nov 1, 2026 / Nov 30, 2026），KPI 瓦按新窗渲染
    # （Visitors 3 / Gross Bookings 0 / Gross Commission $0.00），Export to CSV
    # 出口在位——月窗=上一完成月语义实证成立

# performance-trends 日期控件交互链（PROBE-PENDING → 12-21 interact 探针钉死；
# 空串=同步硬失败。交互语义：点触发器→面板（预设项或日历翻月选日）→apply→
# 触发器文本回读判定窗体生效（window_applied））
VIATOR_DATE_TRIGGER_SELECTOR = (
    "input.jumpstart_ui__Input__formInput"
)  # 日期范围触发器=一对 jumpstart input（start+end，.first=start；2026-12-21
    # interact 探针实证：OCR 锚点(109,391)+elementFromPoint 宿主定位，点 start
    # 弹选窗面板；input_value 只存单端日期（start='Nov 1, 2026'），选窗后
    # nth(0)+nth(1) 拼读判窗生效。面板开时全页 3 个同款 input（第 3 个在
    # 面板内），nth(0)/nth(1)=工具栏对——窗体回读兜底防点错）
VIATOR_DATE_PANEL_SELECTOR = (
    "[class*=\"_datePicker_\"]"
)  # 触发器点击弹出的选窗面板（12-21 探针实证：预设列+rdp 双月日历容器
    # _datePicker_tphud_92；内含 _dateRangePickerCalendar_1bo9j_33）
VIATOR_DATE_PRESET_SELECTOR = (
    "[class*=\"_dateRangeOption_\"]"
)  # 「Last Month <月> 1 – <末日>, <年>」预设钮（探针实证九项预设列：This/
    # Last Week、This Month、Last 30 Days、Last Month、Last 3/6 Months、
    # YTD、All Time；点选即生效，无 Apply 钮）
VIATOR_DATE_PREV_MONTH_SELECTOR = (
    "[aria-label=\"Go to the Previous Month\"]"
)  # 日历「上月」chevron（rdp-button_previous；备用路径常量，现预设路径优先）
VIATOR_DAY_CELL_SELECTOR = "[role=gridcell]"  # rdp 日格（备用路径常量）
VIATOR_DATE_APPLY_SELECTOR = ""    # 无 Apply 钮（12-21 探针实证预设点选即生效；
    # 常量留空=同步路径不点 apply，window_applied 回读兜底）
VIATOR_EXPORT_CSV_TEXT = "Export to CSV"  # 出口文本（presence/可点性探针核对用）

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
    仍非 0——告警通道缺失本身也该被看见）。网络抖动按 TG_ALERT_ATTEMPTS
    重试（线性退避），全败才放弃并留 WARN。"""
    tg = load_tg_env()
    if tg is None:
        log("WARN tg.env 未找到（告警未发出；exit 仍非 0）")
        return
    token, chat_id = tg
    POLITE.wait()
    req = urllib.request.Request(
        f"https://api.telegram.org/bot{token}/sendMessage",
        data=urllib.parse.urlencode({
            "chat_id": chat_id,
            "text": text[:3800],
        }).encode(),
    )
    last_exc: Exception | None = None
    for attempt in range(1, TG_ALERT_ATTEMPTS + 1):
        try:
            with urllib.request.urlopen(req, timeout=20) as resp:
                resp.read()
            log("TG 告警已送达"
                + (f"（第 {attempt} 次尝试成功）" if attempt > 1 else ""))
            return
        except OSError as exc:
            last_exc = exc
            if attempt < TG_ALERT_ATTEMPTS:
                time.sleep(TG_ALERT_BACKOFF_S * attempt)
    log(f"WARN TG 告警发送失败（{TG_ALERT_ATTEMPTS} 次尝试）: {last_exc}")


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


def _persist_session_cookies(context, days: int = 30) -> int:
    """persistent profile 会话续命桥（2026-12-19 判例）：Auth0 在
    partner-auth 域下发的 SSO 会话 cookie 是 session cookie（expires=-1），
    浏览器关闭即清、persistent profile 根本不落盘——结果每次启动都被打回
    /u/login 全量重登（History 当日 6+ 轮完整登录链实证）。原地改写为
    days 天持久后 Chrome 即刻落盘，下次启动走 SSO 静默复用。
    返回改写条数；只动 session cookie，已持久的（sess/cf_clearance）不碰。"""
    converted = 0
    try:
        cookies = context.cookies()
    except Exception as exc:  # noqa: BLE001 — 桥接失败不阻断取数主链
        log(f"WARN cookie 枚举失败（桥接跳过）: {type(exc).__name__}: {exc}")
        return 0
    for c in cookies:
        # 会话级判定用 expires<=0（本机 Playwright cookies() 无 "session" 键，
        # 2026-12-19 判例：按 session 键过滤恒空转 0 条）。
        if c.get("expires", -1) > 0:
            continue
        patch = {k: c[k] for k in
                 ("name", "value", "domain", "path", "httpOnly", "secure",
                  "sameSite") if c.get(k) not in (None, "")}
        patch["expires"] = int(time.time()) + days * 86400
        try:
            context.add_cookies([patch])
            converted += 1
        except Exception as exc:  # noqa: BLE001 — 单条失败跳过不致命
            log(f"WARN cookie {c.get('name')}（{c.get('domain')}）"
                f"持久化失败: {type(exc).__name__}: {exc}")
    if converted:
        log(f"会话级 cookie 已转持久 {converted} 条（{days} 天）"
            f"——下次启动 SSO 静默复用")
    return converted


def shot(page, name: str, screenshot_dir: Path) -> str:
    """证据截图：业务数字只落本机 evidence 目录（不进 TG/库），路径进日志。
    截图失败不阻断取数主链路。"""
    try:
        screenshot_dir.mkdir(parents=True, exist_ok=True)
        os.chmod(screenshot_dir, 0o700)
    except OSError:
        pass
    path = screenshot_dir / (
        datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ") + f"-{name}.png")
    try:
        page.screenshot(path=str(path), full_page=True)
        log(f"截图证据: {path}")
    except Exception as exc:  # noqa: BLE001 — 截图失败不阻断取数
        log(f"WARN 截图失败 {name}: {type(exc).__name__}: {exc}")
        path = Path("")
    return str(path)


class BrowserSession:
    """三级浏览器会话（逐级降级，指纹真实度递增）：

    1. 默认（launchd 原路径）：内置 Chromium + storage_state。
    2. --browser-channel chrome + --user-data-dir：真 Chrome 二进制 +
       常驻 profile（launch_persistent_context；cookie 归宿在 profile，
       跳过 storage_state；两平台共用一 context 按域隔离）。
    3. --cdp-spawn / --cdp-endpoint：connect_over_cdp 复用独立真 Chrome
       实例（退出只断连不杀远端）。

    headed（--headless false）反爬通过率远高于 headless：登录首装用 headed，
    通过后 headless 能过则 launchd 优先 headless（#720 泳道约定）。"""

    AUTOMATION_OFF = "--disable-blink-features=AutomationControlled"

    def __init__(self, pw, channel: str = "", headless: bool = True,
                 user_data_dir: str = "", cdp_endpoint: str = "",
                 cdp_spawn: bool = False) -> None:
        self.persistent = False
        self.spawned_proc: subprocess.Popen | None = None
        self._ctx = None
        self._close = None
        self._closed = False
        if cdp_spawn and not cdp_endpoint:
            self._spawn_chrome()
            cdp_endpoint = f"http://127.0.0.1:{CDP_PORT}"
        if cdp_endpoint:
            self._browser = pw.chromium.connect_over_cdp(
                cdp_endpoint, timeout=NAV_TIMEOUT_MS)
            self._ctx = (self._browser.contexts[0] if self._browser.contexts
                         else self._browser.new_context())
            self.persistent = True  # cookie 归宿在远端浏览器本身
            self._close = self._browser.close  # 只断连，不杀远端 Chrome
            log(f"CDP 连接: {cdp_endpoint}")
        elif user_data_dir:
            udd = Path(user_data_dir).expanduser()
            udd.mkdir(parents=True, exist_ok=True)
            os.chmod(udd, 0o700)
            self._ctx = pw.chromium.launch_persistent_context(
                str(udd), channel=channel or None, headless=headless,
                args=[self.AUTOMATION_OFF])
            self.persistent = True
            self._close = self._ctx.close
            log(f"persistent profile: {udd}（channel={channel or 'chromium'}"
                f" headless={headless}）")
        else:
            self._browser = pw.chromium.launch(channel=channel or None,
                                               headless=headless,
                                               args=[self.AUTOMATION_OFF])
            self._close = self._browser.close

    def _spawn_chrome(self) -> None:
        """第三级降级：9222 调试口拉起独立真 Chrome 实例（独立 profile，
        非用户日常实例；headed）。退出时随 BrowserSession.close 一并回收。"""
        CDP_PROFILE_DIR.mkdir(parents=True, exist_ok=True)
        os.chmod(CDP_PROFILE_DIR, 0o700)
        self.spawned_proc = subprocess.Popen(
            [CHROME_APP, f"--remote-debugging-port={CDP_PORT}",
             f"--user-data-dir={CDP_PROFILE_DIR}", "--no-first-run",
             "--no-default-browser-check", self.AUTOMATION_OFF, "about:blank"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        deadline = time.monotonic() + 20
        while time.monotonic() < deadline:
            POLITE.wait()
            try:
                with urllib.request.urlopen(
                        f"http://127.0.0.1:{CDP_PORT}/json/version",
                        timeout=2) as resp:
                    resp.read()
                log(f"CDP Chrome 已就绪（pid={self.spawned_proc.pid} "
                    f"profile={CDP_PROFILE_DIR}）")
                return
            except OSError:
                time.sleep(1.0)
        raise SyncError("CDP Chrome 20s 内未就绪（9222 端口无响应）")

    def make_ctx(self, storage: Path):
        """persistent/CDP 模式共用同一 context（按域隔离互不污染）；
        launchd 原路径按 storage_state 新建。"""
        if self._ctx is not None:
            return self._ctx
        return self._browser.new_context(
            storage_state=str(storage) if storage.is_file() else None)

    def save_storage(self, ctx, path: Path) -> None:
        """storage_state 只在 launchd 原路径有意义；persistent/CDP 的 cookie
        已常驻 profile/远端，导出反而制造第二份敏感落盘——改为会话 cookie
        持久桥（滚动续命，Auth0 SSO cookie 每次取数后重新钉 30 天）。"""
        if self.persistent:
            _persist_session_cookies(ctx)
            return
        _save_storage(ctx, path)

    def close(self) -> None:
        if self._closed:
            return
        self._closed = True
        try:
            if self._close:
                self._close()
        finally:
            if self.spawned_proc is not None:
                self.spawned_proc.terminate()
                try:
                    self.spawned_proc.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    self.spawned_proc.kill()


def _session_valid(page, session_url_re: str, login_url_hint: str) -> bool:
    """打开登录入口判定会话有效性：被 SSO 链弹回门户（URL 命中
    session_url_re）=有效；登录表单一出现=确定无效提前返回（省一次凭据
    提交）；轮询窗口内仍困在登录流=无效。

    GYG 弹回链多跳且慢（2026-12-19 History 实证 /en-us/login→authorize→
    resume→?code→redirect-home→/en-us/，每跳约 1s），轮询 12s 留足余量；
    CF 挑战卡门也走超时=无效分支，交由登录链取证硬失败。"""
    page.goto(login_url_hint, wait_until="domcontentloaded",
              timeout=NAV_TIMEOUT_MS)
    deadline = time.monotonic() + 12
    while time.monotonic() < deadline:
        if re.search(session_url_re, page.url):
            return True
        if page.locator("#username, input[name='email']").count() > 0:
            return False
        page.wait_for_timeout(1_000)
    return False


def gyg_login(page, creds: GyxCredentials, screenshot_dir: Path = EVIDENCE_DIR) -> None:
    """GYG 登录链（2026-12-18 实证）：/u/login 邮箱→密码→回车 → OTP 页
    TOTP + 点 label 文字勾记住设备 → 落 partner-analyzer。
    表单不出现（反爬拦）时先落失败现场截图再抛——证据面。"""
    log("GYG 登录开始")
    page.goto(GYG_LOGIN_URL, wait_until="domcontentloaded",
              timeout=NAV_TIMEOUT_MS)
    try:
        page.wait_for_selector(GYG_EMAIL_SELECTOR, timeout=LOGIN_TIMEOUT_MS)
    except Exception:  # noqa: BLE001 — 反爬拦死现场先取证再硬失败
        shot(page, "gyg-login-blocked", screenshot_dir)
        log(f"FAIL GYG 登录表单未出现（page url={page.url[:100]} title="
            f"{page.title()[:60]!r}）——反爬挑战未通过")
        raise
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


def viator_login(page, creds: GyxCredentials,
                 screenshot_dir: Path = EVIDENCE_DIR) -> None:
    """Viator 登录链（2026-12-18/20 实证）：name=email/password；回车不提交，
    点表单域 button[type=submit]（「Sign in」）。无 MFA。表单不出现
    （DataDome 拦）时先取证再硬失败。落地 /dashboard 约 5s（2026-12-20）。"""
    log("Viator 登录开始")
    page.goto(VIATOR_LOGIN_URL, wait_until="domcontentloaded",
              timeout=NAV_TIMEOUT_MS)
    try:
        page.wait_for_selector(VIATOR_EMAIL_SELECTOR, timeout=LOGIN_TIMEOUT_MS)
    except Exception:  # noqa: BLE001 — 反爬拦死现场先取证再硬失败
        shot(page, "viator-login-blocked", screenshot_dir)
        log(f"FAIL Viator 登录表单未出现（page url={page.url[:100]}）"
            f"——DataDome/风控未通过")
        raise
    page.fill(VIATOR_EMAIL_SELECTOR, creds.viator_email)
    POLITE.wait()
    page.fill(VIATOR_PASSWORD_SELECTOR, creds.viator_password)
    POLITE.wait()
    try:
        page.locator(VIATOR_SIGNIN_SELECTOR).first.click(timeout=20_000)
    except Exception:  # noqa: BLE001 — 提交钮缺失现场取证再硬失败
        shot(page, "viator-signin-missing", screenshot_dir)
        raise
    page.wait_for_url(re.compile(VIATOR_LANDED_URL_RE),
                      timeout=LOGIN_TIMEOUT_MS)
    log(f"Viator 登录完成 → {page.url[:80]}")


@dataclass
class PlatformFetch:
    commission: float      # 平台原始币种金额（GYG=USD，Viator=NZD）
    bookings: int


# Tile actions/菜单/对话框控件的 a11y 文本是 VisuallyHidden 节点（12-27 探针
# 实证：常规 Playwright click 被 overlay/sticky header 拦截重试到超时）——
# JS 直点含目标文本的元素，绕过命中测试。JS 与瓦片点击流程逐字对齐
# 2026-12-27 08:15 探针 6 全链实证版（自有变体曾出现「菜单开但项不激活」
# 竞态，探针原版三连发全过——细节差异不追，实证版即钉死版）。
GYG_JS_CLICK_CONTAINS = """(txt) => {
  const els = Array.from(document.querySelectorAll(
    'button, [role="button"], [role="menuitem"], [role="option"], '
    + '[role="listbox"] *, [role="radio"], a'));
  const hit = els.find(e => (e.textContent || '').trim().includes(txt));
  if (!hit) return 'NOT_FOUND';
  hit.click();
  return 'CLICKED: ' + hit.tagName + '::' + (hit.textContent || '').trim();
}"""
GYG_JS_CLICK_EXACT = """(txt) => {
  const els = Array.from(document.querySelectorAll(
    'button, [role="button"], [role="menuitem"], [role="option"], '
    + '[role="listbox"] *, [role="radio"], a'));
  const hit = els.find(e => (e.textContent || '').trim() === txt);
  if (!hit) return 'NOT_FOUND';
  hit.click();
  return 'CLICKED: ' + hit.tagName;
}"""
# Breakdown 瓦定位→瓦内 Tile actions 钮直点（locator 迭代 + inner_text 匹配，
# 与探针 6 版逐字同构）
GYG_JS_TILE_ACTION_CLICK = """(title) => {
  const tiles = Array.from(document.querySelectorAll(
    '[class*="styles__StyledTile"]'));
  const tile = tiles.find(t => (t.innerText || '').includes(title));
  if (!tile) return 'TILE_NOT_FOUND';
  const btn = Array.from(tile.querySelectorAll('button'))
    .find(b => (b.textContent || '').includes('Tile actions'));
  if (!btn) return 'BTN_NOT_FOUND';
  btn.click();
  return 'CLICKED';
}"""


def _gyg_looker_frame(page):
    """等 393 iframe 到最终态 URL（SSO 中转 login/embed%2F...态不命中），
    20s 轮询；超时带全部 frame URL 现场取证硬失败。"""
    deadline = time.monotonic() + 20
    while time.monotonic() < deadline:
        for f in page.frames:
            if re.search(GYG_LOOKER_FRAME_RE, f.url):
                return f
        page.wait_for_timeout(1_000)
    found = [f.url[:120] for f in page.frames]
    raise SyncError(
        f"GYG 393 iframe 未就位（frames={found}）——门户 DOM 漂移硬失败")


def _gyg_js_click(frame, js: str, text: str, what: str) -> None:
    try:
        res = frame.evaluate(js, text)
    except Exception as exc:  # noqa: BLE001 — 现场取证后硬失败
        raise SyncError(
            f"GYG {what} JS 点击执行失败: {type(exc).__name__}: {exc}") from exc
    if "NOT_FOUND" in str(res):
        raise SyncError(
            f"GYG {what} 未找到（text={text!r}）——词形漂移硬失败不猜")


def parse_gyg_breakdown_csv(path: Path) -> tuple[float, int]:
    """Breakdown CSV totals 行解析（2026-12-27 实证形）：
    头行=列名（Date (Day/Week/Month),Visitors,Bookings,Conversion rate,
    Potential income），数据行=逐日（可空格），末行=空日期 totals 行。
    列按头名定位（防列序漂移）；列头漂移/totals 缺失/空 totals 格/负值=
    硬失败不猜数。收入列词形 Potential income（口径 caveat 见常量注）。"""
    with path.open(newline="", encoding="utf-8-sig") as fh:
        rows = [r for r in csv.reader(fh) if r]
    if len(rows) < 2:
        raise SyncError(f"GYG CSV 行数不足: {path.name}（{len(rows)} 行）")
    header = [h.strip() for h in rows[0]]
    for want in (GYG_CSV_BOOKINGS_HEADER, GYG_CSV_INCOME_HEADER):
        if want not in header:
            raise SyncError(
                f"GYG CSV 列头漂移: {want!r} 不在 {header[:8]}——硬失败不猜列")
    i_book = header.index(GYG_CSV_BOOKINGS_HEADER)
    i_inc = header.index(GYG_CSV_INCOME_HEADER)
    need = max(i_book, i_inc)
    totals = None
    for r in rows[1:]:
        if not r[0].strip() and len(r) > need:
            totals = r
            break
    if totals is None:
        raise SyncError(
            "GYG CSV totals 行缺失（空日期行）——Looker 结构漂移，硬失败不猜数")
    if not totals[i_book].strip() or not totals[i_inc].strip():
        raise SyncError(
            f"GYG totals 格为空（bookings={totals[i_book]!r} "
            f"income={totals[i_inc]!r}）——语义不明不猜，先人工核 evidence CSV")
    bookings = parse_count(totals[i_book])
    commission = parse_money(totals[i_inc])
    if commission < 0 or bookings < 0:
        raise SyncError(
            f"GYG totals 负值异常: commission={commission} "
            f"bookings={bookings}——硬失败")
    return commission, bookings


def gyg_fetch(page, month: str) -> PlatformFetch:
    """GYG Analytics CSV 导出取数（USD 口径；2026-12-27 钉死，路径比选
    结论/口径 caveat 见常量注）。

    全链：门户 overview → 393 iframe goto 月窗 embed URL（chip 回读核验
    月窗生效，未生效不读数）→ Breakdown 瓦 Tile actions → Download data
    → 对话框 Format 选 CSV → Download → expect_download 落 evidence/ →
    totals 行解析（Bookings / Potential income）。月窗仅支持默认目标月
    （相对窗参数 N=1 已实证；更老月份硬失败不猜窗）。"""
    if not GYG_ANALYTICS_URL:
        raise ProbePending("GYG_ANALYTICS_URL 未钉死（PROBE-PENDING）——先跑 --probe")
    if not GYG_MONTH_CHIP_TEXT:
        raise ProbePending("GYG_MONTH_CHIP_TEXT 未钉死（月窗回读判据缺失）")
    cur = last_completed_month()
    if month != cur:
        raise SyncError(
            f"GYG Looker 相对月窗仅实证 N=1（{cur}）；目标月 {month} 的"
            "「N months ago」词形未实证——硬失败不猜窗（老月补探后放开）")
    POLITE.wait()
    page.goto(GYG_ANALYTICS_URL, wait_until="domcontentloaded",
              timeout=NAV_TIMEOUT_MS)
    page.wait_for_timeout(12_000)  # 门户 SPA + Looker iframe 挂载/SSO
    frame = _gyg_looker_frame(page)
    POLITE.wait()
    frame.goto(GYG_LOOKER_EMBED_TPL.format(rel=GYG_LOOKER_MONTH_PARAM),
               wait_until="domcontentloaded", timeout=NAV_TIMEOUT_MS)
    page.wait_for_timeout(15_000)  # Looker 数据渲染
    body = " ".join((frame.locator("body").inner_text() or "").split())
    if GYG_MONTH_CHIP_TEXT not in body:
        raise SyncError(
            f"GYG 月窗 chip 未回读出「{GYG_MONTH_CHIP_TEXT}」（frame url="
            f"{frame.url[:120]}）——月窗未生效不读数")
    # 瓦菜单 → Download data → 对话框挂载（轮询 8s；JS 合成点击偶发不触
    # React 处理器——2026-12-27 dry-run 实证一次「点了但对话框不出」，
    # 整链重试一次，Escape 复位后重开）
    opened = False
    last_res = ""
    for attempt in (1, 2):
        res = frame.evaluate(GYG_JS_TILE_ACTION_CLICK, GYG_CSV_TILE_TITLE)
        if res != "CLICKED":
            raise SyncError(
                f"GYG {GYG_CSV_TILE_TITLE} 瓦 Tile actions 未点到（{res}）"
                "——DOM 漂移硬失败")
        page.wait_for_timeout(2_000)
        _gyg_js_click(frame, GYG_JS_CLICK_CONTAINS, GYG_CSV_MENU_TEXT,
                      "Download data 菜单项")
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            body = " ".join((frame.locator("body").inner_text()
                             or "").split())
            if "Add query metadata sheet" in body:  # 对话框独有文本
                opened = True
                break
            page.wait_for_timeout(1_000)
        if opened:
            break
        last_res = f"attempt{attempt}: 对话框未挂载"
        page.keyboard.press("Escape")
        page.wait_for_timeout(1_500)
    if not opened:
        raise SyncError(
            f"GYG 下载对话框未挂载（Download data 后 8s×2；{last_res}）"
            "——交互竞态硬失败")
    log(f"GYG 下载对话框已挂载（attempt {attempt}）")
    page.wait_for_timeout(500)
    # 对话框 Format 自定义 select：点开。默认值形曾为「Excel Spreadsheet
    # (Excel 2007 or later)」（12-27 探针实证），但平台会记忆尾次下载格式
    # ——按「首个非 checkbox 可见 input」定位不钉值形；找不到则点「Format」
    # 标签文本兜底（对话框挂载已由上文独有文本确认）。
    try:
        res = frame.evaluate(
            """() => {
              const inputs = Array.from(document.querySelectorAll('input'))
                .filter(i => { const r = i.getBoundingClientRect();
                               return r.width > 0 && r.height > 0; });
              const el = inputs.find(i => i.type !== 'checkbox');
              if (!el) return 'FORMAT_INPUT_NOT_FOUND';
              el.click(); el.focus();
              return 'CLICKED: ' + (el.value || '').slice(0, 40);
            }""")
        if res == "FORMAT_INPUT_NOT_FOUND":
            res = frame.evaluate(GYG_JS_CLICK_EXACT, "Format")
    except Exception as exc:  # noqa: BLE001
        raise SyncError(
            f"GYG Format 控件 JS 执行失败: {type(exc).__name__}: {exc}") from exc
    if not str(res).startswith("CLICKED"):
        shot(page, f"gyg-format-fail-{month}", EVIDENCE_DIR)
        try:
            body = " ".join((frame.locator("body").inner_text()
                             or "").split())
            inputs_dbg = frame.evaluate(
                "() => Array.from(document.querySelectorAll('input'))"
                ".map(i => (i.type || '?') + ':' +"
                " (i.value || '').slice(0, 30) + ':w'"
                "+ Math.round(i.getBoundingClientRect().width)"
                ").join(' | ')")
            log(f"FAIL 对话框现场: body={body[:400]!r} "
                f"inputs={inputs_dbg!r}")
        except Exception:  # noqa: BLE001 — 取证失败不掩盖原错
            pass
        raise SyncError(
            f"GYG 下载对话框 Format 控件未点到（{res}）——词形漂移硬失败")
    page.wait_for_timeout(2_000)
    _gyg_js_click(frame, GYG_JS_CLICK_EXACT, GYG_CSV_FORMAT_OPTION_TEXT,
                  "CSV 格式选项")
    page.wait_for_timeout(1_500)
    ensure_state_dir()
    dest = EVIDENCE_DIR / f"gyg-breakdown-{month}.csv"
    try:
        with page.expect_download(timeout=45_000) as dl_info:
            _gyg_js_click(frame, GYG_JS_CLICK_EXACT, GYG_CSV_CONFIRM_TEXT,
                          "下载确认钮")
        dl_info.value.save_as(str(dest))
    except Exception as exc:  # noqa: BLE001 — 先取证再硬失败
        shot(page, f"gyg-csv-fail-{month}", EVIDENCE_DIR)
        raise SyncError(
            f"GYG CSV 下载失败: {type(exc).__name__}: {exc}") from exc
    log(f"GYG Breakdown CSV 已落证据: {dest}")
    commission_usd, bookings = parse_gyg_breakdown_csv(dest)
    return PlatformFetch(commission=commission_usd, bookings=bookings)


def viator_select_month(page, month: str) -> None:
    """performance-trends 选上一完成月（2026-12-21 interact 探针实证交互链）：

    1. 点触发器 input.jumpstart_ui__Input__formInput → 弹
       _datePicker_tphud_92 面板（预设列 + rdp 双月日历）
    2. 点「Last Month <月> 1 – <末日>, <年>」预设钮（_dateRangeOption_）——
       预设文本含动态日期，按目标月拼期望文本 has_text 定位；平台该预设
       无 Apply 钮（点选即生效关面板，12-21 探针实证 apply 候选零匹配）
    3. 回读触发器值判定窗体生效（window_applied 两词形），不生效=SyncError
       （上层 with_retry_once 重试一次）

    页面动作定额：触发器+预设=2 次（远低于 ≤6 红线）。"""
    rng = month_range(month)
    page.locator(VIATOR_DATE_TRIGGER_SELECTOR).first.click(timeout=15_000)
    if not VIATOR_DATE_PANEL_SELECTOR:
        raise ProbePending("VIATOR_DATE_PANEL_SELECTOR 未钉死（PROBE-PENDING）")
    page.wait_for_selector(VIATOR_DATE_PANEL_SELECTOR, timeout=10_000)
    if not VIATOR_DATE_PRESET_SELECTOR:
        raise ProbePending(
            "VIATOR_DATE_PRESET_SELECTOR 未钉死（PROBE-PENDING）——"
            "12-21 探针实证预设钮 _dateRangeOption_ 为最省动作路径")
    # 预设定位走 Python 侧 inner_text 匹配（12-21 dry-run 实测判例：按钮
    # textContent 混入「Created with Sketch.」SVG 噪声打断词序列，Playwright
    # filter(has_text=) 正则撞噪声不中；safe_inner_text 出的是干净显示文本）。
    # 枚举 + 「Last Month」前缀 + window_applied 全区间核对双保险——平台预设
    # 月份与目标月不符（词形漂移/月份边界）时诚实硬失败。
    deadline = time.monotonic() + 10
    preset_el = None
    while preset_el is None:
        for el in page.locator(VIATOR_DATE_PRESET_SELECTOR).all():
            txt = " ".join(safe_inner_text(el).split())
            if txt.startswith("Last Month") and window_applied(txt, rng):
                preset_el = el
                break
        if preset_el is not None or time.monotonic() >= deadline:
            break
        page.wait_for_timeout(500)
    if preset_el is None:
        # 现场取证（面板态/预设全集/触发器对值）再硬失败——词形漂移判别用
        try:
            presets = [" ".join(safe_inner_text(el).split())[:40]
                       for el in page.locator(
                           VIATOR_DATE_PRESET_SELECTOR).all()[:12]]
            ivals = []
            for i in range(3):
                try:
                    ivals.append(page.locator(VIATOR_DATE_TRIGGER_SELECTOR)
                                 .nth(i).input_value())
                except Exception:  # noqa: BLE001
                    break
            log(f"FAIL 预设现场取证: url={page.url[:80]} "
                f"panel_count="
                f"{page.locator(VIATOR_DATE_PANEL_SELECTOR).count()} "
                f"preset_count="
                f"{page.locator(VIATOR_DATE_PRESET_SELECTOR).count()} "
                f"presets={presets} trigger={ivals}")
        except Exception as diag_exc:  # noqa: BLE001
            log(f"FAIL 现场取证自身失败: {type(diag_exc).__name__}")
        raise SyncError(
            f"Viator「Last Month」预设未命中期望区间 "
            f"（want {rng.start_label}..{rng.end_label}）——窗体词形漂移，"
            "硬失败不猜")
    preset_el.click(timeout=8_000)
    page.wait_for_timeout(2_000)
    # 触发器=一对 jumpstart input（start+end；12-21 探针实证 input_value 只存
    # 单端日期「Nov 1, 2026」，OCR 可见的双日期=两 input 并排渲染）
    vals: list[str] = []
    for i in range(2):
        try:
            vals.append(page.locator(VIATOR_DATE_TRIGGER_SELECTOR)
                        .nth(i).input_value())
        except Exception:  # noqa: BLE001 — 第二个 input 缺位时空串兜底
            vals.append("")
    raw = " ".join(v for v in vals if v)
    if not window_applied(raw, rng):
        raise SyncError(
            f"Viator 月窗选后触发器未回读出目标区间（got={raw[:60]!r} "
            f"want≈{rng.start_label}..{rng.end_label}）")


def viator_read_tiles(page) -> dict[str, str]:
    """按钉死选择器读 performance-trends KPI 瓦（blob 单串形态，12-21 探针
    实证：'[class*=_gridItem_]' role=button，文本=标题+值+对比注）。
    选择器未钉死=ProbePending；wanted 标题缺席=SyncError（不猜数）。"""
    if not VIATOR_TILE_SELECTOR:
        raise ProbePending("VIATOR_TILE_SELECTOR 未钉死（PROBE-PENDING）")
    page.wait_for_selector(VIATOR_TILE_SELECTOR, timeout=NAV_TIMEOUT_MS)
    wanted = {VIATOR_COMMISSION_TITLE: "commission",
              VIATOR_BOOKINGS_TITLE: "bookings"}
    found: dict[str, str] = {}
    seen: set[str] = set()
    for tile in page.locator(VIATOR_TILE_SELECTOR).all():
        txt = " ".join(safe_inner_text(tile).split())
        if not txt or txt in seen:
            continue
        seen.add(txt)
        try:
            hit = parse_tile_blob(txt, wanted)
        except SyncError:
            continue  # 非 KPI 瓦（或标题漂移瓦）——由 wanted 缺席检查兜底
        found.update(hit)
    missing = [k for k in ("commission", "bookings") if k not in found]
    if missing:
        raise SyncError(
            f"Viator KPI 瓦缺失: {missing}（wanted={list(wanted)}；"
            f"页面瓦文本={sorted(seen)[:8]}）——选择器漂移，硬失败不猜数")
    return found


def viator_fetch(page, month: str) -> PlatformFetch:
    """Viator performance-trends 月窗取数（NZD 口径）：直达页→选上一完成月
    （viator_select_month，失败重试一次）→读 KPI 瓦（Gross Commission=佣金、
    Gross Bookings=订单数；「Gross Booking Value」是金额瓦勿混）。

    数据正确性纪律不变：交互链/瓦片选择器未钉死=ProbePending 硬失败；
    窗体生效以触发器回读为准；绝不在未核实窗上读数。备选 CSV 路线
    （Export to CSV (Raw Data) → 解析 raw 数据）探针留待后续批次接续。"""
    if not VIATOR_TRENDS_URL:
        raise ProbePending("VIATOR_TRENDS_URL 未钉死（PROBE-PENDING）")
    if not VIATOR_WINDOW_VERIFIED:
        raise ProbePending(
            "Viator 月窗交互未经实弹核实（VIATOR_WINDOW_VERIFIED=False）"
            "——不读数不猜数；--probe-interact 钉死交互链后置 True")
    if not (VIATOR_DATE_TRIGGER_SELECTOR and VIATOR_DATE_PANEL_SELECTOR
            and VIATOR_DATE_PRESET_SELECTOR):
        raise ProbePending(
            "Viator 日期控件交互链选择器未钉死（PROBE-PENDING）——"
            "先跑 --probe-interact 钉死并填常量")
    POLITE.wait()

    def _once():
        page.goto(VIATOR_TRENDS_URL, wait_until="domcontentloaded",
                  timeout=NAV_TIMEOUT_MS)
        page.wait_for_timeout(8_000)  # SPA 挂载
        viator_select_month(page, month)
        page.wait_for_timeout(6_000)  # 数据按新窗重渲染
        return viator_read_tiles(page)

    tiles = with_retry_once(_once, "Viator 月窗取数")
    return PlatformFetch(commission=parse_money(tiles["commission"]),
                         bookings=parse_count(tiles["bookings"]))


def gyg_portal(context, page, creds: GyxCredentials | None,
               use_storage_state: bool = True) -> None:
    """确保 GYG 会话：storage_state/persistent profile 有效即复用；失效须凭据
    登录（无人值守失败则提示 --login 手动前置）。"""
    shortcut = STORAGE_GYG.is_file() if use_storage_state else True
    if shortcut and _session_valid(page, GYG_SESSION_URL_RE, GYG_LOGIN_URL):
        log("GYG 会话有效（"
            + ("storage_state" if use_storage_state else "persistent profile")
            + " 复用）")
        return
    if creds is None:
        raise SyncError(
            f"GYG 会话失效且未带凭据——在 Mac mini 跑 `--login` 手动落会话"
            f"（storage_state: {STORAGE_GYG}）")
    gyg_login(page, creds)
    if use_storage_state:
        _save_storage(context, STORAGE_GYG)
    else:
        _persist_session_cookies(context)  # SSO 会话 cookie 落盘（复用命门）


def viator_portal(context, page, creds: GyxCredentials | None,
                  use_storage_state: bool = True) -> None:
    shortcut = STORAGE_VIATOR.is_file() if use_storage_state else True
    if shortcut and _session_valid(page, VIATOR_LANDED_URL_RE,
                                   VIATOR_LOGIN_URL):
        log("Viator 会话有效（"
            + ("storage_state" if use_storage_state else "persistent profile")
            + " 复用）")
        return
    if creds is None:
        raise SyncError(
            f"Viator 会话失效且未带凭据——跑 `--login` 手动落会话"
            f"（storage_state: {STORAGE_VIATOR}）")
    viator_login(page, creds)
    if use_storage_state:
        _save_storage(context, STORAGE_VIATOR)
    else:
        _persist_session_cookies(context)


# ------------------------------------------------------------- probe 模式 ----


def safe_inner_text(el) -> str:
    """inner_text 但 SVG/非 HTMLElement 节点抛 "Node is not an HTMLElement"
    时返回空串（2026-12-21 Viator performance-trends 探针实证：[class*=filter]
    会命中 SVG 节点把整个 dump 炸掉）。"""
    try:
        return el.inner_text() or ""
    except Exception:  # noqa: BLE001 — 单元素炸不出整轮探针
        return ""


def probe_dump(page, url: str, portal: str, frame_goto: str = "") -> None:
    """dump 候选瓦片/筛选元素（tag#id.class + 文本摘要）供钉死选择器。
    仅操作者本地自查用（含业务数字，不进 TG/库）。
    frame_goto 非空：把页内首个 looker frame 导航到该 URL 后再 dump
    （Looker embed 过滤器全走 URL 参数——探月度瓦片用）。"""
    POLITE.wait()
    page.goto(url, wait_until="domcontentloaded", timeout=NAV_TIMEOUT_MS)
    page.wait_for_timeout(12_000)  # portal SPA + Looker iframe 挂载
    if frame_goto:
        target = next((f for f in page.frames if "looker" in f.url), None)
        if target is None:
            print("  -- frame-goto: 页内无 looker frame 可导航 --")
        else:
            print(f"  -- frame-goto {frame_goto[:160]} --")
            target.goto(frame_goto, wait_until="domcontentloaded",
                        timeout=NAV_TIMEOUT_MS)
            page.wait_for_timeout(15_000)  # Looker 数据渲染
    else:
        page.wait_for_timeout(8_000)
    print(f"\n===== {portal} 探针 @ {url}（page url={page.url}）=====")
    hints = ["[data-testid]", "[class*=tile]", "[class*=Tile]",
             "[class*=kpi]", "[class*=card]", "[class*=stat]",
             "[class*=filter]", "[role=button]"]
    seen: set[str] = set()
    for hint in hints:
        for el in page.locator(hint).all()[:120]:
            txt = " ".join(safe_inner_text(el).split())[:90]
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
    # 页面链接（发现 Analytics/Dashboard/Reports/Exports 入口 URL 用）
    try:
        links = page.evaluate(
            "() => Array.from(document.querySelectorAll('a[href]'))"
            ".map(a => (a.innerText || '').trim().slice(0, 50) + ' :: ' + a.href)"
            ".slice(0, 100)")
        if links:
            print(f"  -- links ({len(links)}) --")
            for l in links:
                print(f"    {l}")
    except Exception:  # noqa: BLE001 — 链接枚举失败不致命
        pass
    # iframe 枚举（Looker 嵌 iframe 是 #720 已知形态）+ 帧内候选瓦片/正文
    try:
        for f in page.frames:
            if f.url in ("about:blank",) or "usercentrics" in f.url:
                continue
            if len(page.frames) > 1:
                print(f"  -- frame {f.name!r} :: {f.url[:300]} --")
            # 帧内瓦片候选（Looker tile/vis 类）
            fhints = ["[data-testid]", "[class*=tile]", "[class*=Tile]",
                      "[class*=vis]", "[class*=Title]", "[class*=title]"]
            fseen: set[str] = set()
            for hint in fhints:
                try:
                    els = f.locator(hint).all()[:60]
                except Exception:  # noqa: BLE001 — 跨域帧不可枚举
                    continue
                for el in els:
                    txt = " ".join(safe_inner_text(el).split())[:90]
                    if not txt or txt in fseen:
                        continue
                    fseen.add(txt)
                    cls = el.evaluate(
                        "e => (e.className && e.className.baseVal !== undefined)"
                        " ? e.className.baseVal : String(e.className || '')")
                    print(f"    [{hint}] class={str(cls)[:70]!r} text={txt!r}")
            # 帧内正文摘要（找 Income/Bookings 词形与数值排布）
            try:
                body_txt = " ".join(
                    (f.locator("body").inner_text() or "").split())
                if body_txt:
                    print(f"    [body] {body_txt[:4000]!r}")
            except Exception:  # noqa: BLE001
                pass
            # Looker 帧内表格逐格 dump（Breakdown 等数据表）
            if "looker" in f.url:
                try:
                    for tbl in f.locator("table").all()[:5]:
                        print("    -- table --")
                        for row in tbl.locator("tr").all()[:30]:
                            cells = row.locator("th,td").all()
                            vals = []
                            for c in cells[:14]:
                                vals.append(" ".join(
                                    (c.inner_text() or "").split())[:24])
                            print("      | " + " | ".join(vals))
                except Exception:  # noqa: BLE001
                    pass
                # 单值 KPI 瓦片的数值常渲染为 SVG <text>（inner_text 盲区）
                try:
                    svg_texts = f.evaluate(
                        "() => Array.from(document.querySelectorAll("
                        "'svg text')).map(t => (t.textContent || '').trim()"
                        ").filter(Boolean).slice(0, 120)")
                    if svg_texts:
                        print("    -- svg texts --")
                        for t in svg_texts:
                            print(f"      {t!r}")
                except Exception:  # noqa: BLE001
                    pass
    except Exception:  # noqa: BLE001
        pass


# ------------------------------------------ Viator 日期控件交互探针 ----

# 触发器文本日期形（OCR 12-21 实证：「Nov 21, 2026 Dec 20, 2026」）
_DATE_TEXT_RE = re.compile(r"[A-Z][a-z]{2} \d{1,2}, \d{4}")
# 预设项文本候选（「上一（完成）月」语义；预设命中=最省动作路径）
_PRESET_TEXT_RE = re.compile(
    r"last\s+(complete\s+)?month|previous\s+month|prior\s+month", re.I)
# apply/确认钮文本候选
_APPLY_TEXTS = ("Apply", "Done", "OK", "Update", "Set dates", "Save", "Confirm")


def _dump_els(scope, hints: list[str], label: str, limit: int = 50) -> None:
    """dump 可见候选元素（tag/testid/aria/class/text 摘要）——交互探针每步
    取证用；单元素失败跳过不出整轮。"""
    print(f"  -- {label} --")
    seen: set[str] = set()
    for hint in hints:
        try:
            els = scope.locator(hint).all()[:limit]
        except Exception:  # noqa: BLE001
            continue
        for el in els:
            try:
                if not el.is_visible():
                    continue
            except Exception:  # noqa: BLE001
                continue
            txt = " ".join(safe_inner_text(el).split())[:80]
            try:
                tag = el.evaluate("e => e.tagName.toLowerCase()")
                testid = el.evaluate("e => e.getAttribute('data-testid') || ''")
                aria = el.evaluate("e => e.getAttribute('aria-label') || ''")
                cls = el.evaluate(
                    "e => (e.className && e.className.baseVal !== undefined)"
                    " ? e.className.baseVal : String(e.className || '')")
                if not txt:
                    # inner_text 盲区兜底（SVG/非常规节点，12-21 判例）
                    txt = " ".join(
                        (el.evaluate("e => e.textContent || ''")
                         or "").split())[:80]
            except Exception:  # noqa: BLE001
                continue
            cls = str(cls)[:70]
            key = f"{tag}|{testid}|{aria}|{txt}|{cls}"
            if not (txt or aria or testid) or key in seen:
                continue
            seen.add(key)
            print(f"    [{hint}] <{tag}> testid={testid!r} aria={aria!r} "
                  f"class={cls!r} text={txt!r}")


def _find_date_trigger(page) -> list[dict]:
    """找日期范围触发器候选：可见元素文本含 MMM D, YYYY；优先双日期（完整
    区间）、其次子树更小（更深节点=真触发器而非整条工具栏）。"""
    sel = ("button, [role=button], [class*=date], [class*=Date], "
           "[class*=range], [class*=Range], [class*=picker], [class*=Picker]")
    try:
        loc = page.locator(sel)
        n = loc.count()
    except Exception:  # noqa: BLE001
        return []
    cands: list[dict] = []
    for i in range(min(n, 150)):
        el = loc.nth(i)
        try:
            if not el.is_visible():
                continue
        except Exception:  # noqa: BLE001
            continue
        txt = ""
        try:
            # textContent 而非 inner_text：SVG/非常规节点 inner_text 会抛
            # "Node is not an HTMLElement"（12-21 早泳道判例），textContent 恒稳
            txt = " ".join(
                (el.evaluate("e => e.textContent || ''") or "").split())
        except Exception:  # noqa: BLE001
            continue
        hits = _DATE_TEXT_RE.findall(txt)
        if not hits:
            continue
        try:
            depth = el.evaluate("e => e.querySelectorAll('*').length")
        except Exception:  # noqa: BLE001
            depth = 9999
        cands.append({"el": el, "ndates": len(hits), "depth": depth,
                      "text": txt[:80]})
    cands.sort(key=lambda c: (-c["ndates"], c["depth"]))
    return cands


def _click_first(scope, selector: str, what: str, timeout_ms: int = 6_000):
    """点首个可见匹配（交互探针用）；失败返回 None 并留日志。"""
    try:
        loc = scope.locator(selector)
        for i in range(min(loc.count(), 10)):
            el = loc.nth(i)
            try:
                if not el.is_visible():
                    continue
            except Exception:  # noqa: BLE001
                continue
            el.click(timeout=timeout_ms)
            log(f"interact 点击 {what} 成功（第 {i + 1} 个匹配）")
            return el
        log(f"WARN interact {what}: 无可见匹配（{selector}）")
    except Exception as exc:  # noqa: BLE001
        log(f"WARN interact 点击 {what} 失败: {type(exc).__name__}: {exc}")
    return None


def _click_day(page, day: int, rng: "MonthRange", what: str):
    """点日历日格：优先 aria-label 全日期形「November 1, 2026」（平台 en-US
    口径），退而精确文本=日数字（可能误中邻月邻日——点击后 dump 已选态供
    核对）。命中返回元素，未命中 None（如实留日志）。"""
    loc = page.locator("[role=gridcell], td, [class*='day' i], [class*='Day']")
    n = min(loc.count(), 150)
    month_name, year = rng.label.split()
    full = f"{month_name} {day}, {year}"
    for i in range(n):
        el = loc.nth(i)
        try:
            if not el.is_visible():
                continue
        except Exception:  # noqa: BLE001
            continue
        txt = " ".join(safe_inner_text(el).split())
        try:
            aria = el.evaluate("e => e.getAttribute('aria-label') || ''")
        except Exception:  # noqa: BLE001
            aria = ""
        if full.lower() in (aria or "").lower():
            el.click(timeout=6_000)
            log(f"interact 点击日格 {what}（aria={aria[:50]!r}）")
            return el
    for i in range(n):
        el = loc.nth(i)
        try:
            if not el.is_visible():
                continue
        except Exception:  # noqa: BLE001
            continue
        txt = " ".join(safe_inner_text(el).split())
        if txt == str(day):
            el.click(timeout=6_000)
            log(f"WARN interact 日格按裸文本命中 {what}（text={txt!r}）"
                f"——邻月邻日误选风险，见已选态 dump")
            return el
    log(f"WARN interact 日格未命中 {what}（day={day}）")
    return None


# 主文档 + open shadow root 深查：找「MMM D, YYYY」文本的最深承载元素
# （12-21 interact 探针实证：触发器文本渲染在屏（OCR 确认）但不在主 frame
# light DOM 的 button/[role=button]/[class*=date] 候选集内——textContent 级
# 深查定位真身（iframe/-shadow/canvas 判别用，evaluate 本地动作不占定额））
_JS_DEEP_DATE_SEARCH = """
() => {
  const re = /[A-Z][a-z]{2} \\d{1,2}, \\d{4}/;
  const cls = (e) => {
    if (!e) return '';
    const c = (e.className && e.className.baseVal !== undefined)
      ? e.className.baseVal : e.className;
    return String(c || '');
  };
  const out = [];
  const walk = (root, where) => {
    let els;
    try { els = root.querySelectorAll('*'); } catch (e) { return; }
    for (const el of els) {
      if (el.shadowRoot) walk(el.shadowRoot, where + el.tagName.toLowerCase()
        + '::shadow>');
      const t = el.textContent || '';
      if (re.test(t) && el.children.length === 0) {
        out.push({
          where: where,
          tag: el.tagName.toLowerCase(),
          cls: cls(el).slice(0, 80),
          text: t.replace(/\\s+/g, ' ').trim().slice(0, 80),
          parentTag: el.parentElement ? el.parentElement.tagName.toLowerCase()
            : '',
          parentCls: cls(el.parentElement).slice(0, 80),
        });
      }
    }
  };
  walk(document, '');
  return out.slice(0, 20);
}
"""


def _probe_deep_date_diagnosis(page) -> None:
    """触发器候选为空时的深查诊断（全 body 文本 + shadow 深查 + 帧枚举）。"""
    try:
        full_body = " ".join(
            (page.locator("body").inner_text() or "").split())
        print(f"    [body-full] {full_body[:3000]!r}")
    except Exception as exc:  # noqa: BLE001
        print(f"    [body-full] 取文失败: {type(exc).__name__}")
    try:
        hits = page.evaluate(_JS_DEEP_DATE_SEARCH)
        if hits:
            print(f"    [shadow-deep] 主文档命中 {len(hits)} 处：")
            for h in hits:
                print(f"      where={h['where']!r} <{h['tag']}> "
                      f"class={h['cls']!r} text={h['text']!r} "
                      f"parent=<{h['parentTag']}> class={h['parentCls']!r}")
        else:
            print("    [shadow-deep] 主文档（含 open shadow root）零命中"
                  "——疑在 iframe/closed shadow/canvas")
    except Exception as exc:  # noqa: BLE001
        print(f"    [shadow-deep] evaluate 失败: {type(exc).__name__}: {exc}")
    try:
        for f in page.frames:
            if f.url in ("about:blank",) or "usercentrics" in f.url:
                continue
            if len(page.frames) <= 1:
                break
            try:
                ftxt = " ".join(
                    (f.locator("body").inner_text() or "").split())
            except Exception:  # noqa: BLE001 — 跨域帧不可读
                ftxt = "<不可读>"
            print(f"    [frame] name={f.name!r} url={f.url[:120]!r} "
                  f"body[:400]={ftxt[:400]!r}")
    except Exception as exc:  # noqa: BLE001
        print(f"    [frame] 枚举失败: {type(exc).__name__}: {exc}")


def _find_input_trigger(page) -> list[dict]:
    """二级触发器猎手：<input>/<textarea> 的 live value 含日期形或类名含
    date/range/calendar。12-21 探针判例：触发器文本 OCR 在屏但 textContent/
    innerText/open-shadow/iframe 全零命中——input.value 是唯一还没查的文本
    容器（input value 不进任何 DOM 文本查询）。返回带 rect 的描述列表。"""
    try:
        return page.evaluate("""
() => Array.from(document.querySelectorAll('input, textarea')).map(e => {
  const r = e.getBoundingClientRect();
  return {type: e.type || '', value: (e.value || '').slice(0, 60),
          placeholder: e.placeholder || '',
          cls: String(e.className || '').slice(0, 90),
          readOnly: !!e.readOnly, disabled: !!e.disabled,
          rect: [Math.round(r.x), Math.round(r.y),
                 Math.round(r.width), Math.round(r.height)]
}).filter(e => /[A-Z][a-z]{2} \\d{1,2}, \\d{4}/.test(e.value)
          || e.type === 'date' || /date|range|calendar/i.test(e.cls))
""")
    except Exception:  # noqa: BLE001
        return []


def _click_rect(page, rect: list[int], what: str):
    """按 bounding rect 中心坐标点击（hash 类名 input 的稳妥点法）。"""
    try:
        x, y, w, h = rect
        if w <= 0 or h <= 0:
            log(f"WARN interact {what}: rect 尺寸异常 {rect}")
            return None
        page.mouse.click(x + w / 2, y + h / 2)
        log(f"interact 坐标点击 {what} 成功（rect={rect}）")
        return True
    except Exception as exc:  # noqa: BLE001
        log(f"WARN interact 坐标点击 {what} 失败: {type(exc).__name__}: {exc}")
        return None


def _ocr_anchor_xy(png: Path, viewport_w: int):
    """tesseract TSV 找「Nov …, YYYY」同排词锚 → CSS 像素坐标（dpr=png 宽/
    视口宽换算；本机依赖 brew tesseract，失败返回 None）。三级猎手用：
    触发器文本 OCR 在屏但 DOM 文本查询全零命中（12-21 判例）——坐标是最后
    的普适通路（canvas/closed shadow/伪元素通吃）。"""
    try:
        proc = subprocess.run(
            ["tesseract", str(png), "stdout", "--psm", "3", "tsv"],
            capture_output=True, text=True, timeout=90)
    except (subprocess.SubprocessError, OSError):
        return None
    rows = [line.split("\t") for line in proc.stdout.splitlines()]
    if not rows or "text" not in rows[0]:
        return None
    hdr = rows[0]
    ic, lc, tc, wc, hc = (hdr.index(k) for k in
                          ("text", "left", "top", "width", "height"))
    dpr = 1.0
    try:
        data = png.read_bytes()
        pw, _ = struct.unpack(">II", data[16:24])
        dpr = pw / max(viewport_w, 1)
    except Exception:  # noqa: BLE001
        pass
    words: dict[str, tuple[int, int, int, int]] = {}
    for r in rows[1:]:
        if len(r) <= ic:
            continue
        t = r[ic].strip()
        if t and t not in words:
            words[t] = (int(r[lc]), int(r[tc]), int(r[wc]), int(r[hc]))
    nov = words.get("Nov")
    y26 = words.get("2026")
    if not (nov and y26 and abs(nov[1] - y26[1]) < 25):
        return None
    x = (nov[0] + nov[2] / 2) / dpr
    y = (nov[1] + nov[3] / 2) / dpr
    return (int(x), int(y))


def _element_at(page, x: int, y: int):
    """elementFromPoint 宿主判定（closed shadow 内容命中点返回宿主元素）。"""
    try:
        return page.evaluate(
            "([x, y]) => { const el = document.elementFromPoint(x, y);"
            " if (!el) return null;"
            " const cls = (el.className && el.className.baseVal !== undefined)"
            "   ? el.className.baseVal : el.className;"
            " return {tag: el.tagName.toLowerCase(),"
            "  cls: String(cls || '').slice(0, 100), id: el.id || '',"
            "  txt: (el.textContent || '').replace(/\\s+/g, ' ')"
            "    .trim().slice(0, 60)}; }", [x, y])
    except Exception:  # noqa: BLE001
        return None


def probe_viator_interact(page, month: str, screenshot_dir: Path) -> None:
    """Viator performance-trends 日期控件交互探针（#720 接续点 12-21：早泳道
    3 发钉了源落点，本探针钉交互链）。

    页面动作定额 ≤6（红线：Viator 请求最少化）：直达页 1 + 触发器 ≤1 +
    预设或翻月 ≤1 + 选日 ≤2 + apply ≤1；dump/截图/evaluate 是本地动作不占
    定额。每步先 dump 后动作；会话失效（落 /login）或 DataDome 挑战=如实
    停手（不硬撞、不自动重登）。目标月=上一完成月（默认）或 --month。"""
    rng = month_range(month)
    print(f"===== Viator interact 探针（目标月={month}，"
          f"预期区间 {rng.start_label}..{rng.end_label}）=====")
    actions = 0
    POLITE.wait()
    page.goto(VIATOR_TRENDS_URL, wait_until="domcontentloaded",
              timeout=NAV_TIMEOUT_MS)
    actions += 1
    page.wait_for_timeout(12_000)  # SPA 挂载
    cur = page.url
    print(f"  [action {actions}] goto → {cur}")
    if "/login" in cur:
        shot(page, "probe-viator-interact-session-dead", screenshot_dir)
        print("FAIL 会话失效（落 /login）——如实停手（不自动重登，"
              "DataDome 评分敏感；先 --login headed 落会话再探）")
        return
    body = safe_inner_text(page.locator("body"))[:600]
    if "captcha-delivery" in (page.content() or "").lower():
        shot(page, "probe-viator-interact-datadome", screenshot_dir)
        print("FAIL DataDome 挑战出现——如实停手留证据（不硬撞）")
        return
    print(f"  [page] {body!r}")
    shot(page, "probe-viator-1-trends", screenshot_dir)

    # 1) 触发器：钉死选择器优先（快路），否则元素/输入/OCR 三级猎手
    clicked = None
    if VIATOR_DATE_TRIGGER_SELECTOR:
        try:
            page.locator(VIATOR_DATE_TRIGGER_SELECTOR).first.click(
                timeout=6_000)
            actions += 1
            clicked = {"text": VIATOR_DATE_TRIGGER_SELECTOR}
            print(f"  [action {actions}] 钉死选择器点击触发器"
                  f"（{VIATOR_DATE_TRIGGER_SELECTOR}）")
        except Exception as exc:  # noqa: BLE001
            print(f"  WARN 钉死触发器选择器点击失败（继续猎手）: "
                  f"{type(exc).__name__}: {exc}")
    cands = [] if clicked is not None else _find_date_trigger(page)
    print(f"  -- 触发器候选 {len(cands)} 个 --")
    for c in cands[:6]:
        print(f"    ndates={c['ndates']} depth={c['depth']} text={c['text']!r}")
    if not cands and clicked is None:
        # 二级猎手：input live value（12-21 判例：触发器文本不进 DOM 文本查询）
        inputs = _find_input_trigger(page)
        if not inputs:
            # 三级猎手：OCR 锚点 + elementFromPoint 宿主（canvas/closed shadow
            # /伪元素通吃的最后通路；探针机依赖 brew tesseract）
            print("  -- 元素级+input 级候选全空，走 OCR 锚点三级猎手 --")
            try:
                vw = (page.viewport_size or {}).get("width") \
                    or page.evaluate("window.innerWidth")
            except Exception:  # noqa: BLE001
                vw = 1280
            png = screenshot_dir / (
                datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
                + "-probe-viator-toolbar.png")
            try:
                screenshot_dir.mkdir(parents=True, exist_ok=True)
                page.screenshot(path=str(png))
            except Exception as exc:  # noqa: BLE001
                print(f"  FAIL 工具栏截图失败: {type(exc).__name__}: {exc}")
                _probe_deep_date_diagnosis(page)
                shot(page, "probe-viator-interact-no-trigger", screenshot_dir)
                return
            anchor = _ocr_anchor_xy(png, vw)
            if anchor is None:
                print("FAIL OCR 锚点未命中（Nov…2026 同排词未找到）——如实停手")
                _probe_deep_date_diagnosis(page)
                shot(page, "probe-viator-interact-no-trigger", screenshot_dir)
                return
            print(f"  OCR 锚点 css=({anchor[0]}, {anchor[1]})")
            host = _element_at(page, anchor[0], anchor[1])
            print(f"  elementFromPoint 宿主: {host}")
            if not host:
                print("FAIL 锚点处无宿主元素——如实停手留诊断")
                _probe_deep_date_diagnosis(page)
                shot(page, "probe-viator-interact-no-trigger", screenshot_dir)
                return
            cls_token = next((t for t in str(host.get("cls", "")).split()
                              if t), "")
            sel = (f"{host['tag']}.{cls_token}" if cls_token and host["tag"]
                   not in ("html", "body") else "")
            done = None
            if sel:
                try:
                    page.locator(sel).first.click(timeout=6_000)
                    done = sel
                except Exception as exc:  # noqa: BLE001
                    print(f"  WARN 宿主选择器点击失败（{sel}）: "
                          f"{type(exc).__name__}: {exc}")
            if done is None:
                try:
                    page.mouse.click(anchor[0], anchor[1])
                    done = f"坐标({anchor[0]},{anchor[1]})"
                except Exception as exc:  # noqa: BLE001
                    print(f"  FAIL 坐标点击也失败: {type(exc).__name__}: {exc}")
                    shot(page, "probe-viator-interact-trigger-dead",
                         screenshot_dir)
                    return
            actions += 1
            print(f"  [action {actions}] 三级猎手点击成功（{done}）")
            clicked = {"text": f"ocr-anchor host={host}"}
        else:
            print(f"  -- input 触发器候选 {len(inputs)} 个 --")
            for r in inputs[:6]:
                print(f"    type={r['type']!r} value={r['value']!r} "
                      f"placeholder={r['placeholder']!r} cls={r['cls']!r} "
                      f"readOnly={r['readOnly']} rect={r['rect']}")
            target = inputs[0]
            if target.get("disabled"):
                print("FAIL input 触发器 disabled——如实停手")
                shot(page, "probe-viator-interact-input-disabled",
                     screenshot_dir)
                return
            if _click_rect(page, target["rect"], f"input 触发器 "
                           f"value={target['value']!r}"):
                actions += 1
                page.wait_for_timeout(2_500)
                clicked = {"text": target["value"]}
            else:
                print("FAIL input 触发器点不动——如实停手留 dump")
                shot(page, "probe-viator-interact-trigger-dead",
                     screenshot_dir)
                return
        clicked_debug = clicked  # noqa: F841 — 调试留痕
    elif clicked is None:
        for c in cands[:2]:
            try:
                c["el"].click(timeout=6_000)
                actions += 1
                clicked = c
                print(f"  [action {actions}] 点击触发器 text={c['text']!r}")
                break
            except Exception as exc:  # noqa: BLE001
                print(f"  WARN 触发器点击失败 text={c['text']!r}: "
                      f"{type(exc).__name__}: {exc}")
        if clicked is None:
            print("FAIL 触发器两个候选都点不动——如实停手留 dump")
            shot(page, "probe-viator-interact-trigger-dead", screenshot_dir)
            return
        clicked_debug = clicked  # noqa: F841 — 调试留痕
    page.wait_for_timeout(2_500)  # 面板弹出动画

    # 2) 面板全量 dump（预设项/日历/apply 候选一次取齐）
    _dump_els(page, ["[role=dialog]", "[class*=popover]", "[class*=Popover]",
                     "[class*=calendar]", "[class*=Calendar]", "[class*=picker]",
                     "[class*=Picker]", "[class*=menu]", "[class*=Menu]",
                     "[class*=dropdown]", "[class*=Dropdown]", "[class*=panel]",
                     "[class*=Panel]", "[class*=overlay]", "[class*=Overlay]",
                     "[class*=jumpstart_ui__Popover]", "[class*=Shortcut]",
                     "[class*=shortcut]", "[class*=Range]", "[class*=range]"],
              "面板容器候选")
    _dump_els(page, ["button"], "面板内全部按钮（预设/apply 候选）", limit=60)
    _dump_els(page, ["[aria-label]"], "带 aria-label 元素（chevron/日格）",
              limit=60)
    _dump_els(page, ["[role=gridcell]", "td", "[class*=day]", "[class*=Day]",
                     "[class*=Date]", "[class*=date]"],
              "日历日格候选", limit=60)
    try:
        n_in = page.locator("input.jumpstart_ui__Input__formInput").count()
        print(f"  [count] input.jumpstart_ui__Input__formInput 全页 "
              f"{n_in} 个（触发器唯一性核对）")
    except Exception:  # noqa: BLE001
        pass
    shot(page, "probe-viator-2-panel-open", screenshot_dir)

    # 3) 选月：预设路径（最省动作）或日历路径（翻月+月初/月末两连点）
    preset_clicked = False
    try:
        ploc = page.locator("button, [role=button], [class*=option], "
                            "[class*=item]").filter(
            has_text=_PRESET_TEXT_RE)
        for i in range(min(ploc.count(), 10)):
            el = ploc.nth(i)
            try:
                if not el.is_visible():
                    continue
            except Exception:  # noqa: BLE001
                continue
            txt = " ".join(safe_inner_text(el).split())[:60]
            el.click(timeout=6_000)
            actions += 1
            preset_clicked = True
            print(f"  [action {actions}] 点击预设项 text={txt!r}")
            page.wait_for_timeout(9_000)  # 点选即生效+数据按新窗重渲染
            break
    except Exception as exc:  # noqa: BLE001
        print(f"  WARN 预设路径失败: {type(exc).__name__}: {exc}")
    if not preset_clicked:
        print("  -- 无预设项，走日历路径：翻月 + 选月初/月末 --")
        prev = _click_first(
            page, "[aria-label*='revious' i], [class*='prev' i]",
            "上月 chevron")
        if prev is not None:
            actions += 1
            page.wait_for_timeout(1_200)
            _dump_els(page, ["[class*=calendar]", "[class*=Calendar]",
                             "[class*=month]", "[class*=Month]"],
                      "翻月后日历头（应为目标月）", limit=30)
        day_start = _click_day(page, 1, rng, f"月初（{rng.start_label}）")
        if day_start is not None:
            actions += 1
            page.wait_for_timeout(600)
            _dump_els(page, ["[aria-selected=true]", "[class*=selected]",
                             "[class*=Selected]"], "已选态 dump（起点）",
                      limit=20)
            day_end = _click_day(page, rng.days, rng,
                                 f"月末（{rng.end_label}）")
            if day_end is not None:
                actions += 1
                page.wait_for_timeout(600)
                _dump_els(page, ["[aria-selected=true]", "[class*=selected]",
                                 "[class*=Selected]"], "已选态 dump（区间）",
                          limit=20)
        shot(page, "probe-viator-3-selected", screenshot_dir)

    # 4) apply（动作 ≤1）
    _dump_els(page, ["[class*=apply]", "[class*=Apply]", "[class*=footer]",
                     "[class*=Footer]"], "apply 区候选")
    apply_sel = ",".join(f"button:has-text('{t}')" for t in _APPLY_TEXTS)
    apply_btn = _click_first(page, apply_sel, "apply/确认钮")
    if apply_btn is not None:
        actions += 1
        page.wait_for_timeout(8_000)  # 按新窗重取数渲染

    # 5) apply 后取证：触发器回读（input_value 优先——12-21 判例：可见文本
    # 不进 DOM 文本查询）+ KPI 瓦 blob + Export CSV 出口
    print(f"  [post-apply] page url={page.url} actions={actions}/6")
    try:
        vals = []
        for i in range(3):
            try:
                vals.append(page.locator(VIATOR_DATE_TRIGGER_SELECTOR)
                            .nth(i).input_value())
            except Exception:  # noqa: BLE001
                break
        print(f"    触发器 input_values={vals!r}")
        joined = " ".join(v for v in vals if v)
        print(f"    window_applied={window_applied(joined, rng)}（want "
              f"{rng.start_label}..{rng.end_label}）")
    except Exception as exc:  # noqa: BLE001
        print(f"    WARN 触发器回读失败: {type(exc).__name__}: {exc}")
    _dump_els(page, ["[class*=tile]", "[class*=Tile]", "[class*=kpi]",
                     "[class*=_gridItem_]", "[class*=card]", "[class*=stat]",
                     "[class*=Stat]"],
              "KPI 瓦候选（钉 VIATOR_TILE_* 用）", limit=60)
    try:
        for tile in page.locator("[class*=\"_gridItem_\"]").all()[:10]:
            t = " ".join(safe_inner_text(tile).split())
            if t:
                print(f"    [tile] {t[:90]!r}")
    except Exception:  # noqa: BLE001
        pass
    try:
        csv_loc = page.get_by_text(VIATOR_EXPORT_CSV_TEXT).first
        csv_n = page.get_by_text(VIATOR_EXPORT_CSV_TEXT).count()
        if csv_n:
            print(f"    Export CSV 出口在位（{csv_n} 处，首处 text="
                  f"{safe_inner_text(csv_loc)[:60]!r}）——本探针不实点"
                  f"（省一次服务端导出请求）")
        else:
            print("    WARN Export CSV 出口未找到")
    except Exception as exc:  # noqa: BLE001
        print(f"    WARN Export CSV 探测失败: {type(exc).__name__}: {exc}")
    shot(page, "probe-viator-4-applied", screenshot_dir)
    print(f"===== interact 探针收工（动作 {actions}/6）=====")


def run_probe_interact(creds: GyxCredentials | None, session: BrowserSession,
                       month: str, screenshot_dir: Path = EVIDENCE_DIR) -> int:
    """--probe-interact 主流程：persistent/storage 会话直达 performance-trends
    （跳过独立会话预检省一次导航；落 /login 即会话失效=如实停）。"""
    del creds  # 探针不做自动登录（会话失效如实停，见 probe_viator_interact）
    ctx = session.make_ctx(STORAGE_VIATOR)
    page = ctx.new_page()
    probe_viator_interact(page, month, screenshot_dir)
    if ctx is not session._ctx:
        ctx.close()
    return 0


# --------------------------------------------------------------- 主流程 ----


def last_completed_month(now: datetime | None = None) -> str:
    """上一完成月 YYYY-MM（UTC——adsense_revenue.go 同口径）。

    08:05 NZ 班执行时 UTC 仍在前一日（NZDT 19:05 / NZST 20:05），故每月
    1 号（NZ 日历）本函数落 T-2：该目标月已被前月每日班同步覆盖（本班纯
    重复），且 Viator「Last Month」预设按浏览器本地（NZ）日历已翻 T-1，
    渲染区间必 mismatch——月界跳过闸（_month_boundary_skip_open，
    noda-apps#862）据此静默跳过该班；2 号起 UTC 进新月、目标月切 T-1 照常。"""
    now = now or datetime.now(timezone.utc)
    month_start = now.replace(day=1, hour=0, minute=0, second=0, microsecond=0)
    prev = month_start - timedelta(days=1)
    return prev.strftime("%Y-%m")


def ledger_target_month(ledger_day: str) -> str:
    """同步闸记账日（NZ yyyy-mm-dd）班次的目标月：08:05 NZ 执行 = 前一日
    19:05（NZDT）/ 20:05（NZST）UTC，两种偏移都仍落在 D-1——对 D-1 取
    last_completed_month 即该班写入的目标月。解析失败返回空串（闸保守
    放行不跳）。"""
    try:
        d = date.fromisoformat(ledger_day.strip())
    except (ValueError, AttributeError, TypeError):
        return ""
    exec_utc = d - timedelta(days=1)
    return last_completed_month(datetime(exec_utc.year, exec_utc.month,
                                         exec_utc.day, 19, 5,
                                         tzinfo=timezone.utc))


def month_boundary_skip_decision(nz_today_str: str, month: str,
                                 ledger_day: str) -> bool:
    """月界跳过闸决策纯函数（单测锚点；2027-01-01 判例 noda-apps#862）。

    NZ 每月 1 号班：目标月（UTC 锚）= T-2，已被前月每日成功班覆盖 = 纯重复
    班，且 Viator「Last Month」预设（浏览器本地 NZ 日历）已翻 T-1 必
    mismatch → 硬失败假警报。记账日班次的目标月 == 本班目标月（同月已被
    覆盖）→ True 跳过；其余（非 1 号 / 无记账 / 记账不可解析 / 目标月不同
    = 真缺数）→ False 照跑（真缺数时告警正当，绝不静默丢数据）。"""
    try:
        if date.fromisoformat(nz_today_str).day != 1:
            return False
    except ValueError:
        return False
    if not ledger_day:
        return False
    return ledger_target_month(ledger_day) == month


def _month_boundary_skip_open(month: str) -> bool:
    ledger = ""
    if SYNC_GATE_FILE.is_file():
        ledger = SYNC_GATE_FILE.read_text().strip()
    return month_boundary_skip_decision(_nz_today(), month, ledger)


# ------------------------------------------------- Viator 月窗交互逻辑 ----

# en-US 月名（performance-trends 触发器/日历实证口径：触发器文本「Nov 21,
# 2026 Dec 20, 2026」=MMM D, YYYY；日历头=MMMM YYYY。不依赖 locale 模块——
# 平台界面语言固定英文，硬编码最稳）
MONTH_NAMES = [
    "January", "February", "March", "April", "May", "June",
    "July", "August", "September", "October", "November", "December",
]
MONTH_ABBRS = [name[:3] for name in MONTH_NAMES]


@dataclass(frozen=True)
class MonthRange:
    """目标月交互所需全部标签/换算（Viator en-US 界面口径）。"""
    month: str        # YYYY-MM
    label: str        # 日历头形：「November 2026」
    start_label: str  # 触发器/日历选日形：「Nov 1, 2026」
    end_label: str    # 「Nov 30, 2026」
    days: int         # 30


def month_range(month: str) -> MonthRange:
    """YYYY-MM → MonthRange（非法输入硬失败，不猜）。天数用月首减一法
    （12 月→次年 1 月首减一；与 last_completed_month 同套路）。"""
    try:
        y, m = int(month[:4]), int(month[5:7])
    except (ValueError, IndexError) as exc:
        raise SyncError(f"月份格式非法: {month!r}") from exc
    if not (1 <= m <= 12):
        raise SyncError(f"月份越界: {month!r}")
    nxt = date(y + 1, 1, 1) if m == 12 else date(y, m + 1, 1)
    days = (nxt - date(y, m, 1)).days
    return MonthRange(
        month=month,
        label=f"{MONTH_NAMES[m - 1]} {y}",
        start_label=f"{MONTH_ABBRS[m - 1]} 1, {y}",
        end_label=f"{MONTH_ABBRS[m - 1]} {days}, {y}",
        days=days,
    )


def window_applied(trigger_text: str, rng: MonthRange) -> bool:
    """选窗后生效判定：触发器回读文本应含目标区间（两种实证词形都认——
    12-21 探针实证：预设项文本用短形「Nov 1 – 30, 2026」（en dash U+2013），
    滚动窗触发器用双日期长形「Nov 21, 2026 Dec 20, 2026」）；空白归一含
    NBSP→空格。防「点了预设但没生效」假成功。"""
    t = " ".join((trigger_text or "").replace("\u00a0", " ").split())
    abbr = MONTH_ABBRS[int(rng.month[5:7]) - 1]
    y = rng.month[:4]
    short = f"{abbr} 1 \u2013 {rng.days}, {y}"
    hyphen = f"{abbr} 1 - {rng.days}, {y}"
    return (rng.start_label in t and rng.end_label in t) \
        or short in t or hyphen in t


def parse_tile_blob(blob: str, wanted: dict[str, str]) -> dict[str, str]:
    """KPI 瓦 blob 解析：performance-trends 瓦片渲染为「标题 值 额外注」
    单串（12-21 探针实证：'Gross Commission $0.00' / 'Visitors 2 0.0% vs
    previous period'）——精确标题前缀匹配 + 首个后随 token=值。标题缺席/
    值 token 缺失=SyncError（不猜数）。"""
    t = " ".join(blob.replace("\u00a0", " ").split())
    for title, key in wanted.items():
        if t == title or t.startswith(title + " "):
            rest = t[len(title):].strip()
            value = rest.split(" ")[0] if rest else ""
            if not value:
                raise SyncError(f"KPI 瓦 {title!r} 值 token 缺失: {blob!r}")
            return {key: value}
    raise SyncError(f"KPI 瓦标题未命中 wanted={list(wanted)}: {blob[:60]!r}")


def with_retry_once(fn, what: str):
    """交互失败重试一次（2026-12-21 任务口径：日期控件交互失败重试一次，
    不暴力多试——DataDome 评分敏感）。两次全败折算 SyncError 硬失败。"""
    try:
        return fn()
    except Exception as first:  # noqa: BLE001 — 首败归一重试
        log(f"WARN {what} 首次失败（{type(first).__name__}: {first}），重试一次")
        try:
            return fn()
        except Exception as second:  # noqa: BLE001
            raise SyncError(
                f"{what} 重试一次后仍失败: {type(second).__name__}: {second}"
            ) from second


def run_sync(month: str, dry_run: bool, creds: GyxCredentials | None,
             session: BrowserSession, platform: str = "both",
             screenshot_dir: Path = EVIDENCE_DIR) -> int:
    gyg: PlatformFetch | None = None
    via: PlatformFetch | None = None
    rate = 0.0
    rate_date = ""
    use_storage = not session.persistent
    # session 生命周期归 main（finally 统一 close；异常路径也回收 spawned CDP）
    if platform in ("both", "gyg"):
        ctx = session.make_ctx(STORAGE_GYG)
        page = ctx.new_page()
        gyg_portal(ctx, page, creds, use_storage_state=use_storage)
        gyg = gyg_fetch(page, month)
        shot(page, f"gyg-analytics-{month}", screenshot_dir)
        POLITE.wait()
        # 保存 GYG 侧最新会话态（记住设备滚动续期；仅 storage_state 路径）
        session.save_storage(ctx, STORAGE_GYG)
        if ctx is not session._ctx:
            ctx.close()

    if platform in ("both", "viator"):
        ctx = session.make_ctx(STORAGE_VIATOR)
        page = ctx.new_page()
        viator_portal(ctx, page, creds, use_storage_state=use_storage)
        via = viator_fetch(page, month)
        shot(page, f"viator-trends-{month}", screenshot_dir)
        session.save_storage(ctx, STORAGE_VIATOR)
        if ctx is not session._ctx:
            ctx.close()

    # 单平台模式允许部分成功（手动泳道逐平台取数用）；launchd 默认 both 必须
    # 两平台齐才写库（任一失败已在上方抛 SyncError=零写库口径不变）。
    if dry_run:
        if gyg is None and via is None:
            raise SyncError("两平台均未取到数（dry-run 无可输出）")
        rows: list[tuple[str, float]] = []
        if gyg is not None:
            rate, rate_date = usd_nzd_month_end(month)
            gyg_nzd = round(gyg.commission * rate, 2)
            log(f"{month} GYG income=US${gyg.commission:.2f} × "
                f"{rate:.4f}({rate_date}) = NZ${gyg_nzd:.2f} / "
                f"bookings={gyg.bookings}")
            rows += [(METRIC_GYG_COMMISSION, gyg_nzd),
                     (METRIC_GYG_BOOKINGS, float(gyg.bookings))]
        if via is not None:
            log(f"{month} Viator commission=NZ${via.commission:.2f} "
                f"/ bookings={via.bookings}")
            rows += [(METRIC_VIATOR_COMMISSION, round(via.commission, 2)),
                     (METRIC_VIATOR_BOOKINGS, float(via.bookings))]
        print("---- dry-run SQL（未写库）----")
        print(upsert_sql(month, rows))
        return 0
    # 正式写库：两平台必须齐（launchd 语义——部分成功=硬失败不写）
    if gyg is None or via is None:
        raise SyncError(f"正式写库要求两平台齐备（gyg={'ok' if gyg else '缺'} "
                        f"viator={'ok' if via else '缺'}）")
    rate, rate_date = usd_nzd_month_end(month)
    gyg_nzd = round(gyg.commission * rate, 2)
    log(f"{month} GYG income=US${gyg.commission:.2f} × {rate:.4f}({rate_date}) "
        f"= NZ${gyg_nzd:.2f} / bookings={gyg.bookings}")
    log(f"{month} Viator commission=NZ${via.commission:.2f} "
        f"/ bookings={via.bookings}")
    rows = [
        (METRIC_GYG_COMMISSION, gyg_nzd),
        (METRIC_VIATOR_COMMISSION, round(via.commission, 2)),
        (METRIC_GYG_BOOKINGS, float(gyg.bookings)),
        (METRIC_VIATOR_BOOKINGS, float(via.bookings)),
    ]
    db_write(upsert_sql(month, rows))
    return 0


def run_login(creds: GyxCredentials, session: BrowserSession,
              platform: str = "both",
              screenshot_dir: Path = EVIDENCE_DIR) -> int:
    """headed 手动登录落会话（launchd 前置步骤；CF/风控/TOTP 时机兜底）。
    persistent/CDP 会话 cookie 常驻 profile，不导出 storage_state。"""
    if creds is None:
        raise SyncError("run_login 必须带凭据（Doppler 取键失败见上方日志）")
    use_storage = not session.persistent
    ctx = session.make_ctx(STORAGE_GYG)
    page = ctx.new_page()
    if platform in ("both", "gyg"):
        gyg_portal(ctx, page, creds, use_storage_state=use_storage)
        shot(page, "gyg-landed", screenshot_dir)
    if platform in ("both", "viator"):
        viator_portal(ctx, page, creds, use_storage_state=use_storage)
        shot(page, "viator-landed", screenshot_dir)
    log("登录会话已落定（storage_state 路径落盘 / persistent 路径常驻 profile）")
    return 0


def run_probe(creds: GyxCredentials | None, session: BrowserSession,
              platform: str = "both", screenshot_dir: Path = EVIDENCE_DIR,
              probe_url: str = "", frame_goto: str = "") -> int:
    """探针：登录会话下 dump 候选瓦片/筛选器 + 页面链接（钉死选择器与发现
    仪表 URL 用）。仅操作者本地自查（含业务数字，不进 TG/库）。"""
    use_storage = not session.persistent
    targets: list[tuple[str, str]] = []
    if platform in ("both", "gyg"):
        url = (probe_url if (probe_url and platform == "gyg")
               else (GYG_ANALYTICS_URL
                     or "https://partner.getyourguide.com/en-us/partner-analyzer"))
        targets.append((url, "GYG"))
    if platform in ("both", "viator"):
        url = (probe_url if (probe_url and platform == "viator")
               else (VIATOR_DASHBOARD_URL or "https://partners.viator.com/"))
        targets.append((url, "Viator"))
    for url, name in targets:
        storage = STORAGE_GYG if name.startswith("GYG") else STORAGE_VIATOR
        ctx = session.make_ctx(storage)
        page = ctx.new_page()
        if name.startswith("GYG"):
            gyg_portal(ctx, page, creds, use_storage_state=use_storage)
        else:
            viator_portal(ctx, page, creds, use_storage_state=use_storage)
        probe_dump(page, url, name, frame_goto)
        shot(page, f"probe-{name.lower()}", screenshot_dir)
        if ctx is not session._ctx:
            ctx.close()
    return 0


def _nz_today() -> str:
    """NZ 本地日历日（闸的口径=launchd 排班时区）。"""
    try:
        from zoneinfo import ZoneInfo
        return datetime.now(ZoneInfo("Pacific/Auckland")).strftime("%Y-%m-%d")
    except Exception:  # noqa: BLE001 — 无 tzdata 退化本机日期
        return datetime.now().strftime("%Y-%m-%d")


def _sync_gate_open() -> bool:
    """「一天最多同步一次」闸（2026-12-19 业主定，防重复触发打爆 GYG 反爬
    预算）：当日已成功同步=直接跳过。只闸同步主链路（含 dry-run）；
    --login/--probe 是调试工具不闸；--force 覆盖。"""
    if SYNC_GATE_FILE.is_file() and SYNC_GATE_FILE.read_text().strip() == _nz_today():
        log(f"今日（{_nz_today()}）同步已执行——一天最多一次闸拦下"
            f"（--force 可覆盖）")
        return False
    return True


def _sync_gate_mark() -> None:
    try:
        ensure_state_dir()
        SYNC_GATE_FILE.write_text(_nz_today())
        log(f"同步闸已记账：{_nz_today()}")
    except OSError as exc:
        log(f"WARN 同步闸状态文件写失败（重复执行风险）: {exc}")


def main() -> int:
    ap = argparse.ArgumentParser(description="GYG/Viator 联盟收入抓取器 #720")
    ap.add_argument("--dry-run", action="store_true", help="只抓不写库")
    ap.add_argument("--login", action="store_true",
                    help="headed 手动登录，落 storage_state（launchd 前置步骤）")
    ap.add_argument("--probe", action="store_true",
                    help="探针：dump 两后台候选选择器（钉死常量用）")
    ap.add_argument("--probe-interact", action="store_true",
                    help="Viator performance-trends 日期控件交互探针（点触发器"
                         "→选上一完成月→apply 全链取证；动作定额 ≤6 页面动作）")
    ap.add_argument("--month", help="覆盖目标月 YYYY-MM（默认上一完成月）")
    # ---- 反爬突破泳道（issue-720-crawler 2026-12-19）----
    ap.add_argument("--browser-channel", default="",
                    choices=["", "chrome"],
                    help="浏览器通道：空=内置 Chromium（launchd 默认）；"
                         "chrome=本机真 Chrome 二进制（指纹真实度↑）")
    ap.add_argument("--headless", default="true", choices=["true", "false"],
                    help="无头（默认 true）；反爬登录首装建议 --headless false")
    ap.add_argument("--user-data-dir", default="",
                    help=f"持久 profile 目录（默认空=storage_state；反爬泳道"
                         f"用 {CRAWLER_PROFILE_DIR}）")
    ap.add_argument("--cdp-endpoint", default="",
                    help=f"connect_over_cdp 端点（第三级降级，例 "
                         f"http://127.0.0.1:{CDP_PORT}）")
    ap.add_argument("--cdp-spawn", action="store_true",
                    help=f"先拉起独立真 Chrome（9222 调试口，profile="
                         f"{CDP_PROFILE_DIR}）再 CDP 连接；退出自动回收")
    ap.add_argument("--platform", default="both",
                    choices=["both", "gyg", "viator"],
                    help="只跑一个平台（登录限次/逐平台取数用；默认 both）")
    ap.add_argument("--screenshot-dir", default=str(EVIDENCE_DIR),
                    help=f"证据截图目录（默认 {EVIDENCE_DIR}）")
    ap.add_argument("--probe-url", default="",
                    help="探针改 dump 任意 URL（配 --platform 定向；钉选择器用）")
    ap.add_argument("--frame-goto", default="",
                    help="探针把页内首个 looker frame 导航到该 URL（Looker 过滤"
                         "器 URL 参数；钉月度瓦片用，配 --probe-url）")
    ap.add_argument("--no-alert", action="store_true",
                    help="失败不发 TG 告警（手动调试泳道用；launchd 勿用）")
    ap.add_argument("--force", action="store_true",
                    help="绕过「一天最多同步一次」闸（重跑/调试用）")
    args = ap.parse_args()

    month = args.month or last_completed_month()
    channel = args.browser_channel
    headless = args.headless != "false"
    screenshot_dir = Path(args.screenshot_dir).expanduser()

    def on_fail(exc: Exception, prefix: str) -> None:
        log(f"FAIL {exc}")
        if args.no_alert:
            log("（--no-alert：TG 告警按手动调试口径跳过）")
            return
        tg_alert(f"[affiliate-revenue] {prefix}（{month}）\n{exc}\n"
                 f"ops_metrics 未写入脏数（硬失败口径）")

    try:
        if not (args.login or args.probe or args.probe_interact or args.force) \
                and not _sync_gate_open():
            return 0  # 一天最多一次闸：不启动浏览器直接退出
        if (not (args.login or args.probe or args.probe_interact)
                and not args.month and not args.force
                and _month_boundary_skip_open(month)):
            # 月界跳过闸（noda-apps#862，2027-01-01 判例）：插在一天一次闸后、
            # 浏览器启动前——零页面动作、零 TG、记账终局防同日重跑
            log(f"月界跳过闸：今日（{_nz_today()}，NZ 每月 1 号）目标月"
                f"（UTC 锚）={month} 已由既有成功班覆盖，Viator「Last Month」"
                "预设（浏览器本地日历）已翻新月必 mismatch——静默跳过本班"
                "（--force/--month 可覆盖）")
            _sync_gate_mark()
            return 0
        from playwright.sync_api import sync_playwright
        creds: GyxCredentials | None = None
        if not (args.probe and not args.user_data_dir and not args.cdp_endpoint
                and not args.cdp_spawn
                and STORAGE_GYG.is_file() and STORAGE_VIATOR.is_file()):
            creds = load_credentials()
        with sync_playwright() as pw:
            session = BrowserSession(
                pw, channel=channel, headless=headless,
                user_data_dir=args.user_data_dir,
                cdp_endpoint=args.cdp_endpoint, cdp_spawn=args.cdp_spawn)
            try:
                if args.login:
                    return run_login(creds, session, args.platform,
                                     screenshot_dir)
                if args.probe:
                    return run_probe(creds, session, args.platform,
                                     screenshot_dir, args.probe_url,
                                     args.frame_goto)
                if args.probe_interact:
                    return run_probe_interact(creds, session, month,
                                              screenshot_dir)
                rc = run_sync(month, args.dry_run, creds, session,
                              args.platform, screenshot_dir)
                if rc == 0 and not args.dry_run:
                    _sync_gate_mark()  # 真同步成功才记账（dry-run 不算）
                return rc
            finally:
                session.close()  # 成功/异常路径统一回收（幂等）
    except SyncError as exc:
        on_fail(exc, "同步失败")
        return 1
    except Exception as exc:  # noqa: BLE001 — 顶层兜底：任何异常=告警+非 0
        on_fail(exc, f"同步失败 {type(exc).__name__}")
        return 1


if __name__ == "__main__":
    sys.exit(main())
