#!/bin/bash
# ============================================
# ws-deep-clean.test.sh — jenkins-ws-deep-clean.sh（#29 AC② 操作员深清入口）离线验证
# ============================================
# 覆盖面（与 disk-guard-slots.test.sh 互补，那个测 disk-guard 内部函数，本文件
# 测操作员包装脚本 + 2026-12-16 两项新防线）：
#   1. builds API 惰性桩回归（2026-12-16 判例：全量 api/json 只回桩、无
#      building/result）→ fetch 走 tree= 主查询；塌缩防线（tree 最新班次号
#      < 全量 = 丢条目 → fail-closed，#1841 通道封死）
#   2. 中断克隆恢复（tmp_pack 残留 + 无有效 HEAD → 整目录回收，下班次重克隆；
#      有效克隆即使有 tmp_pack 也只清临时件本身）
#   3. 包装脚本语义：默认 dry-run 不动手 / --apply 实跑 / 前后 df + 释放量 /
#      fail-closed 退出码 1 / SUCCESS 终态与在役槽位跳过 / 用法错误退出码 2
#
# 做法：临时目录造槽位夹具，起一个按路径分流的假 Jenkins（无 tree= → 回惰性
# 桩；带 tree= → 回完整字段），直接跑包装脚本并断言输出与文件系统结果。
# 不触碰真实 Jenkins 目录、不发 TG、不动 Docker。pgrep 桩隔离真机进程。
# 依赖：macOS（date -v）、bash、python3、curl、git。约 5 秒。
# 用法：bash scripts/maintenance/tests/ws-deep-clean.test.sh [jenkins-ws-deep-clean.sh 路径]
# ============================================

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
TOOL="${1:-$HERE/../jenkins-ws-deep-clean.sh}"
GUARD="$(cd "$HERE/.." && pwd)/disk-guard.sh"
[ -f "$TOOL" ] || { echo "找不到 jenkins-ws-deep-clean.sh: $TOOL" >&2; exit 2; }
[ -f "$GUARD" ] || { echo "找不到 disk-guard.sh: $GUARD" >&2; exit 2; }

S="$(mktemp -d /tmp/wsdcl.XXXXXX)"
S="$(cd "$S" && pwd -P)"
PORT="$(python3 -c "import socket; s=socket.socket(); s.bind(('127.0.0.1', 0)); print(s.getsockname()[1])")"
API_PID=""
stop_api() { [ -n "$API_PID" ] && kill "$API_PID" 2>/dev/null; wait "$API_PID" 2>/dev/null; API_PID=""; }
trap 'stop_api; rm -rf "$S"' EXIT

export HOME="$S/home"; mkdir -p "$HOME"
export JENKINS_URL="http://127.0.0.1:$PORT"
export NODA_GUARD_JENKINS_WS_ROOT="$S/ws"
export NODA_GUARD_JENKINS_ADMIN_ENV="$HOME/jenkins-admin.env"
printf 'JENKINS_ADMIN_USER=testuser\nJENKINS_ADMIN_PASSWORD=testpass\n' > "$HOME/jenkins-admin.env"

pass=0; fail=0
chk()  { if eval "$2" >/dev/null 2>&1; then pass=$((pass+1)); echo "  PASS  $1"; else fail=$((fail+1)); echo "  FAIL  $1  〔$2〕"; fi; }
ex()   { [ -e "$S/ws/$1" ]; }
gone() { [ ! -e "$S/ws/$1" ]; }
O=""
has()    { grep -q -- "$1" <<<"$O"; }
hasnot() { ! grep -q -- "$1" <<<"$O"; }

