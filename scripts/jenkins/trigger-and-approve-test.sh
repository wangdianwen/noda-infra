#!/usr/bin/env bash
# trigger-and-approve-test.sh — trigger-and-approve.sh 的守卫测试（needle + 行为）
# 背景：2026-10-04 实战三坑回归锁——①GET 漏会话 cookie 匿名读间歇性回 HTML；
# ②lastBuild 抢号；③控制字符炸严格 JSON 解析；④zsh glob 吃 []
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"
S="$DIR/trigger-and-approve.sh"
FAIL=0
need() { # need <描述> <命令>
  if eval "$2" >/dev/null 2>&1; then echo "  ✓ $1"; else echo "  ✗ $1"; FAIL=1; fi
}

echo "== needle 守卫 =="
need "bash 语法" "bash -n $S"
# ① 所有 curl 必须带会话（-b 存 cookie；-c 建会话的 login 那条除外）
need "全部 curl 带会话 cookie" "! grep -nE 'curl -s' $S | grep -vE -- '-[bc] \"\\\$JAR\"'"
# ② lastBuild 只允许出现在回退分支，且回退必须按 PRODUCT 核对参数
need "lastBuild 仅回退分支" "grep -q '回退 lastBuild 并按 PRODUCT 参数核对' $S"
need "回退路径强制参数核对" "grep -q '\\[ \"\\\$P\" = \"\\\$PRODUCT\" \\]' $S"
need "主路径用队列项 Location" "grep -q \"location:\" $S && grep -q 'QITEM/api/json' $S"
# ③ JSON 解析必须 strict=False
need "JSON 解析 strict=False" "grep -q 'json.load(sys.stdin, strict=False)' $S"
# ④ tree 查询不得出现未编码的 []（zsh glob）
# ④ tree 查询不得出现未编码的 []（zsh glob）——bash 引号内嵌 [^"'] 易碎，用 python 断言
# ④ tree 查询不得出现未编码的 []（zsh glob）
if python3 - "$S" << 'PYEOF'
import re, sys
s = open(sys.argv[1]).read()
bad = [l for l in s.splitlines() if re.search(r"tree=[^\"']*\[", l) and "%5B" not in l]
sys.exit(1 if bad else 0)
PYEOF
then echo "  ✓ tree 查询括号已 URL 编码"; else echo "  ✗ tree 查询括号已 URL 编码"; FAIL=1; fi
need "无危险 InputAction 类路径" "! grep -q 'cps.actions.InputAction' $S"
need "InputAction 正确类路径" "grep -q 'workflow.support.steps.input.InputAction' $S"
need "批准前刷新 crumb" "grep -q '批准前重新取' $S"
# ⑥ 批准门存在性判断走 wfapi（#610/#611 同日双卡：HTML 抓 id 对大写开头 id 恒失配）
need "存在性判断用 wfapi pendingInputActions" "grep -q 'wfapi/pendingInputActions' $S"
need "HTML 抓 id 旧法已移除" "! grep -qE 'grep -oE .\[a-zA-Z0-9\].*submit' $S"
# ⑦ AUTO_APPROVE 开关与 TG 通知挂钩（卡死/失败必须有人知道）
need "AUTO_APPROVE 默认关(守望人工审批)" "grep -q 'AUTO_APPROVE:-0' $S"
need "TG 通知挂钩≥3 处" "[ \$(grep -c 'tg-notify.sh' $S) -ge 3 ]"
# ⑧ 同产品同层防堆班（2026-12-15 盘面战役；2026-12-17 双向修复）
#    判例一（查询通道）：旧 needle「必须用全量 api/json、禁 tree=」固化了 12-15
#    的误诊口径——全量响应是 Run 惰性桩（disk-guard 12-16 判例：仅 _class/number/
#    url，无 building/parameters），桩态下防堆班检查恒空转（12-17 nearby #1930
#    在途时 #1931 照常入队、等锁 900s 超时再败，实证从未生效）。字段级 tree=
#    查询强制实体化 build 对象，是唯一可靠通道
#    判例二（匹配语义+盲区）：锁按层拆分后 api↔static 跨层允许并行（下游资源
#    锁序列化真实变更点），防堆班改按「PRODUCT 相同且层重叠」匹配；且排队未
#    出队的班也要计入（#1930/#1933 同 commit 同层并发排队实证，building=true
#    看不见排队班）。另加同层最近 SUCCESS 班 commit==origin/main HEAD 拒绝
#    纯重复触发（#1933 判例，FORCE_TRIGGER=1 可越）
need "防堆班检查在位" "grep -q '拒绝堆班' $S"
need "FORCE_TRIGGER 双闸（在途/排队 + 同 commit 预检）" "[ \$(grep -c 'FORCE_TRIGGER:-' \$S) -eq 2 ]"
need "防堆班查询用字段级 tree=（全量是惰性桩，12-16/12-17 判例）" "grep -q 'tree=builds%5Bnumber,building' $S"
need "防堆班响应含 building 字段哨兵（桩态不可信，不误拒不漏判）" "grep -q 'sys.exit(3)' $S"
need "排队班纳入防堆班（queue api 查询在位）" "grep -q 'queue/api/json' $S"
need "同 commit 预检走 ls-remote 对 origin/main" "grep -q 'ls-remote origin -h refs/heads/main' $S"
need "内层 SHA 从 BuildData(remoteUrls=noda-apps.git) 提取" "grep -q 'noda-apps.git' $S"
need "防堆班拒绝时 TG 告警" "grep -q '触发被拒' \$S"
need "跨层数据源依赖双向护栏（#2044/#2045 判例：static 烘线上 api 数据，api 重部署毒化在途 static 预渲染）" "grep -q '跨层依赖' \$S"
need "同 commit 拒绝时 TG 告警" "grep -q '同 commit 防重' \$S"
need "参数合法性预检在位（Choice 校验 500 前置拦截）" "grep -q '参数不在 job 选项列表' \$S"
need "预检 fail-open（查询失败放行）" "grep -q 'Jenkins 是最终裁判' \$S"
need "预检查询括号已 URL 编码" "grep -q 'tree=property%5BparameterDefinitions%5Bname,choices%5D%5D' \$S"

