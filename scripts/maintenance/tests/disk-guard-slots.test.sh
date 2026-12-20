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
#       @tmp 不动）、与主仓平级的泳道 noda-apps-wt-*（陈旧构建产物回收；空置泳道
#       回收及其四道安全门：在册 / 干净 / 已并入 / 无进程；--dry-run 不动手）、
#       「裸变量名紧跟非 ASCII 字符」静态扫描（bash 会把它读成未定义变量并中断）。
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
S="$(cd "$S" && pwd -P)"            # 物理路径：/tmp 是符号链接，git 登记的是真实路径
PORT="$(python3 -c "import socket; s=socket.socket(); s.bind(('127.0.0.1', 0)); print(s.getsockname()[1])")"
API_PID=""
stop_api() { [ -n "$API_PID" ] && kill "$API_PID" 2>/dev/null; wait "$API_PID" 2>/dev/null; API_PID=""; }
BUSY=""
trap 'stop_api; [ -z "$BUSY" ] || kill "$BUSY" 2>/dev/null; rm -rf "$S"' EXIT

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
PH="$S/home/Project"                # 泳道相关断言相对 ~/Project 的替身
exp()   { [ -e "$PH/$1" ]; }
gonep() { [ ! -e "$PH/$1" ]; }
G="git -c user.email=t@t -c user.name=t"

# 字段顺序贴近真实 Jenkins 响应
REAL='{"_class":"org.jenkinsci.plugins.workflow.job.WorkflowJob","builds":[{"_class":"org.jenkinsci.plugins.workflow.job.WorkflowRun","building":true,"number":1787},{"_class":"org.jenkinsci.plugins.workflow.job.WorkflowRun","building":false,"number":1786,"result":"FAILURE"},{"_class":"org.jenkinsci.plugins.workflow.job.WorkflowRun","building":false,"number":1785,"result":"FAILURE"},{"_class":"org.jenkinsci.plugins.workflow.job.WorkflowRun","building":false,"number":1784,"result":"SUCCESS"}]}'
BAD='{"_class":"x","builds":[{"_class":"y","building":true,"number":"oops","result":null}]}'
REAL2='{"_class":"org.jenkinsci.plugins.workflow.job.WorkflowJob","builds":[{"_class":"org.jenkinsci.plugins.workflow.job.WorkflowRun","building":true,"number":1786}]}'
echo "$REAL" > "$S/real.json"; echo "$BAD" > "$S/bad.json"; echo "$REAL2" > "$S/real2.json"

# shellcheck disable=SC1090
. "$S/lib.sh"

