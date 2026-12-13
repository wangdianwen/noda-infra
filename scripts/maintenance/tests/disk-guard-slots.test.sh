#!/bin/bash
# ============================================
# disk-guard-slots.test.sh — disk-guard 槽位判定的离线验证
# ============================================
# 为什么需要它：disk-guard 靠「班次号 % 槽数 = 槽位」判定哪个 Jenkins 槽位在途。
# 取模数与 jenkins/Jenkinsfile.apps 的 customWorkspace 一旦不一致，在途工作区的
# 产物会被当空闲清理（noda-apps#1743 同类事故：审批通过后 Deploy 首步哨兵缺失）。
# 改任一端的槽数后跑本测试；输出全 PASS 且退出码 0 才算通过。
#
# 做法：把 disk-guard.sh 中 main() 之前的函数与变量 source 进来，用临时目录造
# 槽位、起一个假 Jenkins 接口喂指定的班次状态，直接调用两个清理函数并断言结果。
# 不触碰真实 Jenkins 目录、不发 TG、不动 Docker。
#
# 覆盖：取模一致（在途受保护 / 失败槽位按清单回收 / 台账与密钥目录保留）、
#       锁登记新鲜与过期、取模不一致与过渡期（双取模并集仍保护在途槽位）、
#       builds 解析失败、Jenkins 接口不可达、溢出工作区 ws-N@K（主槽位被占时
#       Jenkins 分配的一次性目录：所在槽位有在途班次则保留，否则整体回收，
#       @tmp 不动）。
#
# 验证守卫本身是否真在拦截：把被测脚本换成修复前的版本（如
#   git show <旧提交>:scripts/maintenance/disk-guard.sh > /tmp/old.sh; 本脚本 /tmp/old.sh
# ），对应断言必须转 FAIL；仍是 PASS 说明断言没咬住。
# 依赖：macOS（date -v）、bash、python3、curl。约 10 秒。
# 用法：bash scripts/maintenance/tests/disk-guard-slots.test.sh [disk-guard.sh 路径]
# ============================================

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="${1:-$HERE/../disk-guard.sh}"
[ -f "$SCRIPT" ] || { echo "找不到 disk-guard.sh: $SCRIPT" >&2; exit 2; }

S="$(mktemp -d /tmp/dg-slots.XXXXXX)"
PORT="$(python3 -c "import socket; s=socket.socket(); s.bind(('127.0.0.1', 0)); print(s.getsockname()[1])")"
API_PID=""
stop_api() { [ -n "$API_PID" ] && kill "$API_PID" 2>/dev/null; wait "$API_PID" 2>/dev/null; API_PID=""; }
trap 'stop_api; rm -rf "$S"' EXIT

export HOME="$S/home"; mkdir -p "$HOME"
export JENKINS_URL="http://127.0.0.1:$PORT"
export NODA_GUARD_JENKINS_WS_ROOT="$S/ws"

awk '/^main\(\)$/{exit} {print}' "$SCRIPT" > "$S/lib.sh"

R0="ws-0/noda-apps"                 # 断言用路径一律相对 ws 根，带槽位号
W0="ws-0/noda-apps/nearby/web"
W1="ws-1/noda-apps/nearby/web"

mk() { mkdir -p "$(dirname "$1")"; : > "$1"; }
seed() {
    rm -rf "$S/ws"; local R="$S/ws"
    for f in nearby/web/.next/server/app/x.rsc nearby/web/.next/types/routes.d.ts \
             nearby/web/out/en.html node_modules/.pnpm/x/y.js .turbo/blank \
             e2e/playwright-report/index.html e2e/node_modules/z.js \
             .git/HEAD nearby/web/src/app.tsx nearby/web/public/a.webp \
             .noda-manifest-state; do mk "$R/$R0/$f"; done
    for f in nearby/web/.next/server/app/y.rsc nearby/web/out/en.html \
             node_modules/.pnpm/z.js .git/HEAD nearby/web/src/app.tsx; do mk "$R/ws-1/noda-apps/$f"; done
    mk "$R/ws-0@tmp/secretFiles/k"
    # 全部文件活动时间设为 2 小时前：通过「30min 内有文件活动」门
    find "$R" -type f -exec touch -t "$(date -v-2H +%Y%m%d%H%M)" {} +
}
api() {   # $1 = 场景 JSON；每次请求现读，便于切换场景
    python3 - "$PORT" "$1" <<'PY' &
import http.server, sys
port, path = int(sys.argv[1]), sys.argv[2]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = open(path, 'rb').read()
        self.send_response(200); self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
http.server.HTTPServer(('127.0.0.1', port), H).serve_forever()
PY
    API_PID=$!
    for _ in 1 2 3 4 5 6 7 8 9 10; do curl -s -o /dev/null -m 1 "$JENKINS_URL/ping" && return 0; sleep 0.3; done
    echo "  !! 假接口未就绪"; return 1
}

