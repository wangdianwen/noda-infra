#!/bin/bash
# ============================================
# nearby pool/ 回补守卫 + 活性探测 + 枚举 purge 行为测试（#784，2026-12-26）
# ============================================
# 背景：2026-12-25 P1 事故（noda-apps#784）——静态班蓝绿切换后 live 的
# images/nearby/pool 子树缺失 33 分钟无班内信号，CDN 把 404 按 7 天缓存放大。
# 三道新防线各自可测：
#   _static_pool_replant_guard  切换后数池、不足从 -old 锚 rename/cp 回补
#   pipeline_probe_nearby_pool  发版后池抽样 200 探测（缺失即红班）
#   _purge_nearby_pool_urls     pool 前缀级枚举清除（双主机三形态 URL）
#
# 本测试不碰真 r4s / 真 CF API / 真 CDN：remote_exec 在测试进程内 eval 回本机
# （沿用 test-deploy-lock.sh 模式，PROD_STATIC_ROOT 重定向到临时目录构造真
# mv/cp -aln 语义）；curl 桩按 URL 返回脚本化状态码（记录调用供断言）；mc/weed
# 命令桩只记录不执行（s3 路径断言调用形态）。可独立运行；全部通过退出 0。
#
# 用法: bash scripts/tests/test-pipeline-pool-guard.sh
# ============================================
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

PASS=0
FAIL=0
TMPDIR_TEST="$(mktemp -d /tmp/noda-pool-test.XXXXXX)"
cleanup() { rm -rf "$TMPDIR_TEST"; }
trap cleanup EXIT

# ---- 加载被测库（log + pipeline-stages 全量 source：函数间相互调用为真实路径）----
# SKIP_LOAD_SECRETS=1：Jenkinsfile cleanup 步同款旋钮——被测面是函数体，不引入
# Doppler 秘密装载依赖（Jenkins 班内由 withCredentials 环境先行满足）。
# shellcheck source=../lib/log.sh
source "${PROJECT_ROOT}/scripts/lib/log.sh"
# shellcheck source=../pipeline-stages.sh
SKIP_LOAD_SECRETS=1 source "${PROJECT_ROOT}/scripts/pipeline-stages.sh"

# ---- 桩：remote_exec eval 回本机（真 mkdir/mv/cp -aln/find 语义，BusyBox 等价）----
remote_exec() { ( eval "$1" ); }

# ---- 桩：curl——按 URL 特征回状态码并记录 ----
# ⚠️ 本测试 source pipeline-stages.sh（其行 2 set -euo pipefail）→ 全程 errexit
# 语境 = Jenkins 班内同语境（source 后函数在 -e 下执行）。测试体所有 grep 断言
# 必须落在 if 条件位或 || true 兜底，任何裸退出 1 都会静默杀掉整个测试（首版
# cdn_first=$(grep && grep -c) 判例：最终命令退出 1 → errexit → 只见 cleanup）。
CURL_LOG="${TMPDIR_TEST}/curl.log"
CURL_404_PATTERN="poison"   # 文件名含此串 → 404
curl() {
    local url="" want_code=0
    local args=("$@")
    local i
    for i in "${!args[@]}"; do
        case "${args[$i]}" in
            http://*|https://*) url="${args[$i]}" ;;
            -w) want_code=1 ;;
            -d)
                # -d @file：purge 请求体（JSON 单行）也进日志供 URL 断言——
                # 逗号后折行，让逐 URL grep -o 有锚点
                local j=$((i + 1))
                case "${args[$j]:-}" in
                    @*) sed 's/,"/\n"/g' "${args[$j]#@}" >>"$CURL_LOG" 2>/dev/null ;;
                esac
                ;;
        esac
    done
    printf '%s\n' "$url" >>"$CURL_LOG"
    local code=200
    case "$url" in
        *${CURL_404_PATTERN}*) code=404 ;;
        *api.cloudflare.com*)  code=200 ;;
        *unreachable*)         code="000" ;;
    esac
    [ "$want_code" = "1" ] && printf '%s' "$code"
    return 0
}