echo "== 防堆班 in-flight 解析行为（与脚本内 snippet 双向同步；2026-12-17 起按 PRODUCT+层重叠匹配） =="
PY_DUP='
import sys, json
d = json.load(sys.stdin, strict=False)
bs = d.get("builds", [])
if not any("building" in b for b in bs):
    sys.exit(3)  # Run 惰性桩：building/parameters 字段缺失，结果不可信
def _ov(a, b):
    return a == b or a == "all" or b == "all"
hits = []
for b in bs:
    if not b.get("building"):
        continue
    prod = lay = None
    for a in b.get("actions") or []:
        for p in a.get("parameters") or []:
            if p.get("name") == "PRODUCT":
                prod = p.get("value")
            elif p.get("name") == "LAYER":
                lay = p.get("value")
    if prod == sys.argv[1] and _ov(lay or "all", sys.argv[2]):
        hits.append(str(b["number"]))
print(",".join(hits[:5]))'
# 混层 fixture：1940=api 在途 / 1941=static 在途 / 1942=all 在途 /
# 1943=api 已完工 / 1944=www api 在途（异产品）
P_DUP='{"builds":[{"number":1940,"building":true,"actions":[{"parameters":[{"name":"PRODUCT","value":"nearby"},{"name":"LAYER","value":"api"}]}]},{"number":1941,"building":true,"actions":[{"parameters":[{"name":"PRODUCT","value":"nearby"},{"name":"LAYER","value":"static"}]}]},{"number":1942,"building":true,"actions":[{"parameters":[{"name":"PRODUCT","value":"nearby"},{"name":"LAYER","value":"all"}]}]},{"number":1943,"building":false,"actions":[{"parameters":[{"name":"PRODUCT","value":"nearby"},{"name":"LAYER","value":"api"}]}]},{"number":1944,"building":true,"actions":[{"parameters":[{"name":"PRODUCT","value":"www"},{"name":"LAYER","value":"api"}]}]}]}'
# 惰性桩形态（2026-12-16 disk-guard 判例同款）：全量 api/json 久置/重启后只剩
# _class/number/url，旧解析对此恒返回空 = 检查静默失效；新解析必须显式拒绝
P_STUB='{"builds":[{"_class":"org.jenkinsci.plugins.workflow.job.WorkflowRun","number":1930,"url":"http://x/job/noda-apps/1930/"},{"_class":"org.jenkinsci.plugins.workflow.job.WorkflowRun","number":1931,"url":"http://x/job/noda-apps/1931/"}]}'
need "api 触发命中同层+all（1940,1942），不命中 static/完工/异产品" "printf '%s' \"\$P_DUP\" | python3 -c \"\$PY_DUP\" nearby api 2>/dev/null | grep -qx '1940,1942'"
need "static 触发命中 static+all（1941,1942）——跨层不互斥的另一半" "printf '%s' \"\$P_DUP\" | python3 -c \"\$PY_DUP\" nearby static 2>/dev/null | grep -qx '1941,1942'"
need "all 触发命中全部在途（1940,1941,1942）" "printf '%s' \"\$P_DUP\" | python3 -c \"\$PY_DUP\" nearby all 2>/dev/null | grep -qx '1940,1941,1942'"
need "异产品不命中" "printf '%s' \"\$P_DUP\" | python3 -c \"\$PY_DUP\" www api 2>/dev/null | grep -qx '1944'"
need "无在途返回空" "[ -z \"\$(printf '%s' \"\$P_DUP\" | python3 -c \"\$PY_DUP\" nosuch api 2>/dev/null)\" ]"
need "惰性桩响应 exit 3（结果不可信信号，上游 fail-open 放行）" "{ printf '%s' \"\$P_STUB\" | python3 -c \"\$PY_DUP\" nearby api >/dev/null 2>&1; [ \$? -eq 3 ]; }"