pass=0; fail=0
chk() { if eval "$2" >/dev/null 2>&1; then pass=$((pass+1)); echo "  PASS  $1"; else fail=$((fail+1)); echo "  FAIL  $1  〔$2〕"; fi; }
ex()   { [ -e "$S/ws/$1" ]; }
gone() { [ ! -e "$S/ws/$1" ]; }
O=""   # 输出断言用全局变量，避免 heredoc / 管道子壳
has()    { grep -q -- "$1" <<<"$O"; }
hasnot() { ! grep -q -- "$1" <<<"$O"; }

# 字段顺序贴近真实 Jenkins 响应
REAL='{"_class":"org.jenkinsci.plugins.workflow.job.WorkflowJob","builds":[{"_class":"org.jenkinsci.plugins.workflow.job.WorkflowRun","building":true,"number":1787},{"_class":"org.jenkinsci.plugins.workflow.job.WorkflowRun","building":false,"number":1786,"result":"FAILURE"},{"_class":"org.jenkinsci.plugins.workflow.job.WorkflowRun","building":false,"number":1785,"result":"FAILURE"},{"_class":"org.jenkinsci.plugins.workflow.job.WorkflowRun","building":false,"number":1784,"result":"SUCCESS"}]}'
BAD='{"_class":"x","builds":[{"_class":"y","building":true,"number":"oops","result":null}]}'
REAL2='{"_class":"org.jenkinsci.plugins.workflow.job.WorkflowJob","builds":[{"_class":"org.jenkinsci.plugins.workflow.job.WorkflowRun","building":true,"number":1786}]}'
echo "$REAL" > "$S/real.json"; echo "$BAD" > "$S/bad.json"; echo "$REAL2" > "$S/real2.json"

# shellcheck disable=SC1090
. "$S/lib.sh"
# 注意：变量后紧跟全角括号必须写 ${var}，否则 bash 会把括号并进变量名（set -u 下报未定义）
echo "被测脚本: ${SCRIPT}（默认 WS_SLOTS=${WS_SLOTS}）"

echo; echo "【夹具自检】路径表达式与夹具文件必须先对上，否则后面的断言无意义"
seed
for f in "$W0/.next/server/app/x.rsc" "$W0/.next/types/routes.d.ts" "$W0/out/en.html" "$R0/node_modules/.pnpm/x/y.js" \
         "$R0/.turbo/blank" "$R0/e2e/playwright-report/index.html" "$R0/.git/HEAD" "$W0/src/app.tsx" "$W0/public/a.webp" \
         "$R0/.noda-manifest-state" "$W1/.next/server/app/y.rsc" "$W1/out/en.html" "ws-1/noda-apps/node_modules/.pnpm/z.js" \
         "ws-0@tmp/secretFiles/k"; do chk "存在 $f" "ex \"\$f\""; done
chk "不存在的路径判为不存在" 'gone "ws-0/nope"'

echo; echo "【场景 A】取模一致（WS_SLOTS=2）：#1787 在途→ws-1；ws-0 最新班次 #1786 FAILURE"
seed; api "$S/real.json"
chk "拉取 builds 缓存" 'fetch_jenkins_builds_cache'
chk "槽位 0 最新终态 = FAILURE"   '[ "$(jenkins_slot_latest_state 0)" = FAILURE ]'
chk "槽位 1 最新状态 = BUILDING"   '[ "$(jenkins_slot_latest_state 1)" = BUILDING ]'
O=$(DRY_RUN=1 clean_finished_build_products 2>&1)
chk "dry-run：在途 ws-1 被跳过"            'has "skip ws-1"'
chk "dry-run：ws-0 的 .next 列入清理"      'has "cleanup ws-0: $W0/.next"'
chk "dry-run：ws-0 的 out 列入清理"        'has "cleanup ws-0: $W0/out"'
chk "dry-run：什么都没删"                  'ex "$W0/out/en.html" && ex "$W0/.next/server/app/x.rsc"'
O=$(DRY_RUN="" clean_finished_build_products 2>&1)
chk "实跑：在途 ws-1 的 .next 保留"        'ex "$W1/.next/server/app/y.rsc"'
chk "实跑：在途 ws-1 的 out 保留"          'ex "$W1/out/en.html"'
chk "实跑：ws-0 的 .next 已清"             'gone "$W0/.next"'
chk "实跑：ws-0 的 out 已清"               'gone "$W0/out"'
chk "实跑：ws-0 的 e2e 报告已清"           'gone "$R0/e2e/playwright-report"'
chk "实跑：node_modules 不归本函数清"      'ex "$R0/node_modules/.pnpm/x/y.js"'
chk "实跑：ws-0@tmp 保留"                  'ex "ws-0@tmp/secretFiles/k"'
O=$(DRY_RUN="" clean_failed_slot_products 2>&1)
chk "failed 深清：ws-1 因班次在跑被跳过"   'has "ws-1" && has "在跑"'
chk "failed 深清：ws-0 的 node_modules 已清" 'gone "$R0/node_modules"'
chk "failed 深清：ws-0 的 .turbo 已清"     'gone "$R0/.turbo"'
chk "failed 深清：.git 保留"               'ex "$R0/.git/HEAD"'
chk "failed 深清：源码保留"                'ex "$W0/src/app.tsx"'
chk "failed 深清：public 保留"             'ex "$W0/public/a.webp"'
chk "failed 深清：.noda-* 台账保留"        'ex "$R0/.noda-manifest-state"'
chk "failed 深清：ws-1 的 node_modules 未动" 'ex "ws-1/noda-apps/node_modules/.pnpm/z.js"'
stop_api