# ---- 桩：mc/weed shell——记录调用，计数回可控值 ----
MC_LOG="${TMPDIR_TEST}/mc.log"
MC_POOL_COUNT_DEFAULT=600
mc() {
    printf '%s\n' "$*" >>"$MC_LOG"
    case "$1" in
        alias) return 0 ;;
        ls)
            for _a in "$@"; do
                case "$_a" in
                    *pool-guard-count=*) echo "x"; return 0 ;;
                esac
            done
            local i=0
            while [ "$i" -lt "$MC_POOL_COUNT_DEFAULT" ]; do printf 'x\n'; i=$((i+1)); done
            ;;
    esac
    return 0
}
MC_POOL_COUNT_DEFAULT=520
MC_POOL_COUNT="$MC_POOL_COUNT_DEFAULT"
weed_stub_count() { printf '%s\n' "$MC_POOL_COUNT"; }

# _weed_fs_mv 桩：记录 + 成功
WEED_MV_LOG="${TMPDIR_TEST}/weed-mv.log"
_weed_fs_mv() { printf '%s %s\n' "$1" "$2" >>"$WEED_MV_LOG"; return 0; }
_rc() { return 0; }

ok()  { PASS=$((PASS + 1)); echo "  ✅ $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  ❌ $1"; }
assert_eq() { # $1 描述 $2 实际 $3 期望
    if [ "$2" = "$3" ]; then ok "$1（=$2）"; else bad "$1——实得 [$2] 期望 [$3]"; fi
}

echo "== Case 1: pool 清单枚举——本地冻结树副本优先 =="
export NODA_APPS_DIR="${TMPDIR_TEST}/apps"
mkdir -p "${NODA_APPS_DIR}/nearby/web/public/images/nearby/pool/og"
for i in $(seq 1 120); do : >"${NODA_APPS_DIR}/nearby/web/public/images/nearby/pool/food-scene-x-$i.svg"; done
: >"${NODA_APPS_DIR}/nearby/web/public/images/nearby/pool/scene-culture-auckland.svg"
: >"${NODA_APPS_DIR}/nearby/web/public/images/nearby/pool/og/scene-culture-auckland.png"
_list=$(_nearby_pool_file_list)
assert_eq "本地副本枚举条数（≥100 门）" "$(printf '%s\n' "$_list" | grep -c .)" "122"

echo "== Case 2: pool 清单枚举——本地残树转 r4s live 清单 =="
rm -rf "${NODA_APPS_DIR}/nearby/web/public/images/nearby/pool"
mkdir -p "${NODA_APPS_DIR}/nearby/web/public/images/nearby/pool"
: >"${NODA_APPS_DIR}/nearby/web/public/images/nearby/pool/only-one.svg"   # 1 文件 = 残树
PROD_STATIC_ROOT="${TMPDIR_TEST}/static"
mkdir -p "$PROD_STATIC_ROOT/sites/nearby/images/nearby/pool"
for i in $(seq 1 150); do : >"$PROD_STATIC_ROOT/sites/nearby/images/nearby/pool/scene-$i.svg"; done
_list=$(_nearby_pool_file_list)
assert_eq "回退 r4s live 清单条数" "$(printf '%s\n' "$_list" | grep -c .)" "150"

echo "== Case 3: pool 清单双缺 → 空清单不炸 =="
rm -rf "$PROD_STATIC_ROOT/sites/nearby/images/nearby/pool"
_list=$(_nearby_pool_file_list)
assert_eq "双缺返回空" "$(printf '%s' "$_list" | grep -c . || true)" "0"

echo "== Case 4: 枚举 purge——URL 三形态 + 30/批分块 + cdn 形态优先 =="
for i in $(seq 1 120); do : >"${NODA_APPS_DIR}/nearby/web/public/images/nearby/pool/food-scene-x-$i.svg"; done
: >"${NODA_APPS_DIR}/nearby/web/public/images/nearby/pool/scene-culture-auckland.svg"
mkdir -p "${NODA_APPS_DIR}/nearby/web/src/lib"
printf 'export const SCENE_ASSET_VERSION = 2;\n' >"${NODA_APPS_DIR}/nearby/web/src/lib/scene-asset.ts"
: >"$CURL_LOG"
CF_API_TOKEN="test-token" CF_ZONE_ID="test-zone" _purge_nearby_pool_urls
# 121 文件 × 3 形态 = 363 URL = 13 批（12×30 + 3）
_total=$(grep -c "api.cloudflare.com" "$CURL_LOG")
assert_eq "CF purge 请求批数（363 URL ÷ 30）" "$_total" "13"
if grep -q "https://cdn.noda.co.nz/sites/nearby/images/nearby/pool/food-scene-x-1.svg" "$CURL_LOG"; then
    ok "cdn 形态 URL 在列"