# ---- 夹具 ----
R0="ws-0/noda-apps"
R1="ws-1/noda-apps"
mk() { mkdir -p "$(dirname "$1")"; : > "$1"; }
big() { mkdir -p "$(dirname "$1")"; dd if=/dev/zero of="$1" bs=1024 count="$2" 2>/dev/null; }
# dead_clone_fix <ws>/noda-apps：.git 有 HEAD 引用但无对象（rev-parse 必败）+ tmp_pack 残留
dead_clone_fix() {
    local co="$1"
    mkdir -p "$co/.git/objects/pack" "$co/.git/refs/heads"
    printf 'ref: refs/heads/main\n' > "$co/.git/HEAD"
    big "$co/.git/objects/pack/tmp_pack_dead0" 2048
}
# alive_clone_fix <ws>/noda-apps：真 git 仓（HEAD 可解析）+ tmp_pack 残留
alive_clone_fix() {
    local co="$1"
    git -C "$co" init -q 2>/dev/null || { mkdir -p "$co"; git -C "$co" init -q; }
    git -C "$co" -c user.email=t@t -c user.name=t commit --allow-empty -q -m seed
    mkdir -p "$co/.git/objects/pack"
    big "$co/.git/objects/pack/tmp_pack_stale1" 1024
}
seed() {   # $1=ws-0 槽位最新终态 (FAILURE|ABORTED|SUCCESS) 前置：ws-0=失败/终态待清槽，ws-1=在役槽
    rm -rf "$S/ws"; local R="$S/ws"
    dead_clone_fix "$R/$R0"
    mk "$R/$R0/nearby/web/src/app.tsx"; mk "$R/$R0/nearby/web/public/a.webp"
    mk "$R/$R0/.noda-manifest-state"
    big "$R/$R0/node_modules/.pnpm/x/y.js" 3072
    mk "$R/$R0/.turbo/blank"
    big "$R/$R0/nearby/web/.next/server/app/x.rsc" 2048
    big "$R/$R0/nearby/web/out/en.html" 2048
    big "$R/$R0/e2e/playwright-report/index.html" 512
    mk "$R/ws-0@tmp/secretFiles/k"                      # @tmp 红线（隧道密钥位）
    mk "$R/ws-0/.noda-locks-1856"                       # ws 根台账（须保留）
    mk "$R/ws-0/.git/HEAD"                              # ws 根 infra 克隆（须保留）
    alive_clone_fix "$R/$R1"                            # ws-1：有效克隆 + node_modules
    big "$R/$R1/node_modules/.pnpm/z.js" 1024
    mk "$R/ws-1/noda-apps/nearby/web/src/app.tsx"
    mk "$R/ws-1@tmp/secretFiles/k"
    mk "$R/shared/static-stg/blob.bin"                  # shared/ 红线（#29：STG_STATIC_ROOT）
    mk "$R/shared/.backend-fs"                          # shared/ 红线（stg 后端标记，2026-12-16 判例）
    # 全部 mtime 回拨 2h：过「30min 内有文件活动」静默门；锁登记单独回拨 7h
    # （>6.5h 锁新鲜度门——2h 的锁会被判定「班次或停审批门」而整槽跳过）
    find "$R" -type f -exec touch -t "$(date -v-2H +%Y%m%d%H%M)" {} + 2>/dev/null
    touch -t "$(date -v-7H +%Y%m%d%H%M)" "$R/ws-0/.noda-locks-1856"
}
# 按路径分流的假 Jenkins：无 tree= → 惰性桩（2026-12-16 生产形态）；带 tree= → 完整字段
start_api() {   # $1=stub文件 $2=tree文件
    python3 - "$PORT" "$1" "$2" <<'PY' &
import http.server, sys
port, stub_path, tree_path = int(sys.argv[1]), sys.argv[2], sys.argv[3]
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        path = 'tree=' if 'tree=' in self.path else 'stub'
        body = open(tree_path if path == 'tree=' else stub_path, 'rb').read()
        self.send_response(200); self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body))); self.end_headers(); self.wfile.write(body)
    def log_message(self, *a): pass
http.server.HTTPServer(('127.0.0.1', port), H).serve_forever()
PY
    API_PID=$!
    for _ in 1 2 3 4 5 6 7 8 9 10; do curl -s -o /dev/null -m 1 "$JENKINS_URL/ping" && return 0; sleep 0.3; done
    echo "  !! 假接口未就绪"; return 1
}

# 场景班次表（WS_SLOTS=2）：1857 奇数=槽1、1856/1854 偶数=槽0
STUB='{"_class":"hudson.model.FreeStyleProject","builds":[{"_class":"hudson.model.Run","number":1857,"url":"u/1857/"},{"_class":"hudson.model.Run","number":1856,"url":"u/1856/"},{"_class":"hudson.model.Run","number":1854,"url":"u/1854/"}]}'
TREE_FAILURE='{"builds":[{"building":true,"number":1857,"result":null},{"building":false,"number":1856,"result":"FAILURE"},{"building":false,"number":1854,"result":"SUCCESS"}]}'
TREE_SUCCESS='{"builds":[{"building":true,"number":1857,"result":null},{"building":false,"number":1856,"result":"SUCCESS"}]}'
TREE_COLLAPSED='{"builds":[{"building":false,"number":1854,"result":"SUCCESS"}]}'   # 丢了 #1856/#1857（塌缩）

# pgrep 桩：jenkins/noda-apps/* 一律无匹配（隔离真机 #1854 在途进程），其余转发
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

echo "【预检】语法与 POSIX 解析"
chk "bash -n disk-guard.sh"        "bash -n '$GUARD'"
chk "bash -n jenkins-ws-deep-clean.sh" "bash -n '$TOOL'"
chk "sh -n jenkins-ws-deep-clean.sh（launchd/POSIX 口径）" "sh -n '$TOOL'"

