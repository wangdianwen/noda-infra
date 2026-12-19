#!/bin/bash
# ============================================
# static-content-gate.test.sh — 绿目录内容校验门（noda-infra#51）离线验证
# ============================================
# 判例回归：Jenkins noda-apps #2056——分片失败后 green 里旧内容硬链接照样占位
# 凑数，文件数对账（find|wc -l 两侧相等）照样过 → SUCCESS + 切换 → 部分页面
# 旧内容静默上线。#51 交付=对账门补内容级校验：切换前按 .noda-manifest 抽样
# sha256 核对 green 侧，抽中不一致/哈希失败即拒绝切换（fail-closed）。
# 覆盖面：
#   1. needle 守卫：函数定义 / prod fs + stg fs 接线 / 接线次序（内容门先于
#      快照轮转）/ env 旋钮与默认值 / images 冻结剔除
#   2. 正常样态（green == 清单）→ rc=0
#   3. 判例样态（green 一文件旧内容凑数，manifest 哈希不变）→ rc≠0 + 报错含
#      文件路径（ratio=100 全量，确定性命中）
#   4. 缺失样态（green 少一文件）→ rc≠0（目标侧哈希数 < 抽样数，fail-closed）
#   5. 抽样预算：40 文件树默认 ratio=3 → floor 32 生效（抽样 32/40）；
#      ratio=50 → 20/40（比例语义）；ratio=0 → 门关闭 rc=0（告警留痕）
#   6. images 冻结面（#742 同口径）：frozen 产品（nearby）清单含 images/ 行
#      也不入样（图片内容坏照过）；非 frozen 产品（admin）则照拦——对比断言
#   7. 空 manifest → fail-closed rc≠0
#   8. remote 模式：fake remote_exec 本地 eval 同路径命令（ssh 语义等价替身，
#      不碰网络/不碰 r4s）
# 做法：子 bash SKIP_LOAD_SECRETS=1 source pipeline-stages.sh（同
#       pipeline-stages-test.sh run_case 姿态），fixture 真文件 + 真 shasum，
#       manifest 生成排除两个元文件（与生产 _static_manifest 口径一致——元文件
#       不入清单）。断言助手 chk 沿用 disk-watermark.test.sh 风格。
# 依赖：bash、shasum（macOS 自带）。约 3 秒。
# 用法：bash scripts/maintenance/tests/static-content-gate.test.sh [pipeline-stages.sh 路径]
# ============================================

set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
PS="${1:-$HERE/../../pipeline-stages.sh}"
[ -f "$PS" ] || { echo "找不到 pipeline-stages.sh: $PS" >&2; exit 2; }
PS="$(cd "$(dirname "$PS")" && pwd)/$(basename "$PS")"

TMP="$(mktemp -d /tmp/noda51-gate.XXXXXX)"
TMP="$(cd "$TMP" && pwd -P)"
STDERR_LOG="$TMP/stderr.log"
: > "$STDERR_LOG"

pass=0; fail=0
# shellcheck disable=SC2016  # chk 断言串在 eval 期展开，单引号是本测试形态（同 disk-watermark.test.sh）
chk() { if eval "$2" >/dev/null 2>&1; then pass=$((pass+1)); echo "  PASS  $1"; else fail=$((fail+1)); echo "  FAIL  $1  〔$2〕"; fi; }
expect_eq() { if [ "$2" = "$3" ]; then pass=$((pass+1)); echo "  PASS  $1"; else fail=$((fail+1)); echo "  FAIL  $1  期望[$2] 实际[$3]"; fi; }
has()  { grep -q -- "$1" "$TMP/out.log" 2>/dev/null; }
hasF() { grep -qF -- "$1" "$TMP/out.log" 2>/dev/null; }
hasErr()  { grep -q -- "$1" "$STDERR_LOG" 2>/dev/null; }
# needle_pick_filter - pick 体含 images/ 剔除（固定串匹配，绕开 eval 转义）
needle_pick_filter()
{
    sed -n '/^_green_content_pick()/,/^}/p' "$PS" | grep -qF -- "grep -v '  \./images/'"
}