else
    bad "cdn 形态 URL 缺失"
fi
if grep -q "https://noda.co.nz/images/nearby/pool/scene-culture-auckland.svg?v=2" "$CURL_LOG"; then
    ok "apex ?v=2 形态在列（SCENE_ASSET_VERSION 源码读取）"
else
    bad "apex ?v=2 形态缺失"
fi
if grep -q "\"https://noda.co.nz/images/nearby/pool/food-scene-x-1.svg\"" "$CURL_LOG"; then
    ok "apex 裸地址形态在列"
else
    bad "apex 裸地址形态缺失"
fi

echo "== Case 5: pool 凭据缺失 → purge 跳过不炸 =="
rc=0; CF_API_TOKEN="" CF_ZONE_ID="" _purge_nearby_pool_urls || rc=1
assert_eq "凭据缺失退出码" "$rc" "0"

echo "== Case 6: replant 守卫 fs 路径——池在位直过 =="
mkdir -p "$PROD_STATIC_ROOT/sites/nearby/images/nearby/pool"
for i in $(seq 1 520); do : >"$PROD_STATIC_ROOT/sites/nearby/images/nearby/pool/f-$i.svg"; done
rc=0; _static_pool_replant_guard "nearby" "fs" || rc=1
assert_eq "池 520 ≥ 500 直过" "$rc" "0"

echo "== Case 7: replant 守卫 fs——整池缺失 + old 锚有池 → rename 回植 =="
mkdir -p "$PROD_STATIC_ROOT/sites/nearby-old/images/nearby/pool"
for i in $(seq 1 535); do : >"$PROD_STATIC_ROOT/sites/nearby-old/images/nearby/pool/old-$i.svg"; done
rm -rf "$PROD_STATIC_ROOT/sites/nearby/images"
rc=0; _static_pool_replant_guard "nearby" "fs" || rc=1
assert_eq "守卫退出码（回植成功）" "$rc" "0"
assert_eq "回植后 live 池文件数" "$(find "$PROD_STATIC_ROOT/sites/nearby/images/nearby/pool" -type f | wc -l | tr -d ' ')" "535"
[ -d "$PROD_STATIC_ROOT/sites/nearby-old/images/nearby/pool" ] && bad "old 锚池应已被 mv 走" || ok "old 锚池已 mv（rename 语义）"

echo "== Case 8: replant 守卫 fs——部分缺失 → cp -aln 补缺不覆盖 =="
mkdir -p "$PROD_STATIC_ROOT/sites/nearby-old/images/nearby/pool"
for i in $(seq 1 535); do : >"$PROD_STATIC_ROOT/sites/nearby-old/images/nearby/pool/old-$i.svg"; done
# live 池 20 个文件且其中一个内容「新鲜」（回补不得覆盖）
mkdir -p "$PROD_STATIC_ROOT/sites/nearby/images/nearby/pool"
for i in $(seq 1 20); do : >"$PROD_STATIC_ROOT/sites/nearby/images/nearby/pool/fresh-$i.svg"; done
echo "fresh-content" >"$PROD_STATIC_ROOT/sites/nearby/images/nearby/pool/fresh-1.svg"
rc=0; _static_pool_replant_guard "nearby" "fs" || rc=1
assert_eq "守卫退出码（补缺成功）" "$rc" "0"
assert_eq "补缺后 live 池 ≥ 500" \
    "$(find "$PROD_STATIC_ROOT/sites/nearby/images/nearby/pool" -type f | wc -l | tr -d ' ' | awk '{print ($1>=500)?1:0}')" "1"
