#!/usr/bin/env bash
# trigger-and-approve.sh — Jenkins noda-apps 发布触发 + 批准门自动化
#
# 背景：input 批准门的 HTML 表单 POST 恒 400（"This page expects a form submission"），
# 可靠路径是 Script Console 直接调 InputStepExecution.proceed。本脚本固化实战全流程：
#   crumb+cookie → buildWithParameters → 队列项等出队取自己的构建号 →
#   轮询 input 出现 → scriptText 批准 → 等待结果
#
# 2026-10-06：浏览器审批按钮已修复可用（Jenkins 2.580.1 原生提交带 json +
# simple-theme-plugin 注入 userContent/fix-input-json.js 兜底，真浏览器
# Proceed/Abort 三连测通过）；本脚本的 Script Console 批准仅服务 AUTO_APPROVE=1。
#
# 2026-10-04 加固（实战三坑，见 spec/ledger）：
#   ① 所有 GET 必须带 -b "$JAR"——匿名读会被 Jenkins 间歇性回 HTML 登录页，
#     python 在 char 0 炸 JSONDecodeError（触发成功但脚本死于批准轮询前）
#   ② 构建号从 buildWithParameters 的 Location 队列项等出队取得，不盯 lastBuild
#     （并行会话抢号坑；队列项按构造即本次请求，天然自识别）。队列项丢失时回退
#     lastBuild + 强制按 PRODUCT 参数核对，参数不符即退出
#   ③ JSON 解析一律 strict=False——并行会话构建参数含未转义控制字符会炸严格解析
#   ④ tree 查询的 [] 一律 URL 编码 %5B/%5D（zsh glob 坑）
#
# 2026-10-05 ⑤ 批准门存在性判断改 wfapi/pendingInputActions（无 pending 返回
#   [] HTTP 200，干净布尔）——/input/ 页 HTML 正则抓执行 id 太脆：id 首字符可能
#   大写（A/C/E/F 约 1/3，#610/#611 同日双卡实证），批准走 Script Console 遍历
#   executions 本就不需要 id。
# ⑥ TG 通知/告警（tg-notify.sh，凭据 config/telegram.env）：审批门放行、构建
#   完成结果、卡死退出均推送；通知失败静默不阻塞发布。
# ⑦ AUTO_APPROVE（2026-10-06 起默认 0=守望人工审批：不批准，每 10 分钟 TG 提醒，
#   等人工处理；=1 恢复自动批准 deploy_prod）。人工审批两条路：
#   浏览器构建页选 ACTION 后点 Proceed（或 gate-action.sh 三选，等价）。
#
# 前提：Jenkins 跑在本机 :8080（2026-10-05 实测 useSecurity=True，匿名只读；
# 构建触发需 admin basic auth，凭据 config/jenkins-admin.env），crumb+session 仍必须。
# 用法：jenkins/trigger-and-approve.sh <PRODUCT> <LAYER> <DEPLOY_MODE>
#   例：AUTO_APPROVE=1 jenkins/trigger-and-approve.sh class api normal  # 显式恢复全自动
set -euo pipefail

PRODUCT="${1:?用法: $0 <PRODUCT> <LAYER> <DEPLOY_MODE>}"
DIR="$(cd "$(dirname "$0")" && pwd)"

# admin basic auth（2026-10-05：Jenkins 开启安全域后匿名 POST 一律 403/login 跳转）
source "$DIR/config/jenkins-admin.env"
AUTH=("-u" "${JENKINS_ADMIN_USER}:${JENKINS_ADMIN_PASSWORD}")
LAYER="${2:-api}"
MODE="${3:-normal}"
AUTO_APPROVE="${AUTO_APPROVE:-0}"
JENKINS="${JENKINS_URL:-http://localhost:8080}"
JOB="noda-apps"
# macOS mktemp 模板 X 不在末尾时按字面量处理（残留同名文件后恒 "File exists"，
# 2026-10-07 #654 触发两连败实证）——先建无后缀临时文件再改后缀
JAR=$(mktemp /tmp/jenkins-ta.XXXXXX) && mv "$JAR" "$JAR.jar" && JAR="$JAR.jar"
HDR=$(mktemp /tmp/jenkins-ta.XXXXXX) && mv "$HDR" "$HDR.hdr" && HDR="$HDR.hdr"
trap 'rm -f "$JAR" "$HDR"' EXIT

