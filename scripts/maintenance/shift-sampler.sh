#!/bin/bash
# ============================================
# shift-sampler.sh — 采样一个 noda-apps 班次全程的盘面与内存读数（只读）
# ============================================
# 用途（noda-infra#32 的 AC1 / AC4 取证）：
#   - 班次期间每 30s 记一行：Data 卷可用、swap 已用、VM 卷体积、fseventsd 常驻
#     内存、系统压缩内存、Jenkins 各阶段状态；
#   - Build 阶段一结束就对班次所在槽位量一次体积（.next/server、.next/cache、
#     .next、out）。措施 C 的线上实证要的就是这一刻的读数——班次结束后
#     post always 会把 .next 与 out 删掉，事后量不到。
# 只读：不删文件、不调 Jenkins 写接口、不发通知。du 只在 Build 阶段结束后跑一次。
#
# 用法：
#   shift-sampler.sh                等下一个班次开始，采样到它结束
#   shift-sampler.sh <班次号>       采样指定班次（已结束则只记一行现状后退出）
#   shift-sampler.sh <班次号> <输出文件>
# 输出默认 ~/Library/Logs/noda-shift-sample-<班次号>.log。
# 退出码：0=采样完成；3=等待超时没有班次开始。
# 环境变量：JENKINS_URL、NODA_GUARD_JENKINS_WS_ROOT、NODA_GUARD_WS_SLOTS（须与
#   Jenkinsfile 取模一致）、NODA_SAMPLER_INTERVAL（秒，默认 30）、
#   NODA_SAMPLER_MAX_WAIT_SEC（默认 24 小时）。
# ============================================

set -uo pipefail

JENKINS_URL="${JENKINS_URL:-http://localhost:8080}"
WS_ROOT="${NODA_GUARD_JENKINS_WS_ROOT:-${HOME}/.jenkins/noda-apps}"
WS_SLOTS="${NODA_GUARD_WS_SLOTS:-2}"
INTERVAL="${NODA_SAMPLER_INTERVAL:-30}"
MAX_WAIT="${NODA_SAMPLER_MAX_WAIT_SEC:-86400}"

BUILD="${1:-}"
OUT_FIXED="${2:-}"
OUT="$OUT_FIXED"
[ -n "$OUT" ] || OUT="${HOME}/Library/Logs/noda-shift-sample-${BUILD:-next}.log"

api() { curl -fsS --max-time 10 "$1" 2>/dev/null; }

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$OUT"; }

# 班次概况 → 制表符分隔的「状态<TAB>参数<TAB>阶段串」；阶段串形如
# Build:SUCCESS|Test:BUILDING|...。接口读不到时输出 API_ERR。
# 注意：这里用 python3 -c 而不是 here 文档——here 文档要先在临时目录建文件，盘满时
# 建不出来，命令根本不会执行（#1786 判例：盘满瞬间 describe 输出为空）。
DESCRIBE_PY='
import json, sys
try:
    b = json.loads(sys.argv[1]); w = json.loads(sys.argv[2])
except Exception:
    print("API_ERR"); sys.exit()
state = "BUILDING" if b.get("building") else (b.get("result") or "UNKNOWN")
params = " ".join("%s=%s" % (p["name"], p["value"])
                  for a in b.get("actions", []) for p in (a.get("parameters") or [])
                  if p.get("name") in ("PRODUCT", "LAYER", "DEPLOY_MODE"))
stages = "|".join("%s:%s" % (s["name"], s["status"]) for s in w.get("stages", [])
                  if not s["name"].startswith("Declarative"))
print("%s\t%s\t%s" % (state, params, stages))
'

describe()
{
    local b s out
    b=$(api "$JENKINS_URL/job/noda-apps/$1/api/json?tree=building,result,actions%5Bparameters%5Bname,value%5D%5D") || { echo API_ERR; return; }
    s=$(api "$JENKINS_URL/job/noda-apps/$1/wfapi/describe") || s='{}'
    out=$(python3 -c "$DESCRIBE_PY" "$b" "$s" 2>/dev/null) || { echo API_ERR; return; }
    [ -n "$out" ] || { echo API_ERR; return; }
    echo "$out"
}

stage_status()   # $1=阶段串 $2=阶段名 → stdout: 该阶段状态；没有该阶段则返回 1
{
    local IFS='|' st
    for st in $1; do
        case "$st" in "$2:"*) echo "${st#*:}"; return 0 ;; esac
    done
    return 1
}

# 班次实际所在的工作区：优先按锁登记文件定位——它由班次自己在 Build 开头创建
# （$WORKSPACE/.noda-locks-<班次号>），溢出目录 ws-N@K 也能找对；找不到再退回取模。
workspace_of()
{
    local d
    for d in "$WS_ROOT"/ws-*/; do
        [ -e "${d}.noda-locks-$1" ] && { echo "${d%/}"; return 0; }
    done
    echo "$WS_ROOT/ws-$(( $1 % WS_SLOTS ))"
}