echo "== 排队班解析行为（queue api，与脚本内 snippet 双向同步） =="
# #1930/#1933 判例：同 commit 同层并发排队——building=true 看不见排队班
PY_Q_DUP='
import sys, json
d = json.load(sys.stdin, strict=False)
def _ov(a, b):
    return a == b or a == "all" or b == "all"
hits = []
for it in d.get("items") or []:
    t = it.get("task") or {}
    if t.get("name") != sys.argv[3]:
        continue
    prod = lay = None
    for a in it.get("actions") or []:
        for p in a.get("parameters") or []:
            if p.get("name") == "PRODUCT":
                prod = p.get("value")
            elif p.get("name") == "LAYER":
                lay = p.get("value")
    if prod == sys.argv[1] and _ov(lay or "all", sys.argv[2]):
        hits.append("q" + str(it.get("id")))
print(",".join(hits[:5]))'
P_QUEUE='{"items":[{"id":301,"task":{"name":"noda-apps"},"actions":[{"parameters":[{"name":"PRODUCT","value":"nearby"},{"name":"LAYER","value":"api"}]}]},{"id":302,"task":{"name":"noda-apps"},"actions":[{"parameters":[{"name":"PRODUCT","value":"nearby"},{"name":"LAYER","value":"static"}]}]},{"id":303,"task":{"name":"other-job"},"actions":[{"parameters":[{"name":"PRODUCT","value":"nearby"},{"name":"LAYER","value":"api"}]}]},{"id":304,"task":{"name":"noda-apps"},"actions":[{"parameters":[{"name":"PRODUCT","value":"nearby"},{"name":"LAYER","value":"all"}]}]}]}'
need "api 触发命中排队同层+all（q301,q304）" "printf '%s' \"\$P_QUEUE\" | python3 -c \"\$PY_Q_DUP\" nearby api noda-apps 2>/dev/null | grep -qx 'q301,q304'"
need "static 触发命中排队 static+all（q302,q304）" "printf '%s' \"\$P_QUEUE\" | python3 -c \"\$PY_Q_DUP\" nearby static noda-apps 2>/dev/null | grep -qx 'q302,q304'"
need "异产品排队项不命中" "[ -z \"\$(printf '%s' \"\$P_QUEUE\" | python3 -c \"\$PY_Q_DUP\" www api noda-apps 2>/dev/null)\" ]"

