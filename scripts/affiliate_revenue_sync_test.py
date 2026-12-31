"""affiliate_revenue_sync 月界跳过闸单测（noda-apps#862，2027-01-01 判例）。

判例：08:05 NZ 班执行时 UTC 仍在前一日，每月 1 号（NZ）last_completed_month
落 T-2（已被前月每日班覆盖的纯重复班），Viator「Last Month」预设（浏览器
本地 NZ 日历）已翻 T-1 → 渲染区间必 mismatch = 设计内硬失败假警报。

跑法：cd ~/Project/noda-infra && uv run --with pytest \
  python -m pytest scripts/affiliate_revenue_sync_test.py -q
（被测模块的 playwright 是函数内惰性 import，测试进程无需浏览器依赖。）"""
import sys
from datetime import datetime, timezone
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import affiliate_revenue_sync as sync_mod  # noqa: E402


def test_last_completed_month_utc_anchor_unchanged():
    # UTC 锚本体不动（改锚会牵动 GYG Looker 相对窗——#862 方案 B 弃置原因）
    assert sync_mod.last_completed_month(
        datetime(2027, 1, 1, 19, 5, tzinfo=timezone.utc)) == "2026-12"
    assert sync_mod.last_completed_month(
        datetime(2026, 12, 31, 19, 5, tzinfo=timezone.utc)) == "2026-11"
    assert sync_mod.last_completed_month(
        datetime(2027, 2, 2, 19, 5, tzinfo=timezone.utc)) == "2027-01"


def test_ledger_target_month():
    # 记账日（NZ）班次的目标月：1 月任意日成功班 → 都是 12 月
    assert sync_mod.ledger_target_month("2027-01-31") == "2026-12"
    assert sync_mod.ledger_target_month("2027-01-02") == "2026-12"
    # 月界/年界回退：1-01 班 = 前日 12-31 UTC → 目标月 11 月
    assert sync_mod.ledger_target_month("2027-01-01") == "2026-11"
    assert sync_mod.ledger_target_month("2027-02-01") == "2026-12"
    # 垃圾记账值保守返回空（闸放行不跳）
    assert sync_mod.ledger_target_month("not-a-date") == ""
    assert sync_mod.ledger_target_month("") == ""


def test_month_boundary_skip_decision():
    # 2-01 班目标月（UTC 锚）= 2026-12；1-31 成功班同月 = 已覆盖 → 跳
    assert sync_mod.month_boundary_skip_decision(
        "2027-02-01", "2026-12", "2027-01-31") is True
    # 稍旧的记账但同目标月（1-15 班也同步 12 月）→ 同样判已覆盖
    assert sync_mod.month_boundary_skip_decision(
        "2027-02-01", "2026-12", "2027-01-15") is True
    # 1 号但前月全败（记账停在 12-31 → 目标月 2026-11 ≠ 2026-12）
    # → 真缺数不跳，照跑（此时告警正当）
    assert sync_mod.month_boundary_skip_decision(
        "2027-02-01", "2026-12", "2026-12-31") is False
    # 非 1 号照跑（day==1 是承重条件——月中班目标月与记账月恒同月）
    assert sync_mod.month_boundary_skip_decision(
        "2027-03-15", "2027-02", "2027-03-14") is False
    # 无记账（首月部署）→ 不跳
    assert sync_mod.month_boundary_skip_decision(
        "2027-02-01", "2026-12", "") is False
    # 垃圾记账 → 保守放行
    assert sync_mod.month_boundary_skip_decision(
        "2027-02-01", "2026-12", "garbage") is False