# run_case BODY... - 子 bash 中以生产姿态跑被测函数（先 source 再 override，
# 与 pipeline-stages-test.sh 同序；override 的 fake remote_exec 必须在 source
# 之后定义才能盖掉 remote-ops.sh 的 ssh 实现）
run_case()
{
    local body="$1"
    cat > "$TMP/case-body.sh" <<EOF
export SKIP_LOAD_SECRETS=1
source '${PS}'
${body}
EOF
    bash "$TMP/case-body.sh" > "$TMP/out.log" 2>>"$STDERR_LOG"
    : > "$TMP/out.log.bak"; cat "$TMP/out.log" > "$TMP/out.log.bak"
}

# mk_site 根 产品数-文件数 - 造 out/（N 文件 + 真 manifest，排除元文件）
# 与 green/（out 全拷）。输出 ROOT 路径回显首行。
mk_site()
{
    local root="$1" n="$2" i
    mkdir -p "$root/out" "$root/green"
    i=1
    while [ "$i" -le "$n" ]; do
        printf 'content-%03d\n' "$i" > "$root/out/page-$i.html"
        i=$((i + 1))
    done
    (cd "$root/out" && find . -type f ! -name '.noda-manifest' ! -name '.noda-artifact-hash' \
        -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256 | LC_ALL=C sort) > "$root/out/.noda-manifest"
    cp -R "$root/out/." "$root/green/"
}

echo "【预检】语法"
chk "bash -n pipeline-stages.sh" "bash -n '$PS'"

echo; echo "【Needle】定义与接线静态守卫"
chk "_green_content_verify 函数已定义" "grep -q '^_green_content_verify()' '$PS'"
chk "_green_content_pick 函数已定义" "grep -q '^_green_content_pick()' '$PS'"
chk "prod fs 已接线（remote 模式）" "grep -q '_green_content_verify \"\$product\" \"\$out_dir/.noda-manifest\" \"\$root/\$product-green\" remote' '$PS'"
chk "stg fs 已接线（local 模式）" "grep -q '_green_content_verify \"\$product\" \"\$out_dir/.noda-manifest\" \"\$root/\$product-green\" local' '$PS'"
chk "prod fs 内容门先于快照轮转（绝不带伤切换次序）" "[ \"\$(grep -n '_green_content_verify \"\$product\"' '$PS' | head -1 | cut -d: -f1)\" -lt \"\$(grep -n '_fs_snapshot_prod \"\$product\"' '$PS' | head -1 | cut -d: -f1)\" ]"
chk "stg fs 内容门先于快照轮转" "[ \"\$(grep -n '_green_content_verify \"\$product\"' '$PS' | tail -1 | cut -d: -f1)\" -lt \"\$(grep -n '_fs_snapshot_stg \"\$product\"' '$PS' | head -1 | cut -d: -f1)\" ]"
chk "env 旋钮 STATIC_CONTENT_VERIFY_RATIO 可配置（抽样比例）" "grep -q 'STATIC_CONTENT_VERIFY_RATIO' '$PS'"
chk "默认比例 3%（预算反推：400×25ms≈10s ≤ Deploy 300s 门切 20s）" "grep -q '_STATIC_CONTENT_GATE_RATIO_DEFAULT=3' '$PS'"
chk "floor 32 / cap 400 上下限存在" "grep -q '_STATIC_CONTENT_GATE_MIN=32' '$PS' && grep -q '_STATIC_CONTENT_GATE_MAX=400' '$PS'"
chk "images 冻结剔除（与 #742 守卫同口径）" "needle_pick_filter"
chk "fail-closed 语义留痕（不一致即不切换）" "sed -n '/^_green_content_verify()/,/^}/p' '$PS' | grep -q '不切换'"
chk "复用 _static_images_frozen 判定（不另立口径）" "sed -n '/^_green_content_pick()/,/^}/p' '$PS' | grep -q '_static_images_frozen'"
chk "传输层不动（#50 定稿面无回归：_rsync_changed_parallel 仍在）" "grep -q '^_rsync_changed_parallel()' '$PS'"
chk "对账门本体未动（文件数对账 3 次收敛语义保留）" "grep -q '绿目录对账失败（源 \$src_objs ≠ 目标' '$PS'"