echo; echo "【场景 A】默认 dry-run：失败槽位只评估不动手"
seed
printf '%s' "$STUB" > "$S/stub.json"; printf '%s' "$TREE_FAILURE" > "$S/tree_failure.json"
start_api "$S/stub.json" "$S/tree_failure.json"
O=$(bash "$TOOL" 2>&1); rc=$?
chk "退出码 0"                       '[ "$rc" = 0 ]'
chk "输出 DRY-RUN 模式标记"           'has "DRY-RUN"'
chk "输出 dry-run 将删行"             'has "将删除"'
chk "输出预计释放量"                  'has "预计释放约"'
chk "清前 df 行在"                    'has "清前可用"'
chk "ws-0 失败槽位被识别（终态 FAILURE）" 'has "槽位终态 FAILURE"'
chk "什么都没删（node_modules 在）"    'ex "$R0/node_modules/.pnpm/x/y.js"'
chk "什么都没删（tmp_pack 在）"        'ex "$R0/.git/objects/pack/tmp_pack_dead0"'
chk "什么都没删（.next 在）"           'ex "$R0/nearby/web/.next/server/app/x.rsc"'
stop_api

echo; echo "【场景 B】--apply：中断克隆整目录回收、在役槽位跳过、台账红线保留"
seed
start_api "$S/stub.json" "$S/tree_failure.json"
O=$(bash "$TOOL" --apply 2>&1); rc=$?
chk "退出码 0"                        '[ "$rc" = 0 ]'
chk "输出 APPLY 模式标记"              'has "APPLY"'
chk "无 dry-run 标记"                 'hasnot "[dry-run]"'
chk "ws-0 检出整目录已回收（中断克隆：tmp_pack+无有效 HEAD）" 'gone "$R0"'
chk "释放量汇总 > 0"                   'has "释放约" && ! has "释放约 0MB"'
chk "清后 df 行在"                     'has "→ 清后"'
chk "ws 根台账保留（.noda-locks）"      'ex "ws-0/.noda-locks-1856"'
chk "ws 根 infra 克隆保留"             'ex "ws-0/.git/HEAD"'
chk "ws-0@tmp 密钥红线保留"             'ex "ws-0@tmp/secretFiles/k"'
chk "ws-1 在役（BUILDING）未动：克隆在"  'ex "$R1/.git/HEAD"'
chk "ws-1 在役未动：node_modules 在"    'ex "$R1/node_modules/.pnpm/z.js"'
chk "ws-1 跳过行注明在跑"               'has "ws-1" && has "在跑"'
chk "shared/ 红线不动（STG 静态根）"      'ex "shared/static-stg/blob.bin" && ex "shared/.backend-fs"'
stop_api

echo; echo "【场景 C】--apply：有效克隆 + tmp_pack → 只清临时件与产物，克隆与源码保留"
seed; rm -rf "$S/ws/$R0"; alive_clone_fix "$S/ws/$R0"
mk "$S/ws/$R0/nearby/web/src/app.tsx"
big "$S/ws/$R0/node_modules/.pnpm/x/y.js" 2048
big "$S/ws/$R0/nearby/web/out/en.html" 2048
find "$S/ws" -type f -exec touch -t "$(date -v-2H +%Y%m%d%H%M)" {} + 2>/dev/null
# 全量 touch 会把锁登记一并刷新，重设 7h（>6.5h 锁门）
touch -t "$(date -v-7H +%Y%m%d%H%M)" "$S/ws/ws-0/.noda-locks-1856"
start_api "$S/stub.json" "$S/tree_failure.json"
O=$(bash "$TOOL" --apply 2>&1); rc=$?
chk "退出码 0"                        '[ "$rc" = 0 ]'
chk "tmp_pack 已清（git 中断拉取残留）"  'gone "$R0/.git/objects/pack/tmp_pack_stale1"'
chk "有效克隆本体保留（HEAD 可解析）"     "git -C '$S/ws/$R0' rev-parse --verify -q HEAD >/dev/null"
chk "源码保留"                          'ex "$R0/nearby/web/src/app.tsx"'
chk "node_modules 已清"                 'gone "$R0/node_modules"'
chk "out 已清"                          'gone "$R0/nearby/web/out/en.html"'
stop_api