# pgrep 桩（2026-12-15）：溢出清扫的「进程引用」防线用 pgrep -f jenkins/noda-apps/
# <目录名> 判占用——真机上同名目录的孤儿进程（当天 ws-1@2 的 git-ssh 挂死进程）
# 会让该防线在测试里非确定命中，场景 F/I4 时过时不过。桩把 jenkins/noda-apps/
# 前缀模式一律判无匹配（隔离真机状态），其余模式转发真 pgrep（场景 K 泳道
# 进程引用用例依赖真 pgrep）。放在 . lib.sh 之后，避免被库内 PATH 重写覆盖
mkdir -p "$S/bin"
cat > "$S/bin/pgrep" <<'EOF'
#!/bin/bash
case "${*: -1}" in
    jenkins/noda-apps/*) exit 1 ;;
    *) exec /usr/bin/pgrep "$@" ;;
esac
EOF
chmod +x "$S/bin/pgrep"
export PATH="$S/bin:$PATH"
# 注意：变量后紧跟全角括号必须写 ${var}，否则 bash 会把括号并进变量名（set -u 下报未定义）
echo "被测脚本: ${SCRIPT}（默认 WS_SLOTS=${WS_SLOTS}）"

# bash 的坑（本文件与 disk-guard.sh 各踩过一次，2026-12-13）：变量名后紧跟全角字符时，
# bash 会把该字符并进变量名（$n（分支 → 读未定义的 n（分支），set -u 下整段中断；
# bash -n 查不出来）。这里静态扫描被测脚本，发现即判失败。
if grep -n -E '\$[A-Za-z_][A-Za-z0-9_]*[^ -~[:space:]]' "$SCRIPT" | grep -q .; then
    fail=$((fail+1))
    echo "  FAIL  被测脚本里有「裸变量名紧跟非 ASCII 字符」（会读成未定义变量并中断）:"
    grep -n -E '\$[A-Za-z_][A-Za-z0-9_]*[^ -~[:space:]]' "$SCRIPT" | cut -c1-150 | sed 's/^/        /'
else
    pass=$((pass+1)); echo "  PASS  被测脚本没有「裸变量名紧跟非 ASCII 字符」"
fi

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
    # 2026-12-15：夹具回拨到 2h 前——溢出清扫新增 mtime 宽限防线（15min 内有
    # 文件写入=疑似在途），mk 刚造的文件是新鲜的会被宽限咬住；场景 H/I 单独造
    # 新鲜写入来验证宽限，其余场景保持「陈旧→可回收」的既有语义
    find "$S/ws/ws-1@2" "$S/ws/ws-1@2@tmp" -type f -exec touch -t "$(date -v-2H +%Y%m%d%H%M)" {} +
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

echo; echo "【场景 I2】mtime 宽限：槽位无在途 + 目录树 15min 内有文件写入 → 保留（#1841 判例：tree= 塌缩与 pgrep 对 argv 无路径子进程全盲，写入活动是最后一道）"
seed; api "$S/real2.json"; mkov
mk "$S/ws/ws-1@2/noda-apps/node_modules/.cache/turbo/x"   # 新鲜写入 = 在途特征
O=$(DRY_RUN="" clean_overflow_workspaces 2>&1)
chk "ws-1@2 因目录树近期写入保留"          'has "保留 ws-1@2" && has "文件写入" && ex "$OV"'
chk "ws-1@2@tmp 密钥目录仍在"              'ex "ws-1@2@tmp/secretFiles/k"'
stop_api

echo; echo "【场景 I3】mtime 宽限：@tmp durable 日志新写入也保留（任一 sh 步骤期间持续追加）"
seed; api "$S/real2.json"; mkov
mk "$S/ws/ws-1@2@tmp/durable-9/jenkins-log.txt"
O=$(DRY_RUN="" clean_overflow_workspaces 2>&1)
chk "ws-1@2 因 @tmp 日志写入保留"          'has "保留 ws-1@2" && has "文件写入" && ex "$OV"'
stop_api

echo; echo "【场景 I4】宽限窗口外（夹具 2h 前）且槽位无在途 → 照常回收（宽限不误伤既有语义）"
seed; api "$S/real2.json"; mkov
O=$(DRY_RUN="" clean_overflow_workspaces 2>&1)
chk "ws-1@2 已回收"                        'gone "ws-1@2/noda-apps/.git/HEAD"'
stop_api

echo; echo "【场景 I5】needle：fetch 主查询为 tree=（2026-12-16 惰性桩回归修复）+ 塌缩防线 + 宽限防线在位"
chk "fetch 以 tree= 字段查询为主查询（桩响应无 building 字段，tree= 强制实体化）" 'grep -q "tree=builds\[number,building,result\]" "$SCRIPT"'
chk "含 max(number) 塌缩防线（12-15 误诊翻转：丢条目=在途槽失保护=#1841 通道）" 'grep -q "max_tree" "$SCRIPT" && grep -q "max_full" "$SCRIPT"'
chk "含 mtime 宽限防线（newermt）"          'grep -q "newermt" "$SCRIPT"'

echo; echo "【场景 J】与主仓平级的泳道 noda-apps-wt-*：泳道违规产物（.next/out）>1h 无活动即清（2026-12-20 收紧，原 12h；泳道禁建规则），新鲜的不动"
LJ="noda-apps-wt-999-x/nearby/web"
mk "$PH/$LJ/.next/server/app/a.rsc"; mk "$PH/$LJ/.next/types/routes.d.ts"; mk "$PH/$LJ/out/en.html"; mk "$PH/$LJ/src/app.tsx"
touch -t "$(date -v-13H +%Y%m%d%H%M)" "$PH/$LJ/.next/server/app/a.rsc" "$PH/$LJ/.next/types/routes.d.ts"
chk "夹具：.next 超过 12h、out 是新的" 'exp "'"$LJ"'/.next/server/app/a.rsc" && exp "'"$LJ"'/out/en.html"'
O=$(DRY_RUN=1 clean_dev_build_outputs 2>&1)
chk "dry-run：什么都没删"            'exp "'"$LJ"'/.next/server/app/a.rsc"'
O=$(DRY_RUN="" clean_dev_build_outputs 2>&1)
chk "超过 12h 的 .next 已清"          'gonep "'"$LJ"'/.next"'
chk "12h 内的 out 保留"               'exp "'"$LJ"'/out/en.html"'
chk "源码保留"                        'exp "'"$LJ"'/src/app.tsx"'

echo; echo "【场景 K】泳道清道夫覆盖 noda-apps-wt-*：判据不变，只回收已并入且干净、空置的泳道"
# 夹具：主仓 main，四个目录——已并入且空置 / 已并入但 2h 内有改动 / 未并入 / 没在 git 登记的普通目录。
# 泳道里的文件都要提交：未跟踪文件会让泳道被判为「有未提交改动」，测不到后面的判据。
R="$PH/noda-apps"
gc() { $G -C "${GCW:-$R}" "$@" || { fail=$((fail+1)); echo "  FAIL  git 夹具步骤失败: git $*"; }; }
$G init -q -b main "$R" || { fail=$((fail+1)); echo "  FAIL  git 夹具步骤失败: git init"; }   # init 前目录还不存在，不能走 -C
gc commit -q --allow-empty -m base
gc worktree add -q -b issue-merged "$PH/noda-apps-wt-990-merged"
mk "$PH/noda-apps-wt-990-merged/nearby/web/src/lane990.tsx"; GCW="$PH/noda-apps-wt-990-merged" gc add -A; GCW="$PH/noda-apps-wt-990-merged" gc commit -q -m lane990; unset GCW
gc merge -q --ff-only issue-merged
gc worktree add -q -b issue-fresh "$PH/noda-apps-wt-992-fresh"
mk "$PH/noda-apps-wt-992-fresh/nearby/web/src/lane992.tsx"; GCW="$PH/noda-apps-wt-992-fresh" gc add -A; GCW="$PH/noda-apps-wt-992-fresh" gc commit -q -m lane992; unset GCW
gc merge -q --ff-only issue-fresh
gc worktree add -q -b issue-busy "$PH/noda-apps-wt-994-busy"                    # 已并入、干净、空闲，但有进程在用
mk "$PH/noda-apps-wt-994-busy/nearby/web/src/lane994.tsx"; GCW="$PH/noda-apps-wt-994-busy" gc add -A; GCW="$PH/noda-apps-wt-994-busy" gc commit -q -m lane994; unset GCW
gc merge -q --ff-only issue-busy
gc worktree add -q -b issue-open "$PH/noda-apps-wt-991-open"
mk "$PH/noda-apps-wt-991-open/nearby/web/src/lane991.tsx"; GCW="$PH/noda-apps-wt-991-open" gc add -A; GCW="$PH/noda-apps-wt-991-open" gc commit -q -m wip; unset GCW
mkdir -p "$PH/noda-apps-wt-993-plain/nearby/web"; mk "$PH/noda-apps-wt-993-plain/nearby/web/src/a.tsx"
find "$PH/noda-apps-wt-990-merged" "$PH/noda-apps-wt-991-open" "$PH/noda-apps-wt-993-plain" "$PH/noda-apps-wt-994-busy" -type f -exec touch -t "$(date -v-3H +%Y%m%d%H%M)" {} +
# 起一个命令行里带该泳道路径的进程（守卫靠 pgrep -f 判活）
# 注意不能用 sh -c 'sleep 300' 路径：macOS 的 sh 会把自己直接替换成 sleep，路径参数就丢了
sh -c 'while :; do sleep 1; done' "$PH/noda-apps-wt-994-busy" & BUSY=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -f "$PH/noda-apps-wt-994-busy" >/dev/null && break; sleep 0.2; done
chk "夹具自检：990 已并入且干净"      '[ -z "$($G -C "$PH/noda-apps-wt-990-merged" status --porcelain)" ] && [ -z "$($G -C "$R" diff main...issue-merged --stat)" ]'
chk "夹具自检：992 已并入、干净、但文件是新的" '[ -z "$($G -C "$R" diff main...issue-fresh --stat)" ] && find "$PH/noda-apps-wt-992-fresh" -type f -mmin -120 -print -quit | grep -q .'
chk "夹具自检：991 领先 main"         '[ -n "$($G -C "$R" diff main...issue-open --stat)" ]'
chk "夹具自检：994 已并入、干净、且有进程引用" '[ -z "$($G -C "$R" diff main...issue-busy --stat)" ] && pgrep -f "$PH/noda-apps-wt-994-busy" >/dev/null'
chk "夹具自检：993 不是登记的 worktree" '! $G -C "$R" worktree list --porcelain | grep -qF noda-apps-wt-993-plain'
O=$(DRY_RUN=1 clean_lane_worktrees 2>&1)
[ -n "${DG_DEBUG:-}" ] && printf '%s\n' "$O"
chk "dry-run：什么都没删（--dry-run 曾真的移除泳道）" 'exp noda-apps-wt-990-merged/nearby/web/src/lane990.tsx && has "将移除已并入的空置泳道: noda-apps-wt-990-merged"'
O=$(DRY_RUN="" clean_lane_worktrees 2>&1)
chk "已并入、干净、空置的泳道被回收"   'gonep noda-apps-wt-990-merged && has "cleanup merged idle lane: noda-apps-wt-990-merged"'
chk "已并入但 2h 内有改动的泳道保留"   'exp noda-apps-wt-992-fresh/nearby/web/src/lane992.tsx && has "skip noda-apps-wt-992-fresh (source activity within 2h)"'
chk "未并入的泳道保留"                'exp noda-apps-wt-991-open/nearby/web/src/lane991.tsx && has "skip noda-apps-wt-991-open (branch ahead of main: unmerged content)"'
chk "已并入但有进程在用的泳道保留"      'exp noda-apps-wt-994-busy/nearby/web/src/lane994.tsx && has "skip noda-apps-wt-994-busy (process referencing it)"'
chk "没在 git 登记的同名目录保留"      'exp noda-apps-wt-993-plain/nearby/web/src/a.tsx && has "skip noda-apps-wt-993-plain (not a registered worktree)"'
chk "被回收泳道的分支仍留在仓库里"     '$G -C "$R" rev-parse --verify -q issue-merged >/dev/null'
kill "$BUSY" 2>/dev/null; wait "$BUSY" 2>/dev/null; BUSY=""

echo; echo "【场景 J2】泳道违规产物收紧（2026-12-20 判例）：1h~12h 之间的泳道 .next 也清（泳道禁建）；有进程引用的泳道不动；主检 12h 线不变"
# 判例：4 泳道违规全量构建（单泳道 12G，6 泳道 ~40G）把盘压到 10G——泳道产物不再享受 12h 宽限。
P1="$PH/noda-apps-wt-995-stale/nearby/web/.next"; P2="$PH/noda-apps-wt-996-proc/nearby/web/.next"; P3="$PH/noda-apps/nearby/web/.next"
mk "$P1/server/app/b.rsc"; mk "$P2/server/app/c.rsc"; mk "$P3/server/app/m.rsc"
touch -t "$(date -v-2H +%Y%m%d%H%M)" "$P1/server/app/b.rsc" "$P2/server/app/c.rsc" "$P3/server/app/m.rsc"
# 起一个命令行里带该泳道路径的进程（守卫靠 pgrep -f 判活；不能用 sh -c 'sleep' 形态，macOS sh 会 exec 掉丢路径）
sh -c 'while :; do sleep 1; done' "$PH/noda-apps-wt-996-proc" & BUSY=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do pgrep -f "$PH/noda-apps-wt-996-proc" >/dev/null && break; sleep 0.2; done
chk "夹具：三份 .next 都是 2h 前（1h 线外、12h 线内）" '! find "'"$P1"'" "'"$P2"'" "'"$P3"'" -type f -mmin -110 -print -quit 2>/dev/null | grep -q .'
chk "夹具：996 泳道有进程引用" 'pgrep -f "'"$PH/noda-apps-wt-996-proc"'" >/dev/null'
O=$(DRY_RUN="" clean_dev_build_outputs 2>&1)
[ -n "${DG_DEBUG:-}" ] && printf '%s\n' "$O"
chk "泳道 1h~12h 的 .next 已清（旧 12h 线会漏）"  'gonep noda-apps-wt-995-stale/nearby/web/.next'
chk "有进程引用的泳道产物保留"                    'exp noda-apps-wt-996-proc/nearby/web/.next/server/app/c.rsc && has "泳道有进程引用"'
chk "主检 2h 的 .next 保留（12h 线不变）"          'exp noda-apps/nearby/web/.next/server/app/m.rsc'
chk "泳道清理行注明违规产物与 1h 线"               'has "清理（泳道违规产物，>1h 无活动）"'
kill "$BUSY" 2>/dev/null; wait "$BUSY" 2>/dev/null; BUSY=""

# ---- Jenkins 家目录配额守卫（2026-12-15）：超限逐级回收，闲置克隆整体回检出 ----
# 夹具落在 $HOME/.jenkins（HOME 已指向 $S/home），配额用 QUOTA_MB=1（1MB）压触发，
# 克隆内塞 2MB payload 保证 used_kb 越限。OVERFLOW_WS_GRACE_MIN 压成 1440（1 天）
# 让「2h 前写入」的旧克隆不被溢出清扫的宽限误判……不——宽限阈值越小越严，这里
# 反过来：默认 15min > 夹具的 2h 陈旧度，宽限不影响旧克隆回收判定
qmk() { mkdir -p "$(dirname "$1")"; : > "$1"; }

echo; echo "【场景 L】配额达标（QUOTA_MB 巨大）：只报达标，不动任何目录"
api "$S/real2.json"
qmk "$S/home/.jenkins/noda-infra/ws-2/noda-apps/.git/HEAD"
O=$(NODA_GUARD_JENKINS_QUOTA_MB=9999 enforce_jenkins_quota 2>&1)
chk "报配额达标"                          'has "配额达标"'
chk "noda-infra 克隆未动"                 '[ -e "$S/home/.jenkins/noda-infra/ws-2/noda-apps/.git/HEAD" ]'
stop_api

echo; echo "【场景 M】超配额：闲置克隆（2h 陈旧）回收、新鲜克隆宽限保留、apps 槽位红线不动"
api "$S/real2.json"
rm -rf "$S/home/.jenkins"
qmk "$S/home/.jenkins/noda-infra/ws-2/noda-apps/.git/HEAD"          # 旧
qmk "$S/home/.jenkins/noda-infra/ws-3/noda-apps/.git/HEAD"          # 新鲜（宽限护）
qmk "$S/home/.jenkins/workspace/noda-doc-refresh/noda-apps/.git/HEAD"  # 旧
qmk "$S/home/.jenkins/noda-apps/ws-1/noda-apps/nearby/web/src/a.tsx"   # apps 槽位红线
dd if=/dev/zero of="$S/home/.jenkins/workspace/noda-doc-refresh/noda-apps/payload.bin" bs=1024 count=2048 2>/dev/null
find "$S/home/.jenkins/noda-infra/ws-2" "$S/home/.jenkins/workspace" "$S/home/.jenkins/noda-apps" \
     -type f -exec touch -t "$(date -v-2H +%Y%m%d%H%M)" {} +
O=$(NODA_GUARD_JENKINS_QUOTA_MB=1 enforce_jenkins_quota 2>&1)
chk "回收 noda-infra ws-2 旧克隆"         'has "配额回收闲置克隆 noda-infra/ws-2/noda-apps"'
chk "回收 doc-refresh 旧克隆"             'has "配额回收闲置克隆 workspace/noda-doc-refresh/noda-apps"'
chk "ws-3 新鲜克隆宽限保留"               'has "保留 noda-infra/ws-3/noda-apps" && has "文件写入"'
chk "noda-infra ws-2 克隆已删"            '[ ! -e "$S/home/.jenkins/noda-infra/ws-2/noda-apps" ]'
chk "doc-refresh 克隆已删"                '[ ! -e "$S/home/.jenkins/workspace/noda-doc-refresh/noda-apps" ]'
chk "ws-3 新鲜克隆仍在"                   '[ -e "$S/home/.jenkins/noda-infra/ws-3/noda-apps/.git/HEAD" ]'
chk "apps 槽位红线目录未动"               '[ -e "$S/home/.jenkins/noda-apps/ws-1/noda-apps/nearby/web/src/a.tsx" ]'
stop_api

echo; echo "【场景 N】超配额 + dry-run：只列将删，不动手"
api "$S/real2.json"
qmk "$S/home/.jenkins/noda-infra/ws-2/noda-apps/.git/HEAD"
dd if=/dev/zero of="$S/home/.jenkins/noda-infra/ws-2/noda-apps/payload.bin" bs=1024 count=2048 2>/dev/null
# payload 先建再统一回拨——宽限防线看 mtime，回拨后创建的文件会误触发「疑似在途」
find "$S/home/.jenkins/noda-infra/ws-2" -type f -exec touch -t "$(date -v-2H +%Y%m%d%H%M)" {} +
O=$(DRY_RUN=1 NODA_GUARD_JENKINS_QUOTA_MB=1 enforce_jenkins_quota 2>&1)
chk "dry-run 只列将删"                    'has "将删除: $S/home/.jenkins/noda-infra/ws-2/noda-apps"'
chk "dry-run 未删"                        '[ -e "$S/home/.jenkins/noda-infra/ws-2/noda-apps/.git/HEAD" ]'
stop_api

echo; printf '结果: %d 通过, %d 失败\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