echo "== 同 commit 预检解析行为（与脚本内 snippet 双向同步） =="
# 最近 SUCCESS 班选取：只认同产品+层重叠、取班号最大；FAILURE 不算
PY_LASTOK='
import sys, json
d = json.load(sys.stdin, strict=False)
def _ov(a, b):
    return a == b or a == "all" or b == "all"
best = 0
for b in d.get("builds", []):
    if b.get("result") != "SUCCESS":
        continue
    prod = lay = None
    for a in b.get("actions") or []:
        for p in a.get("parameters") or []:
            if p.get("name") == "PRODUCT":
                prod = p.get("value")
            elif p.get("name") == "LAYER":
                lay = p.get("value")
    if prod == sys.argv[1] and _ov(lay or "all", sys.argv[2]) and int(b["number"]) > best:
        best = int(b["number"])
print(best if best else "")'
P_LASTOK='{"builds":[{"number":1950,"result":"FAILURE","actions":[{"parameters":[{"name":"PRODUCT","value":"nearby"},{"name":"LAYER","value":"api"}]}]},{"number":1949,"result":"SUCCESS","actions":[{"parameters":[{"name":"PRODUCT","value":"nearby"},{"name":"LAYER","value":"api"}]}]},{"number":1948,"result":"SUCCESS","actions":[{"parameters":[{"name":"PRODUCT","value":"nearby"},{"name":"LAYER","value":"static"}]}]},{"number":1947,"result":"SUCCESS","actions":[{"parameters":[{"name":"PRODUCT","value":"nearby"},{"name":"LAYER","value":"api"}]}]}]}'
need "api 取最新 SUCCESS（1949，跳过 FAILURE 与更老班）" "printf '%s' \"\$P_LASTOK\" | python3 -c \"\$PY_LASTOK\" nearby api 2>/dev/null | grep -qx '1949'"
need "static 取本层最新 SUCCESS（1948）" "printf '%s' \"\$P_LASTOK\" | python3 -c \"\$PY_LASTOK\" nearby static 2>/dev/null | grep -qx '1948'"
need "窗口内无匹配 SUCCESS 返回空（fail-open）" "[ -z \"\$(printf '%s' \"\$P_LASTOK\" | python3 -c \"\$PY_LASTOK\" auth api 2>/dev/null)\" ]"
# 内层 noda-apps SHA 提取：BuildData 按 remoteUrls 区分内外层仓（12-17 活体
# 实证 #1932 两 BuildData，apps SHA=8c486f1 与 origin/main 一致——#1933 重复
# 班正是本预检能拦的形态）
PY_INNERSHA='
import sys, json
d = json.load(sys.stdin, strict=False)
for a in d.get("actions") or []:
    urls = a.get("remoteUrls") or []
    if any("noda-apps.git" in u for u in urls):
        sha = (a.get("lastBuiltRevision") or {}).get("SHA1") or ""
        print(sha[:7])
        break'
