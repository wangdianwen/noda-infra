#!/bin/sh
# ============================================
# wiki-fetch-run.sh — 百科服务端取页班·r4s 宿主包装器（noda-apps#659，2026-12-16）
# ============================================
# 职责：给一次性取页容器套上 r4s 宿主班次的通用护栏（资源守卫 + 并发锁 +
# 限位 + 显式镜像 tag），crontab-r4s-host 每天 13:30 调用，行尾接 hb 心跳。
#
#   30 13 * * * /mnt/mmc1-4/System/Scripts/wiki-fetch-run.sh >> /var/log/noda-wiki-fetch.log 2>&1 \
#     && hb ok r4s:wiki-fetch '30 13 * * *' || hb fail r4s:wiki-fetch '30 13 * * *'
#
# 配置（/etc/noda/wiki-fetch.env，0600 root；仓库零密钥，同 ip-ban.env 惯例）：
#   WIKI_FETCH_TOKEN=…    # 必填；Doppler noda/prd 同名 secret（与服务端一致）
#   WIKI_FETCH_IMAGE=…    # 必填；显式 pin（如 wiki-fetch:c5391d2），升版=改这行
#   WIKI_FETCH_LIMIT=50   # 选填；单轮页数上限（容器内硬顶 100，#666 口径）
#   NODA_API_BASE=http://noda-api-prod:3014
#                         # 填内网地址：容器加 --network noda-network 直连自家后端
#                         # （公网路径会被前沿 CF bot 规则 403，见起班处注）
#
# 护栏口径（沿用 r4s 班次惯例：swap-debt-guard 的负载门 / immich-thumb-heal 的
# 内存门；守卫跳过=正常让路，exit 0，hb 记 ok）：
#   - 1min 负载 ≥ 4 → 跳过本轮（下轮 cron 再试）
#   - MemAvailable < 400MB → 跳过（r4s 3.8G 内存高压期不让 chromium 再添堵）
#   - 容器名 wiki-fetch-run 已存在（上一轮未结束）→ 跳过（名字即锁）
# 红线：--memory=700m 硬编码在本脚本，OOM 只杀取页容器，不连坐 prod。
# 队列为空时容器内只发一个队列 GET 即 0 退出（不启 chromium），成本可忽略。

set -u

ENV_FILE="/etc/noda/wiki-fetch.env"
CONTAINER_NAME="wiki-fetch-run"
# 内存限位（红线）：写死，不经 env 放开
MEM_LIMIT="700m"
LOAD_MAX="4"
MEM_MIN_KB="409600"   # 400MB

log() { echo "$(date '+%Y-%m-%dT%H:%M:%S%z') [wiki-fetch-run] $*"; }

# ---- 配置 ----
if [ ! -r "$ENV_FILE" ]; then
    log "配置缺失：$ENV_FILE 不可读——拒绝起容器"
    exit 2
fi
# shellcheck disable=SC1090
. "$ENV_FILE"
if [ -z "${WIKI_FETCH_TOKEN:-}" ] || [ -z "${WIKI_FETCH_IMAGE:-}" ]; then
    log "配置不完整：WIKI_FETCH_TOKEN / WIKI_FETCH_IMAGE 必填（$ENV_FILE）"
    exit 2
fi
LIMIT="${WIKI_FETCH_LIMIT:-50}"

# ---- 资源守卫 ----
LOAD1=$(cut -d' ' -f1 /proc/loadavg 2>/dev/null || echo 0)
AVAIL_KB=$(awk '/^MemAvailable:/ {print $2}' /proc/meminfo 2>/dev/null || echo 999999999)
if awk -v l="$LOAD1" -v m="$LOAD_MAX" 'BEGIN { exit (l >= m) ? 0 : 1 }'; then
    log "守卫跳过：load1=$LOAD1 ≥ $LOAD_MAX（本轮让路，下轮再试）"
    exit 0
fi
if [ "$AVAIL_KB" -lt "$MEM_MIN_KB" ]; then
    log "守卫跳过：MemAvailable=${AVAIL_KB}KB < ${MEM_MIN_KB}KB（本轮让路，下轮再试）"
    exit 0
fi

# ---- 并发锁（容器名即锁）----
if docker inspect "$CONTAINER_NAME" >/dev/null 2>&1; then
    log "守卫跳过：容器 $CONTAINER_NAME 已存在（上一轮未结束，本轮不叠加）"
    exit 0
fi

# ---- 起班 ----
# --network noda-network（与 --memory 一样属基建拓扑，写死不走配置）：API 调用走
# 内网直连 noda-api-prod:3014（env 里 NODA_API_BASE=http://noda-api-prod:3014）——
# 公网路径会被前沿 CF 的 bot 规则 403（urllib 默认 UA，2026-12-16 实测），服务端
# 组件调自家后端本就该走内网，不绕 CF。
log "起班：image=$WIKI_FETCH_IMAGE limit=$LIMIT mem=$MEM_LIMIT load1=$LOAD1 avail=${AVAIL_KB}KB"
docker run --rm \
    --name "$CONTAINER_NAME" \
    --memory "$MEM_LIMIT" \
    --network noda-network \
    --env-file "$ENV_FILE" \
    "$WIKI_FETCH_IMAGE" \
    --limit "$LIMIT"
rc=$?
log "收班：exit=$rc"
exit "$rc"
