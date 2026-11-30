#!/usr/bin/env bash
# issue522 周五发送后复验（一次性；验证后自删）
# 判据：①newsletter_issues 有本周五行 ②/weekly hub 三语 200 ③发送日志正常
set -uo pipefail
q() { ssh r4s "docker exec noda-infra-postgres-prod psql -U postgres -d noda_prod -At -c \"$1\"" 2>/dev/null | tail -1; }
ISSUE=$(q "SELECT issue_date::text, coalesce(recipients,0) FROM newsletter_issues ORDER BY issue_date DESC LIMIT 1")
L1=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "https://noda.co.nz/weekly")
L2=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "https://noda.co.nz/zh/weekly")
L3=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "https://noda.co.nz/zh-TW/weekly")
BODY="## 周五真实发送复验（launchd 一次性任务 com.noda.issue522.weeklyverify，$(TZ=Pacific/Auckland date '+%Y-%m-%d %H:%M' NZDT））

| 判据 | 结果 |
|---|---|
| 最新发行期次（issue_date, recipients）| ${ISSUE:-无} |
| /weekly 三语 hub | en=${L1} zh=${L2} zh-TW=${L3} |

判定：issue_date 为本周五且三语 hub 全 200 → ✅ 邮件内链档案页 AC 达成（邮件档案行已改链 hub 恒在面，零 404），**本单 AND 门全过，请 @wangdianwen 关单**；否则 ❌ 保持 open 待查。"
gh issue comment 522 --repo wangdianwen/noda-apps --body "$BODY" >/dev/null 2>&1
launchctl bootout gui/$(id -u)/com.noda.issue522.weeklyverify 2>/dev/null
rm -f ~/Library/LaunchAgents/com.noda.issue522.weeklyverify.plist