P_BD='{"actions":[{"remoteUrls":["git@github.com:wangdianwen/noda-infra.git"],"lastBuiltRevision":{"SHA1":"e72c4a1192d1f261869594016846c784034655e7"}},{"remoteUrls":["git@github.com:wangdianwen/noda-apps.git"],"lastBuiltRevision":{"SHA1":"8c486f1a09c9dbac3a2f3f126bf9427b0f80ecc7"}}]}'
P_BD_MISSING='{"actions":[{"remoteUrls":["git@github.com:wangdianwen/noda-apps.git"]}]}'
need "内层 SHA 提取 7 位（8c486f1，不误取外层 infra SHA）" "printf '%s' \"\$P_BD\" | python3 -c \"\$PY_INNERSHA\" 2>/dev/null | grep -qx '8c486f1'"
need "BuildData 缺 SHA 返回空（fail-open）" "[ -z \"\$(printf '%s' \"\$P_BD_MISSING\" | python3 -c \"\$PY_INNERSHA\" 2>/dev/null)\" ]"
# ⑤ macOS bash 3.2 会把紧跟 $VAR 的多字节字符并进变量名（实弹抓过：$MODE）→ unbound）
if python3 - "$S" << 'PYEOF'
import re, sys
s = open(sys.argv[1], encoding="utf-8").read()
bad = re.findall(r"\$[A-Za-z_][A-Za-z0-9_]*[^\x00-\x7F]", s)
if bad:
    print("    bad:", bad)
sys.exit(1 if bad else 0)
PYEOF
then echo "  ✓ 无 \$VAR 紧跟非 ASCII（bash 3.2 变量名吞噬坑）"; else echo "  ✗ \$VAR 紧跟非 ASCII"; FAIL=1; fi

echo "== json_field 行为（strict=False 与队列项取号） =="
# 与脚本内 json_field 同款 snippet（改动须双向同步）
PY='
import sys, json
d = json.load(sys.stdin, strict=False)
print(eval(sys.argv[1]))'
P_CTRL=$'{"lastBuild":{"number":538,"why":"queued-ctrl\x01char"}}'
need "控制字符载荷 strict=False 可析" "printf '%s' \"\$P_CTRL\" | python3 -c \"\$PY\" 'd[\"lastBuild\"][\"number\"]' 2>/dev/null | grep -q 538"
need "严格解析对同载荷必炸（坑仍在的证明）" "! printf '%s' \"\$P_CTRL\" | python3 -c 'import sys,json;json.load(sys.stdin)' 2>/dev/null"
P_Q='{"executable":{"number":539,"url":"http://x/job/noda-apps/539/"},"why":"awaiting"}'
need "队列项 executable 取号" "printf '%s' \"\$P_Q\" | python3 -c \"\$PY\" '(d.get(\"executable\") or {}).get(\"number\")' 2>/dev/null | grep -q 539"
P_NONE='{"executable":null,"why":"pending"}'
need "未出队返回 None 可识别" "printf '%s' \"\$P_NONE\" | python3 -c \"\$PY\" '(d.get(\"executable\") or {}).get(\"number\")' 2>/dev/null | grep -q None"

echo "== gate-action.sh 守卫（人工三选唯一可用入口） =="
G="$DIR/gate-action.sh"
need "gate-action bash 语法" "bash -n $G"
need "gate-action 三选项校验" "grep -q 'deploy_prod|rebuild_preprod|abort' $G"
need "gate-action 全部 curl 带会话 cookie" "! grep -nE 'curl -s' $G | grep -vE -- '-[bc] \"\\\$JAR\"'"
need "gate-action InputAction 正确类路径" "grep -q 'workflow.support.steps.input.InputAction' $G"
need "gate-action 存在性判断用 wfapi" "grep -q 'wfapi/pendingInputActions' $G"

echo "== 活体冒烟（只读） =="
if curl -s --max-time 5 "http://localhost:8080/api/json" >/dev/null 2>&1; then
  need "本机 Jenkins 可达且 lastCompletedBuild 可按新法解析" \
    "curl -s --max-time 5 http://localhost:8080/job/noda-apps/lastCompletedBuild/api/json?tree=number,result | python3 -c \"\$PY\" 'str(d[\"number\"])+\"/\"+str(d[\"result\"])' 2>/dev/null | grep -qE '[0-9]+/(SUCCESS|FAILURE|UNSTABLE|ABORTED)'"
else
  echo "  - Jenkins 不可达，跳过活体冒烟"
fi

[ "$FAIL" = 0 ] && { echo "ALL PASS"; exit 0; } || { echo "FAILED"; exit 1; }