echo; echo "【场景 D】--apply：槽位最新终态 SUCCESS → 非失败终态不清"
seed
start_api "$S/stub.json" "$S/tree_success.json"; printf '%s' "$TREE_SUCCESS" > "$S/tree_success.json"
O=$(bash "$TOOL" --apply 2>&1); rc=$?
chk "退出码 0"                        '[ "$rc" = 0 ]'
chk "ws-0 注明非失败终态跳过"            'has "非失败终态不清"'
chk "ws-0 检出未动"                     'ex "$R0/.git/objects/pack/tmp_pack_dead0"'
stop_api

echo; echo "【场景 E】Jenkins 接口不可达 → fail-closed 退出码 1"
seed
O=$(bash "$TOOL" --apply 2>&1); rc=$?
chk "退出码 1（fail-closed）"           '[ "$rc" = 1 ]'
chk "输出 fail-closed 说明"             'has "fail-closed"'
chk "未动任何文件"                       'ex "$R0/node_modules/.pnpm/x/y.js"'

echo; echo "【场景 F】塌缩防线：tree 丢最新在役班次（max<全量）→ fail-closed"
seed
start_api "$S/stub.json" "$S/tree_collapsed.json"; printf '%s' "$TREE_COLLAPSED" > "$S/tree_collapsed.json"
O=$(bash "$TOOL" --apply 2>&1); rc=$?
chk "退出码 1（fail-closed）"           '[ "$rc" = 1 ]'
chk "输出塌缩异常说明"                    'has "查询异常"'
chk "在役班次所在槽位产物未被误清（#1841 通道封死）" 'ex "$R1/node_modules/.pnpm/z.js" && ex "$R0/.git/objects/pack/tmp_pack_dead0"'
chk "shared/ 红线不动（fail-closed 轮同样不碰）"      'ex "shared/static-stg/blob.bin" && ex "shared/.backend-fs"'
stop_api

echo; echo "【场景 H】shared 红线守卫①：ws-N 目录名合法但实体 symlink→shared → 终态门之前物理层拒绝"
seed
mk "$S/ws/shared/static-stg/extra.bin"          # symlink 目标里的在役数据
ln -s "$S/ws/shared" "$S/ws/ws-6"
start_api "$S/stub.json" "$S/tree_failure.json"
O=$(bash "$TOOL" --apply 2>&1); rc=$?
chk "退出码 0（拒绝是跳过不是失败）"        '[ "$rc" = 0 ]'
chk "输出 ws-6 shared 守卫拒绝行"           'has "ws-6" && has "shared 红线守卫"'
chk "shared 实体数据未动"                    'ex "shared/static-stg/blob.bin" && ex "shared/static-stg/extra.bin" && ex "shared/.backend-fs"'
chk "ws-6 symlink 本体保留（未整目录误删）"  '[ -L "$S/ws/ws-6" ]'
stop_api

echo; echo "【场景 I】shared 红线守卫②：清单项 symlink→shared（字符串干净实体在 shared）→ do_rm 层拦截"
seed; rm -rf "$S/ws/$R0"; alive_clone_fix "$S/ws/$R0"
mk "$S/ws/$R0/nearby/web/src/app.tsx"
mkdir -p "$S/ws/shared/nm-real"
big "$S/ws/shared/nm-real/blob.js" 2048
ln -s "$S/ws/shared/nm-real" "$S/ws/$R0/node_modules"
find "$S/ws" -type f -exec touch -t "$(date -v-2H +%Y%m%d%H%M)" {} + 2>/dev/null
touch -t "$(date -v-7H +%Y%m%d%H%M)" "$S/ws/ws-0/.noda-locks-1856"
start_api "$S/stub.json" "$S/tree_failure.json"
O=$(bash "$TOOL" --apply 2>&1); rc=$?
chk "退出码 0"                              '[ "$rc" = 0 ]'
chk "输出守卫拦截行（拒绝删除 node_modules）" 'has "shared 红线守卫拦截" && has "node_modules"'
chk "shared 内实体数据未动"                   'ex "shared/nm-real/blob.js"'
chk "node_modules symlink 保留"               '[ -L "$S/ws/$R0/node_modules" ]'
chk "tmp_pack 照常回收（守卫不拦干净路径）"     'gone "$R0/.git/objects/pack/tmp_pack_stale1"'
chk "释放量只计放行项（被拒 node_modules 不计入）" 'has "释放约 1MB"'
stop_api

echo; echo "【场景 G】用法"
O=$(bash "$TOOL" --help 2>&1); rc=$?
chk "--help 退出码 0"                   '[ "$rc" = 0 ]'
chk "--help 输出用法"                    'has "--apply"'
O=$(bash "$TOOL" --bogus 2>&1); rc=$?
chk "未知参数退出码 2"                   '[ "$rc" = 2 ]'

echo
echo "结果: $pass 通过, $fail 失败"
[ "$fail" = 0 ]