measure_slot()   # $1=班次号：量槽位体积，结果追加到输出文件
{
    local ws web p kb
    ws=$(workspace_of "$1")
    [ -d "$ws" ] || { log "SLOT ${ws##*/} 不存在，跳过体积测量"; return 0; }
    kb=$(du -sk "$ws" 2>/dev/null | awk '{print $1}')
    log "SLOT ${ws##*/} 总计 $(( ${kb:-0} / 1024 ))MB"
    for web in "$ws"/noda-apps/*/web; do
        [ -d "$web" ] || continue
        for p in .next/server .next/cache .next out; do
            [ -e "$web/$p" ] || continue
            kb=$(du -sk "$web/$p" 2>/dev/null | awk '{print $1}')
            log "SLOT   ${web#"$ws"/noda-apps/}/$p = $(( ${kb:-0} / 1024 ))MB"
        done
    done
}

sample()   # $1=阶段串：记一行盘面与内存读数
{
    local avail swap vm pid rss pagesz compr
    avail=$(df -g /System/Volumes/Data 2>/dev/null | awk 'NR==2{print $4}')
    swap=$(sysctl -n vm.swapusage 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="used") print $(i+2)}' | tr -d 'M')
    vm=$(du -sg /System/Volumes/VM 2>/dev/null | awk '{print $1}')
    pid=$(pgrep -x fseventsd 2>/dev/null | head -1); rss=""
    [ -n "$pid" ] && rss=$(( $(ps -o rss= -p "$pid" 2>/dev/null | tr -d ' ') / 1024 ))   # ps 给 KB → MB
    pagesz=$(vm_stat 2>/dev/null | awk '/page size of/{print $8}')
    compr=$(vm_stat 2>/dev/null | awk -v ps="${pagesz:-16384}" '/Pages stored in compressor/{printf "%d", $5 * ps / 1048576}')
    log "avail=${avail:-?}G swapUsed=${swap:-?}M vmVol=${vm:-?}G fseventsd=${rss:-?}M compr=${compr:-?}M stages=$1"
}

# ---- 等下一个班次开始 ----
if [ -z "$BUILD" ]; then
    waited=0
    while :; do
        BUILD=$(api "$JENKINS_URL/job/noda-apps/api/json?tree=builds%5Bnumber,building%5D%7B0,10%7D" | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin); live = [b['number'] for b in d['builds'] if b['building']]
    if live: print(max(live))
except Exception:
    pass" 2>/dev/null)
        [ -n "$BUILD" ] && break
        if [ "$waited" -ge "$MAX_WAIT" ]; then
            log "等待 ${MAX_WAIT}s 内没有班次开始，退出"
            exit 3
        fi
        sleep "$INTERVAL"; waited=$(( waited + INTERVAL ))
    done
    [ -n "$OUT_FIXED" ] || OUT="${HOME}/Library/Logs/noda-shift-sample-${BUILD}.log"
fi

# ---- 采样 ----
# 同一班次可能被采样多次（日志是追加的）：记下本次运行的起始行，汇总只算本次的行，
# 否则会把上一次的读数混进来（#1786 的日志里出现过「最低 0G」来自上一轮）。
start_lines=0
[ -f "$OUT" ] && start_lines=$(wc -l < "$OUT" | tr -d ' ')
# 「读不到」= 空输出或 API_ERR。空输出绝不能当成「班次已结束」：#1786 盘满时
# describe 输出为空，被误判为结束，量了一次半截槽位就退出了（判例，2026-12-13）。
api_err() { [ -z "$1" ] || [ "$1" = API_ERR ]; }
MAX_API_ERR="${NODA_SAMPLER_MAX_API_ERR:-240}"   # 连续读不到的上限（240 次 × 30s = 2h）

info=""
tries=0
while api_err "$info"; do
    tries=$(( tries + 1 ))
    [ "$tries" -ge 10 ] && { log "班次 #${BUILD}：Jenkins 接口连续读不到，退出"; exit 1; }
    sleep "$INTERVAL"
    info=$(describe "$BUILD")
done
state="${info%%$'\t'*}"
rest="${info#*$'\t'}"; params="${rest%%$'\t'*}"; stages="${rest#*$'\t'}"
log "班次 #${BUILD} ${state} ${params}"
sample "$stages"
if [ "$state" != BUILDING ]; then
    log "班次 #${BUILD} 已结束，只记录现状"
    exit 0
fi

measured="" apierrs=0
while :; do
    if [ -z "$measured" ]; then
        bs=$(stage_status "$stages" Build || true)
        case "$bs" in
            SUCCESS|FAILURE|ABORTED) measure_slot "$BUILD"; measured=1 ;;
        esac
    fi
    sleep "$INTERVAL"
    info=$(describe "$BUILD")
    if api_err "$info"; then                   # 偶发读不到：等一个间隔再试，不计为结束
        apierrs=$(( apierrs + 1 ))
        [ "$apierrs" -ge "$MAX_API_ERR" ] && { log "Jenkins 接口连续 ${apierrs} 次读不到，放弃采样"; exit 4; }
        sleep "$INTERVAL"
        continue
    fi
    apierrs=0
    state="${info%%$'\t'*}"
    rest="${info#*$'\t'}"; stages="${rest#*$'\t'}"
    sample "$stages"
    [ "$state" != BUILDING ] && break
done
[ -n "$measured" ] || measure_slot "$BUILD"    # 等待期间 Build 阶段已过的情况
log "班次 #${BUILD} 结束: ${state}"

# ---- 汇总（只统计采样行）----
tail -n "+$(( start_lines + 1 ))" "$OUT" | awk '/ avail=/{ n++
    v=$3; sub(/avail=/,"",v); sub(/G/,"",v); v+=0
    if (n==1 || v<mn) mn=v; if (n==1 || v>mx) mx=v
    s=$4; sub(/swapUsed=/,"",s); sub(/M/,"",s); s+=0; if (s>sw) sw=s
    f=$6; sub(/fseventsd=/,"",f); sub(/M/,"",f); f+=0; if (f>fs) fs=f
  }
  END { if (n) printf "汇总: 采样 %d 行 | avail 最低 %dG 最高 %dG | swapUsed 峰值 %dM | fseventsd 常驻内存峰值 %dM\n", n, mn, mx, sw, fs }' | tee -a "$OUT"
exit 0