echo; echo "【场景 A2】锁登记保护：失败槽位留有 6.5h 内的部署锁登记 → 不清"
echo "  （真实形态：\$WORKSPACE/.noda-locks-<班次号>，槽位根下的普通文件）"
seed; api "$S/real.json"
mk "$S/ws/ws-0/.noda-locks-1786"; touch -t "$(date -v-2H +%Y%m%d%H%M)" "$S/ws/ws-0/.noda-locks-1786"
chk "夹具：锁登记文件位于槽位根"        'ex "ws-0/.noda-locks-1786"'
fetch_jenkins_builds_cache
O=$(DRY_RUN="" clean_failed_slot_products 2>&1)
chk "输出注明锁登记活跃"                  'has "6.5h"'
chk "ws-0 的 node_modules 因锁保留"        'ex "$R0/node_modules/.pnpm/x/y.js"'
stop_api

echo; echo "【场景 A3】锁登记已超过 6.5h → 视为过期，失败槽位可清"
seed; api "$S/real.json"
mk "$S/ws/ws-0/.noda-locks-1786"; touch -t "$(date -v-8H +%Y%m%d%H%M)" "$S/ws/ws-0/.noda-locks-1786"
fetch_jenkins_builds_cache
O=$(DRY_RUN="" clean_failed_slot_products 2>&1)
chk "无「锁登记活跃」跳过行"              'hasnot "6.5h"'
chk "ws-0 的 node_modules 已清"           'gone "$R0/node_modules"'
chk "锁登记文件本身保留"                  'ex "ws-0/.noda-locks-1786"'
stop_api

echo; echo "【场景 B】取模不一致：守卫 WS_SLOTS=4，而 Jenkinsfile 实际按 2 分槽（#1787 在 ws-1）——靠双取模并集仍保护"
seed; WS_SLOTS=4; api "$S/real.json"
fetch_jenkins_builds_cache
chk "槽位 1 仍判为 BUILDING（并集含取模 2）" '[ "$(jenkins_slot_latest_state 1)" = BUILDING ]'
chk "槽位 0 仍取到 FAILURE（#1786）"         '[ "$(jenkins_slot_latest_state 0)" = FAILURE ]'
O=$(DRY_RUN=1 clean_finished_build_products 2>&1)
chk "完工清理仍跳过在途 ws-1"               'has "skip ws-1" && hasnot "cleanup ws-1"'
O=$(DRY_RUN="" clean_failed_slot_products 2>&1)
chk "failed 深清不把在途 ws-1 当失败槽位"     'has "在跑" && ex "$W1/out/en.html" && ex "ws-1/noda-apps/node_modules/.pnpm/z.js"'
WS_SLOTS=2; stop_api

echo; echo "【场景 B2】过渡期：Jenkinsfile 仍按 4 分槽（#1787 在 ws-3），守卫已是 WS_SLOTS=2——ws-3 同样受保护"
seed; api "$S/real.json"
W3="ws-3/noda-apps/nearby/web"
mk "$S/ws/$W3/out/en.html"; mk "$S/ws/ws-3/noda-apps/node_modules/.pnpm/q/z.js"; mk "$S/ws/ws-3/noda-apps/.git/HEAD"
find "$S/ws/ws-3" -type f -exec touch -t "$(date -v-2H +%Y%m%d%H%M)" {} +    # 过静默门，让状态门成为决定项
fetch_jenkins_builds_cache
chk "槽位 3 判为 BUILDING（并集含取模 4）"   '[ "$(jenkins_slot_latest_state 3)" = BUILDING ]'
O=$(DRY_RUN="" clean_finished_build_products 2>&1)
chk "完工清理跳过在途 ws-3"                  'has "skip ws-3" && ex "$W3/out/en.html"'
O=$(DRY_RUN="" clean_failed_slot_products 2>&1)
chk "failed 深清跳过在途 ws-3（状态门）"     'has "ws-3" && has "在跑" && ex "$W3/out/en.html" && ex "ws-3/noda-apps/node_modules/.pnpm/q/z.js"'
stop_api

