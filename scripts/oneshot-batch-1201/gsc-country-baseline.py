#!/usr/bin/env python3
"""issue #538/#539 GSC country 维度基线取证（一次性）。

拉 sc-domain:noda.co.nz 两个窗口的 country 维度聚合：
- issue 基线窗（2026-10-29~11-23，与 #538/#539 正文数字对账）
- 当前最新完整窗（2026-11-03~11-30，28d）
输出 markdown 表格供 issue 评论引用。"""
from __future__ import annotations

import sys
from datetime import date
from pathlib import Path
from urllib.parse import quote

sys.path.insert(0, str(Path.home() / "project" / "website-gate"))

from google.auth.transport.requests import Request

from website_gate.sources.gsc import SEARCHANALYTICS, load_credentials
import requests

PROPERTY = "sc-domain:noda.co.nz"
FOCUS = [("TWN", "TW"), ("HKG", "HK"), ("USA", "US"), ("AUS", "AU"),
         ("GBR", "GB"), ("CHN", "CN"), ("SGP", "SG"), ("NZL", "NZ")]
WINDOWS = [
    ("issue 基线窗", date(2026, 10, 29), date(2026, 11, 23)),
    ("当前 28d 完整窗", date(2026, 11, 3), date(2026, 11, 30)),
]


def fetch(creds, start: date, end: date) -> list[dict]:
    if not creds.valid:
        creds.refresh(Request())
    url = SEARCHANALYTICS.format(site=quote(PROPERTY, safe=""))
    r = requests.post(
        url,
        headers={"Authorization": f"Bearer {creds.token}"},
        json={"startDate": start.isoformat(), "endDate": end.isoformat(),
              "dimensions": ["country"], "rowLimit": 60},
        timeout=30,
    )
    r.raise_for_status()
    return [{"country": row["keys"][0].lower(), "clicks": row.get("clicks", 0),
             "impressions": row.get("impressions", 0), "ctr": row.get("ctr", 0.0),
             "position": row.get("position") or 0.0}
            for row in r.json().get("rows", [])]


def main() -> None:
    creds = load_credentials(Path.home() / "project/website-gate/credentials/gsc-sa.json")
    for label, s, e in WINDOWS:
        rows = {r["country"]: r for r in fetch(creds, s, e)}
        print(f"\n## {label}（{s} ~ {e}）")
        print("| country | clicks | impressions | CTR | pos |")
        print("|---|---|---|---|---|")
        for code, label in FOCUS:
            r = rows.get(code.lower())
            if r:
                print(f"| {label} | {r['clicks']} | {r['impressions']} | {r['ctr']:.1%} | {r['position']:.1f} |")
            else:
                print(f"| {label} | 0 | 0 | – | – |")


if __name__ == "__main__":
    main()