echo; echo "【Case C1】正常样态：green == 清单 → rc=0"
ROOT="$TMP/c1"; mk_site "$ROOT" 5
run_case "
    if _green_content_verify nearby '$ROOT/out/.noda-manifest' '$ROOT/green' local; then
        echo rc=0
    else
        echo rc=1
    fi
"
expect_eq "全对 → rc=0" "rc=0" "$(tail -1 "$TMP/out.log")"
chk "通过留痕（抽样 5/5，sha256 全对）" 'hasF "抽样 5/5" && hasF "sha256 全对"'

echo; echo "【Case C2】判例样态：分片失败+旧内容凑数（green 一文件与清单不符）→ 拒绝切换"
ROOT="$TMP/c2"; mk_site "$ROOT" 5
printf 'stale-old-content\n' > "$ROOT/green/page-3.html"
: > "$STDERR_LOG"
run_case "
    export STATIC_CONTENT_VERIFY_RATIO=100
    if _green_content_verify nearby '$ROOT/out/.noda-manifest' '$ROOT/green' local; then
        echo rc=0
    else
        echo rc=1
    fi
"
expect_eq "旧内容凑数 → rc=1（fail-closed）" "rc=1" "$(tail -1 "$TMP/out.log")"
chk "报错明示哈希不符（#2056 判例形态）" 'hasErr "green 内容与清单哈希不符"'
chk "报错点名违和文件路径"               'hasErr "./page-3.html"'
chk "报错带修复指引（删 live manifest 触发全量收敛）" 'hasErr "触发下一班全量 rsync"'

echo; echo "【Case C3】缺失样态：green 少一文件 → rc≠0（目标侧哈希数 < 抽样数）"
ROOT="$TMP/c3"; mk_site "$ROOT" 5
rm "$ROOT/green/page-5.html"
: > "$STDERR_LOG"
run_case "
    export STATIC_CONTENT_VERIFY_RATIO=100
    if _green_content_verify nearby '$ROOT/out/.noda-manifest' '$ROOT/green' local; then
        echo rc=0
    else
        echo rc=1
    fi
"
expect_eq "缺文件 → rc=1（无法确认=拒绝切换）" "rc=1" "$(tail -1 "$TMP/out.log")"
chk "报错明示目标侧哈希数不足"           'hasErr "目标侧哈希 4 个 ≠ 抽样 5"'
chk "缺失清单点名 page-5"                'hasErr "./page-5.html"'

echo; echo "【Case C4】抽样预算：默认 ratio=3，40 文件树 → floor 32 生效（32/40）"
ROOT="$TMP/c4"; mk_site "$ROOT" 40
run_case "
    unset STATIC_CONTENT_VERIFY_RATIO
    _green_content_verify nearby '$ROOT/out/.noda-manifest' '$ROOT/green' local
"
chk "floor 32 命中（抽样 32/40）" 'hasF "抽样 32/40"'
chk "默认比例留痕 ratio 3%"       'hasF "ratio 3%"'

echo; echo "【Case C5】比例语义：ratio=50 → 40/80（80 文树 50% 过 floor）；ratio=0 → 门关闭放行"
ROOT="$TMP/c5"; mk_site "$ROOT" 80
run_case "
    export STATIC_CONTENT_VERIFY_RATIO=50
    _green_content_verify nearby '$ROOT/out/.noda-manifest' '$ROOT/green' local
    export STATIC_CONTENT_VERIFY_RATIO=0
    if _green_content_verify nearby '$ROOT/out/.noda-manifest' '$ROOT/green' local; then
        echo rc=0
    else
        echo rc=1
    fi