# json_field EXPR：stdin 收 JSON，strict=False 容忍控制字符，EXPR 在 d 上求值。
json_field() {
  python3 -c '
import sys, json
d = json.load(sys.stdin, strict=False)
print(eval(sys.argv[1]))' "$1"
}

crumb_header() {
  curl -s --max-time 10 "${AUTH[@]}" -b "$JAR" "$JENKINS/crumbIssuer/api/json" |
    json_field 'd["crumbRequestField"]+": "+d["crumb"]'
}

# 1. 会话 + crumb
curl -s --max-time 10 "${AUTH[@]}" -c "$JAR" "$JENKINS/login" >/dev/null
CRUMB=$(crumb_header)

# 1.4 参数合法性预检（2026-12-15 snagme 实证）：PRODUCT/LAYER/MODE 必须在 job 的
# Choice 选项列表内——非法选项值被 ChoiceParameterDefinition 校验直接 500，触发端
# 只拿到裸 500 一头雾水。查询成功且明确不在列表才拒绝；查询失败/解析异常放行
# （fail-open：Jenkins 是最终裁判，这里只做友好预检）
CHOICES=$(curl -s --max-time 10 "${AUTH[@]}" -b "$JAR" \
  "$JENKINS/job/$JOB/api/json?tree=property%5BparameterDefinitions%5Bname,choices%5D%5D" 2>/dev/null | python3 -c '
import sys, json
d = json.load(sys.stdin, strict=False)
out = {}
for prop in d.get("property") or []:
    for pd in prop.get("parameterDefinitions") or []:
        if pd.get("choices"):
            out[pd["name"]] = pd["choices"]
print("|".join([",".join(out.get("PRODUCT") or []), ",".join(out.get("LAYER") or []), ",".join(out.get("DEPLOY_MODE") or [])]))' 2>/dev/null || true)
if [ -n "$CHOICES" ]; then
  PC="$(echo "$CHOICES" | cut -d'|' -f1)"; LC="$(echo "$CHOICES" | cut -d'|' -f2)"; MC="$(echo "$CHOICES" | cut -d'|' -f3)"
  BAD=""
  case ",$PC," in *",$PRODUCT,"*) ;; *) [ -n "$PC" ] && BAD="PRODUCT=$PRODUCT" ;; esac
  if [ -z "$BAD" ] && [ -n "$LC" ]; then case ",$LC," in *",$LAYER,"*) ;; *) BAD="LAYER=$LAYER" ;; esac; fi
  if [ -z "$BAD" ] && [ -n "$MC" ]; then case ",$MC," in *",$MODE,"*) ;; *) BAD="DEPLOY_MODE=$MODE" ;; esac; fi
  if [ -n "$BAD" ]; then
    echo "⛔ 参数不在 job 选项列表：${BAD}——Choice 校验会 500，未触发"
    echo "   合法 PRODUCT: $PC"
    exit 1
  fi
fi