echo; echo "【场景 C】builds 解析失败 → 整函数跳过"
seed; api "$S/bad.json"
O=$(DRY_RUN="" clean_finished_build_products 2>&1)
chk "输出 fail-closed"                    'has "fail-closed"'
chk "ws-0 的产物未被清"                   'ex "$W0/out/en.html" && ex "$W0/.next/server/app/x.rsc"'
stop_api

echo; echo "【场景 D】Jenkins 接口不可达 → 不清任何槽位"
seed
O=$(DRY_RUN="" clean_finished_build_products 2>&1)
chk "完工清理跳过"                        'has "fail-closed"'
chk "ws-0 的产物未被清"                   'ex "$W0/out/en.html" && ex "$W0/.next/server/app/x.rsc"'
O=$(DRY_RUN="" clean_failed_slot_products 2>&1)
chk "failed 深清跳过且未动 node_modules"  'has "fail-closed" && ex "$R0/node_modules/.pnpm/x/y.js"'

# ---- 溢出工作区 ws-N@K：主槽位被在途班次占用时，Jenkins 把后到的同奇偶班次
# ---- 落到 ws-N@2。一次性目录：所在槽位无在途班次才回收，@tmp 永不碰。
OV="ws-1@2/noda-apps/nearby/web/out/en.html"
mkov() {   # 造一个带产物的溢出工作区（及其 @tmp 密钥目录）
    mk "$S/ws/$OV"; mk "$S/ws/ws-1@2/noda-apps/.git/HEAD"
    mk "$S/ws/ws-1@2@tmp/secretFiles/k"; mk "$S/ws/ws-1@tmp/secretFiles/k"
}
chkno() { O=$(DRY_RUN="" clean_overflow_workspaces 2>&1); chk "$1" "$2"; }

echo; echo "【场景 E】溢出工作区 ws-1@2 且槽位 1 有在途班次（#1787）：整体保留，完工清理也不碰"
seed; api "$S/real.json"; mkov
chk "夹具：ws-1@2 有产物"                 'ex "$OV"'
fetch_jenkins_builds_cache
O=$(DRY_RUN="" clean_finished_build_products 2>&1)
chk "完工清理不把 ws-1@2 当槽位「1@2」处理" 'hasnot "cleanup ws-1@2"'
chk "溢出班次的 out 未被清（#1743 同类事故防线）" 'ex "$OV"'
chkno "溢出回收：因槽位 1 有在途班次而保留"  'has "保留 ws-1@2" && has "在途" && ex "$OV"'
stop_api

echo; echo "【场景 F】槽位 1 无在途班次（仅 #1786 在途 → 槽位 0）：回收 ws-1@2"
seed; api "$S/real2.json"; mkov
mk "$S/ws/ws-0@2/noda-apps/.git/HEAD"
fetch_jenkins_builds_cache
O=$(DRY_RUN=1 clean_overflow_workspaces 2>&1)
chk "dry-run 只列 ws-1@2"                 'has "将删除: $S/ws/ws-1@2" && hasnot "回收溢出工作区 ws-0@2"'
chk "dry-run 未删"                        'ex "$OV"'
O=$(DRY_RUN="" clean_overflow_workspaces 2>&1)
chk "ws-1@2 已回收"                       'gone "ws-1@2/noda-apps/.git/HEAD"'
chk "ws-1@2@tmp 密钥目录保留"             'ex "ws-1@2@tmp/secretFiles/k"'
chk "主槽位 ws-1@tmp 未动"                'ex "ws-1@tmp/secretFiles/k"'
chk "主槽位 ws-1 本身未动"                'ex "$W1/out/en.html"'
chk "ws-0@2 因槽位 0 在途而保留"          'has "保留 ws-0@2" && ex "ws-0@2/noda-apps/.git/HEAD"'
stop_api

echo; echo "【场景 G】溢出回收：builds 解析失败 → fail-closed"
seed; api "$S/bad.json"; mkov
chkno "输出 fail-closed"                  'has "fail-closed" && ex "$OV"'
stop_api

echo; echo "【场景 H】溢出回收：Jenkins 接口不可达 → fail-closed"
seed; mkov
chkno "输出 fail-closed"                  'has "fail-closed" && ex "$OV"'

echo; echo "【场景 I】没有溢出目录时静默返回（每小时恒跑，不刷日志）"
seed
chkno "无输出"                            '[ -z "$O" ]'

echo; printf '结果: %d 通过, %d 失败\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