"
chk "ratio=50 → 抽样 40/80"        'hasF "抽样 40/80"'
expect_eq "ratio=0 → rc=0（门关闭）" "rc=0" "$(tail -1 "$TMP/out.log")"
chk "关闭留痕（不建议告警）"       'hasF "内容校验门已关闭"'

echo; echo "【Case C6】images 冻结面：frozen 不入样（图片坏照过）/ 非 frozen 照拦"
ROOT="$TMP/c6"; mk_site "$ROOT" 5
mkdir -p "$ROOT/out/images" "$ROOT/green/images"
printf 'img-v2\n' > "$ROOT/out/images/pic.jpg"
printf 'img-v2\n' > "$ROOT/green/images/pic.jpg"
printf 'IMGOLD\n' >> "$ROOT/green/images/pic.jpg"   # 绿侧图片内容被污染
(cd "$ROOT/out" && find ./images -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256 | LC_ALL=C sort) >> "$ROOT/out/.noda-manifest"
: > "$STDERR_LOG"
run_case "
    export STATIC_CONTENT_VERIFY_RATIO=100
    if _green_content_verify nearby '$ROOT/out/.noda-manifest' '$ROOT/green' local; then
        echo rc-nearby=0
    else
        echo rc-nearby=1
    fi
    if _green_content_verify admin '$ROOT/out/.noda-manifest' '$ROOT/green' local; then
        echo rc-admin=0
    else
        echo rc-admin=1
    fi
"
expect_eq "nearby（frozen）：images 不入样 → rc=0" "rc-nearby=0" "$(grep '^rc-nearby=' "$TMP/out.log")"
expect_eq "admin（非 frozen）：images 入样 → rc=1" "rc-admin=1" "$(grep '^rc-admin=' "$TMP/out.log")"

echo; echo "【Case C7】空 manifest → fail-closed"
ROOT="$TMP/c7"; mk_site "$ROOT" 3; : > "$ROOT/out/.noda-manifest"
: > "$STDERR_LOG"
run_case "
    if _green_content_verify nearby '$ROOT/out/.noda-manifest' '$ROOT/green' local; then
        echo rc=0
    else
        echo rc=1
    fi
"
expect_eq "空清单 → rc=1（无法建立契约=不切换）" "rc=1" "$(tail -1 "$TMP/out.log")"
chk "报错明示清单缺失/为空"                'hasErr "清单缺失/为空"'

echo; echo "【Case C8】remote 模式：fake remote_exec（ssh 等价替身）正常/坏内容双态"
ROOT="$TMP/c8"; mk_site "$ROOT" 5
: > "$STDERR_LOG"
run_case "
    remote_exec() { local cmd=\"\$1\"; shift; bash -c \"\$cmd\"; }
    export STATIC_CONTENT_VERIFY_RATIO=100
    if _green_content_verify nearby '$ROOT/out/.noda-manifest' '$ROOT/green' remote; then
        echo rc-a=0
    else
        echo rc-a=1
    fi
    printf 'tampered\n' > '$ROOT/green/page-2.html'
    if _green_content_verify nearby '$ROOT/out/.noda-manifest' '$ROOT/green' remote; then
        echo rc-b=0
    else
        echo rc-b=1
    fi
"
expect_eq "remote 正常 → rc=0"     "rc-a=0" "$(grep '^rc-a=' "$TMP/out.log")"
expect_eq "remote 坏内容 → rc=1"   "rc-b=1" "$(grep '^rc-b=' "$TMP/out.log")"
chk "remote 模式留痕（经 remote_exec 一趟）" 'hasF "内容校验门通过（remote）"'

echo
echo "结果: $pass 通过, $fail 失败"
rm -rf "$TMP"
[ "$fail" = 0 ]