assert_eq "新鲜产物未被覆盖" "$(cat "$PROD_STATIC_ROOT/sites/nearby/images/nearby/pool/fresh-1.svg")" "fresh-content"

echo "== Case 9: replant 守卫 fs——old 锚也无池 → 班内红 =="
rm -rf "$PROD_STATIC_ROOT/sites/nearby-old/images/nearby/pool"
rm -rf "$PROD_STATIC_ROOT/sites/nearby/images/nearby/pool"
mkdir -p "$PROD_STATIC_ROOT/sites/nearby/images/nearby/pool"
: >"$PROD_STATIC_ROOT/sites/nearby/images/nearby/pool/lonely.svg"
rc=0; _static_pool_replant_guard "nearby" "fs" || rc=1
assert_eq "双缺场景守卫返回 1（班内红）" "$rc" "1"

echo "== Case 10: replant 守卫——非 nearby 产品恒过 =="
rc=0; _static_pool_replant_guard "www" "fs" || rc=1
assert_eq "非冻结产品直过" "$rc" "0"

echo "== Case 11: replant 守卫 s3 路径——mc 计数充足直过（桩形态断言）=="
: >"$MC_LOG"
MC_POOL_COUNT_DEFAULT=530
mc() { printf '%s\n' "$*" >>"$MC_LOG"; local i=0; while [ "$i" -lt "$MC_POOL_COUNT_DEFAULT" ]; do printf 'x\n'; i=$((i+1)); done; return 0; }
rc=0; _static_pool_replant_guard "nearby" "s3" "http://ep" "ak" "sk" || rc=1
assert_eq "s3 池 530 ≥ 500 直过" "$rc" "0"
grep -q "ls --recursive pool-guard-nearby/noda-static/sites/nearby/images/nearby/pool/" "$MC_LOG" \
    && ok "s3 计数走 mc 平铺列举（#711/#712 口径）" || bad "s3 计数未走 mc"

echo "== Case 12: 活性探测——全 200 过 + 抽样量下限 =="
: >"$CURL_LOG"
mkdir -p "$PROD_STATIC_ROOT/sites/nearby/images/nearby/pool"
for i in $(seq 1 300); do : >"$PROD_STATIC_ROOT/sites/nearby/images/nearby/pool/p-$i.svg"; done
NODA_APPS_DIR="${TMPDIR_TEST}/apps2"
mkdir -p "${NODA_APPS_DIR}/nearby/web/public/images/nearby/pool"
rc=0; pipeline_probe_nearby_pool || rc=1
assert_eq "全 200 探测退出码" "$rc" "0"
_probes=$(grep -c "cdn.noda.co.nz/sites/nearby/images/nearby/pool/" "$CURL_LOG" || true)
[ "${_probes:-0}" -ge 12 ] && ok "探测样本 ≥12（实测 ${_probes} 次请求含重试）" || bad "探测样本不足（${_probes}）"

echo "== Case 13: 活性探测——清单残树直接红 =="
rm -rf "$PROD_STATIC_ROOT/sites/nearby/images/nearby/pool"
mkdir -p "$PROD_STATIC_ROOT/sites/nearby/images/nearby/pool"
: >"$PROD_STATIC_ROOT/sites/nearby/images/nearby/pool/few.svg"
rc=0; pipeline_probe_nearby_pool || rc=1
assert_eq "残树探测返回 1（缺失即红）" "$rc" "1"

echo "== Case 14: 活性探测——404 样本红班 =="
for i in $(seq 1 300); do : >"$PROD_STATIC_ROOT/sites/nearby/images/nearby/pool/p-$i.svg"; done
# 毒化 NR1（步长抽样的确定性首样本，few.svg 在 Case 13 建立且总排第一）
CURL_404_PATTERN="few.svg"
: >"$CURL_LOG"
rc=0; pipeline_probe_nearby_pool || rc=1
assert_eq "404 样本探测返回 1" "$rc" "1"
CURL_404_PATTERN="poison"

echo
echo "=========================================="
echo "通过 ${PASS} / 失败 ${FAIL}"
[ "$FAIL" -eq 0 ] || exit 1
exit 0