# 1.5 同产品同层在途/排队防堆班（2026-12-15 盘面战役；2026-12-17 双向修复）：
# 匹配语义=PRODUCT 相同且层重叠（同层互斥；api↔static 跨层允许并行——门禁锁
# 已按层拆分 build-<product>-<layer>，真实变更点由下游资源锁序列化；all 与任何
# 层重叠）。检查两个来源：building=true 的在途班 + 队列中未出队的班（原检查
# 只看 building——#1930/#1933 同 commit 同层并发排队就是这么漏进的）。
# 查询通道判例：全量 api/json 是 Run 惰性桩（disk-guard 2026-12-16 判例：仅
# _class/number/url，无 building/parameters；12-15 观察到的「tree= 塌缩」即桩态
# 摆动的误诊），桩态下本检查恒空转——12-17 nearby #1930 在途时 #1931 照常入队、
# 等锁 900s 超时再败，全天 5 班堆叠实证。改字段级 tree= 查询（强制实体化），
# 响应无 building 字段即 exit 3 弃用（→ 空 → 放行，fail-open：管线 Queue Gate
# 是最终屏障，此处只做友好预检，对齐 1.4 预检口径）。FORCE_TRIGGER=1 显式越过
if [ -z "${FORCE_TRIGGER:-}" ]; then
  INFLIGHT=$(curl -s --max-time 10 "${AUTH[@]}" -b "$JAR" \
    "$JENKINS/job/$JOB/api/json?tree=builds%5Bnumber,building,actions%5Bparameters%5Bname,value%5D%5D%5D" 2>/dev/null |
    python3 -c '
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
print(",".join(hits[:5]))' "$PRODUCT" "$LAYER" 2>/dev/null) || INFLIGHT=""
  QUEUED=$(curl -s --max-time 10 "${AUTH[@]}" -b "$JAR" \
    "$JENKINS/queue/api/json?tree=items%5Bid,task%5Bname%5D,actions%5Bparameters%5Bname,value%5D%5D%5D" 2>/dev/null |
    python3 -c '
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
print(",".join(hits[:5]))' "$PRODUCT" "$LAYER" "$JOB" 2>/dev/null) || QUEUED=""
  # 1.5b 跨层数据源依赖（2026-12-19 #2044/#2045 判例，双向）：static 班构建期从
  # 线上 prod api 烘数据（BFF_URL）——static 在途时触发 api（重部署窗口）会毒化
  # 在途 static 的预渲染（BFF 挂起→页面 60s 超时×N 重试拖慢整班）；api 在途时触发
  # static 同理撞窗口。两个方向都查：触发 api 查同产品 static 在途/排队，触发
  # static 查同产品 api 在途/排队；命中即拒；FORCE_TRIGGER=1 可越过。
  case "$LAYER" in
    api|static)
      _X_LAYER=$([ "$LAYER" = "api" ] && echo static || echo api)
      API_HIT=$( { curl -s --max-time 10 "${AUTH[@]}" -b "$JAR" \
        "$JENKINS/job/$JOB/api/json?tree=builds%5Bnumber,building,actions%5Bparameters%5Bname,value%5D%5D%5D" 2>/dev/null |
        python3 -c '
import sys, json
d = json.load(sys.stdin, strict=False)
if not any("building" in b for b in d.get("builds", [])):
    sys.exit(3)
hits = []
for b in d.get("builds", []):
    if not b.get("building"):
        continue
    prod = lay = None
    for a in b.get("actions") or []:
        for p in a.get("parameters") or []:
            if p.get("name") == "PRODUCT":
                prod = p.get("value")
            elif p.get("name") == "LAYER":
                lay = p.get("value")
    if prod == sys.argv[1] and (lay or "all") in (sys.argv[2], "all"):
        hits.append(str(b["number"]))
print(",".join(hits[:5]))' "$PRODUCT" "$_X_LAYER" 2>/dev/null
        curl -s --max-time 10 "${AUTH[@]}" -b "$JAR" \
        "$JENKINS/queue/api/json?tree=items%5Bid,task%5Bname%5D,actions%5Bparameters%5Bname,value%5D%5D%5D" 2>/dev/null |
        python3 -c '
import sys, json
d = json.load(sys.stdin, strict=False)
hits = []
for it in d.get("items") or []:
    t = it.get("task") or {}
    if t.get("name") != sys.argv[2]:
        continue
    prod = lay = None
    for a in it.get("actions") or []:
        for p in a.get("parameters") or []:
            if p.get("name") == "PRODUCT":
                prod = p.get("value")
            elif p.get("name") == "LAYER":
                lay = p.get("value")
    if prod == sys.argv[1] and (lay or "all") in (sys.argv[3], "all"):
        hits.append("q" + str(it.get("id")))
print(",".join(hits[:5]))' "$PRODUCT" "$JOB" "$_X_LAYER" 2>/dev/null
      } 2>/dev/null) || API_HIT=""
      if [ -n "$API_HIT" ]; then
        echo "⛔ 跨层依赖：同产品 ${_X_LAYER} 班在途/排队（${API_HIT}）——${LAYER} 与 ${_X_LAYER} 共享线上 api 数据面，撞重部署窗口会拖垮整班（#2044/#2045 判例）；等它完工再触发，或 FORCE_TRIGGER=1 越过"
        "$DIR/tg-notify.sh" "⛔ ${PRODUCT}/${LAYER}/${MODE} 触发被拒：${_X_LAYER} 班在途/排队 ${API_HIT}（跨层数据源依赖判例）" || true
        exit 1
      fi
      ;;
  esac
  if [ -n "$INFLIGHT" ] || [ -n "$QUEUED" ]; then
    echo "⛔ 同产品同层 ${PRODUCT}/${LAYER} 已有在途/排队班（在途: ${INFLIGHT:-无}｜排队: ${QUEUED:-无}），拒绝堆班——等它完工/审批后再触发"
    echo "   （跨层（api↔static）不受此限；确要叠加请 FORCE_TRIGGER=1 重跑；盲目堆班会叠审批门并挤爆溢出槽）"
    "$DIR/tg-notify.sh" "⛔ ${PRODUCT}/${LAYER}/${MODE} 触发被拒：同层在途班 ${INFLIGHT:-无}/排队班 ${QUEUED:-无}（防堆班）" || true
    exit 1
  fi
fi

# 1.6 同层纯重复触发预检（2026-12-17 #1933 判例：与 #1930 同 commit 同层并发
# 排队，整班 Build+等锁纯浪费）。判定：同产品层重叠的最近 result=SUCCESS 班的
# 内层 noda-apps SHA == origin/main HEAD（ls-remote 网络真值，与管线新鲜度门禁
# 同源）。内层 SHA 从该班 BuildData 提取（remoteUrls=noda-apps.git 识别内外层，
# 12-17 活体实证 #1932 两 BuildData、apps SHA 可取，历史班次通用；description
# 法只覆盖新班不可用）。任一环节取不到（窗口内无 SUCCESS 班/BuildData 缺失/
# ls-remote 失败）→ 放行 fail-open——管线侧 pipeline_check_freshness 仍兜底。
# FORCE_TRIGGER=1 显式越过（与 1.5 同开关）
if [ -z "${FORCE_TRIGGER:-}" ]; then
  LASTOK=$(curl -s --max-time 10 "${AUTH[@]}" -b "$JAR" \
    "$JENKINS/job/$JOB/api/json?tree=builds%5Bnumber,result,actions%5Bparameters%5Bname,value%5D%5D%5D%7B0,30%7D" 2>/dev/null |
    python3 -c '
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
print(best if best else "")' "$PRODUCT" "$LAYER" 2>/dev/null) || LASTOK=""
  if [ -n "$LASTOK" ]; then
    INNER_SHA=$(curl -s --max-time 10 "${AUTH[@]}" -b "$JAR" \
      "$JENKINS/job/$JOB/$LASTOK/api/json?tree=actions%5BremoteUrls,lastBuiltRevision%5BSHA1%5D%5D" 2>/dev/null |
      python3 -c '
import sys, json
d = json.load(sys.stdin, strict=False)
for a in d.get("actions") or []:
    urls = a.get("remoteUrls") or []
    if any("noda-apps.git" in u for u in urls):
        sha = (a.get("lastBuiltRevision") or {}).get("SHA1") or ""
        print(sha[:7])
        break' 2>/dev/null) || INNER_SHA=""
    HEAD_SHA=$(git -C "${NODA_APPS_DIR:-$HOME/Project/noda-apps}" ls-remote origin -h refs/heads/main 2>/dev/null | awk 'NR==1{print substr($1,1,7)}')
    if [ -n "$INNER_SHA" ] && [ -n "$HEAD_SHA" ] && [ "$INNER_SHA" = "$HEAD_SHA" ]; then
      echo "⛔ 同层纯重复触发：最近 SUCCESS 班 #$LASTOK 已部署 origin/main HEAD ${HEAD_SHA}（同 commit 重发无新产物）"
      echo "   （代码有新提交后再触发；确要强制重发请 FORCE_TRIGGER=1）"
      "$DIR/tg-notify.sh" "⛔ ${PRODUCT}/${LAYER}/${MODE} 触发被拒：#$LASTOK 已部署 origin/main HEAD ${HEAD_SHA}（同 commit 防重）" || true
      exit 1
    fi
  fi
fi

# 2. 触发：Location 头 = 我们的队列项（出队后即本次请求的构建号）
HTTP=$(curl -s "${AUTH[@]}" -b "$JAR" -H "$CRUMB" -X POST \
  "$JENKINS/job/$JOB/buildWithParameters" \
  --data "PRODUCT=$PRODUCT" --data "LAYER=$LAYER" --data "DEPLOY_MODE=$MODE" \
  -D "$HDR" -w '%{http_code}' -o /dev/null)
[ "$HTTP" = "201" ] || { echo "触发失败 HTTP=$HTTP"; "$DIR/tg-notify.sh" "❌ Jenkins ${PRODUCT}/${LAYER}/${MODE} 触发失败 HTTP=${HTTP}" || true; exit 1; }
QITEM=$(grep -i '^location:' "$HDR" | tail -1 | tr -d '\r' | awk '{print $2}' | sed 's:/*$::')
[ -n "$QITEM" ] && [ "$QITEM" != "/" ] || { echo "未取得队列项 Location，请手动核对队列"; exit 1; }

# 3. 等出队拿自己的构建号（最长 10 分钟；执行器被并行会话占着时在此等）
BUILD=""
for i in $(seq 1 60); do
  OUT=$(curl -s --max-time 10 "${AUTH[@]}" -b "$JAR" "$QITEM/api/json" || true)
  if [ -n "$OUT" ]; then
    N=$(printf '%s' "$OUT" | json_field '(d.get("executable") or {}).get("number")' 2>/dev/null || true)
    if [ -n "$N" ] && [ "$N" != "None" ]; then BUILD=$N; break; fi
  fi
  sleep 10
done
if [ -z "$BUILD" ]; then
  echo "⚠️ 队列项 10 分钟未出队，回退 lastBuild 并按 PRODUCT 参数核对"
  BUILD=$(curl -s --max-time 10 "${AUTH[@]}" -b "$JAR" \
    "$JENKINS/job/$JOB/api/json?tree=lastBuild%5Bnumber%5D" | json_field 'd["lastBuild"]["number"]')
  P=$(curl -s --max-time 10 "${AUTH[@]}" -b "$JAR" \
    "$JENKINS/job/$JOB/$BUILD/api/json?tree=actions%5Bparameters%5Bname,value%5D%5D" |
    json_field '"|".join(p["value"] for a in d["actions"] for p in a.get("parameters", []) if p["name"] == "PRODUCT")' 2>/dev/null || echo "?")
  [ "$P" = "$PRODUCT" ] || { echo "构建#$BUILD PRODUCT=$P ≠ ${PRODUCT}，疑似并行会话构建，退出"; exit 1; }
fi
echo "build#$BUILD 已触发（PRODUCT=$PRODUCT LAYER=$LAYER MODE=${MODE}）"

# 4. 轮询批准门（最长 30 分钟；preprod 验证通过后才会出 input）
# 存在性判断用 wfapi（无 pending 返回 [] HTTP 200）；批准本身走 Script Console
# 遍历 executions，不需要 id——HTML 正则抓 id 当判据的旧法已废（⑤）
pending_count() {
  local pend
  pend=$(curl -s --max-time 10 "${AUTH[@]}" -b "$JAR" \
    "$JENKINS/job/$JOB/$BUILD/wfapi/pendingInputActions" || true)
  printf '%s' "$pend" | json_field 'len(d)' 2>/dev/null || echo 0
}

approve_gate() {
  [ "$(pending_count)" != "0" ] || return 1
  CRUMB=$(crumb_header)   # crumb 绑会话且有时效（实测 ~1h），批准前重新取
  curl -s --max-time 30 "${AUTH[@]}" -b "$JAR" -H "$CRUMB" -X POST "$JENKINS/scriptText" \
    --data-urlencode "script=
def j = Jenkins.instance.getItem(\"$JOB\")
def b = j.getBuildByNumber($BUILD)
def ia = b.getAction(org.jenkinsci.plugins.workflow.support.steps.input.InputAction.class)
ia.getExecutions().each { ex -> println(\"approving: \" + ex.getInput().getMessage()); ex.proceed([\"ACTION\": \"deploy_prod\"]) }
println(\"approved\")" | tail -1
}

APPROVED_TG=0   # 审批门放行只推一次
for i in $(seq 1 60); do
  STATE=$(curl -s --max-time 10 "${AUTH[@]}" -b "$JAR" \
    "$JENKINS/job/$JOB/$BUILD/api/json?tree=building,result" |
    json_field 'str(d["building"]).lower()+"/"+str(d["result"])' 2>/dev/null || echo "parse-error")
  case "$STATE" in
    false/SUCCESS) echo "build#$BUILD 完成: $STATE"; exit 0 ;;
    false/*)
      echo "build#$BUILD 完成: $STATE"
      "$DIR/tg-notify.sh" "❌ Jenkins #${BUILD} ${PRODUCT}/${LAYER}/${MODE} 结束：${STATE#false/}" || true
      exit 1 ;;
  esac
  if [ "$(pending_count)" != "0" ]; then
    if [ "$AUTO_APPROVE" = "1" ]; then
      OUT=$(approve_gate || true)
      [ -n "$OUT" ] && echo "$OUT"
      if [ "$APPROVED_TG" = "0" ] && [ "$(pending_count)" = "0" ]; then
        APPROVED_TG=1
        "$DIR/tg-notify.sh" "🤖 Jenkins #${BUILD} ${PRODUCT}/${LAYER}/${MODE} 审批门已自动放行 deploy_prod（AUTO_APPROVE=1）；需拦截请尽快到构建页 Stop" || true
      fi
    elif [ $((i % 20)) = 1 ]; then
      echo "⏸ #${BUILD} 等待人工审批（AUTO_APPROVE=0）"
      "$DIR/tg-notify.sh" "⏸ Jenkins #${BUILD} ${PRODUCT}/${LAYER}/${MODE} 等待人工审批（6h 超时）→ 浏览器构建页选 ACTION 点 Proceed，或 gate-action.sh ${BUILD} deploy_prod|rebuild_preprod|abort" || true
    fi
  fi
  sleep 30
done
echo "30 分钟未完成，退出（构建仍在后台跑，可手动查看）"
"$DIR/tg-notify.sh" "⏰ Jenkins #${BUILD} ${PRODUCT}/${LAYER}/${MODE} 守望 30 分钟未结束，脚本退出（构建仍后台运行）" || true
exit 2
