#!/bin/bash
set -euo pipefail

# ============================================
# Jenkins Pipeline 阶段函数库
# ============================================
# 功能：封装 Jenkinsfile Pipeline 所需的 bash 函数
# 用途：Jenkinsfile 通过 source 加载此文件，调用 pipeline_* 函数
# 依赖：scripts/lib/log.sh, scripts/lib/health.sh, scripts/lib/secrets.sh
# ============================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

source "$PROJECT_ROOT/scripts/lib/log.sh"
source "$PROJECT_ROOT/scripts/lib/remote-ops.sh"
source "$PROJECT_ROOT/scripts/lib/health.sh"
source "$PROJECT_ROOT/scripts/lib/secrets.sh"
source "$PROJECT_ROOT/scripts/lib/deploy-check.sh"
source "$PROJECT_ROOT/scripts/lib/image-cleanup.sh"
source "$PROJECT_ROOT/scripts/lib/cleanup.sh"

# 加载密钥（Doppler 双模式，per D-03/D-04/D-10）
# SKIP_LOAD_SECRETS=1 时跳过（调用者自行注入 secrets，如 preprod 部署用 CLI eval prd_pre）
[ "${SKIP_LOAD_SECRETS:-0}" = "1" ] || load_secrets

# ============================================
# 常量
# ============================================
HEALTH_CHECK_MAX_RETRIES="${HEALTH_CHECK_MAX_RETRIES:-30}"
HEALTH_CHECK_INTERVAL="${HEALTH_CHECK_INTERVAL:-4}"
# static 容器 nginx 启动宽限（2026-11-27 #1616 判例）：新构建 nginx 在 0.25 CPU
# cap + r4s 基线负载下绑定监听实测 ~120s（大 map 集解析），旧 120s 健康门临界
# 失败→蓝绿回滚。start-period 须盖过启动期（期间探活不计 retries），蓝绿
# 等待窗须盖过 start-period。（2026-12-19：--cpus 0.25→2 后 nginx -t 实测
# 23s，启动解析同量级提速，宽限/健康门保留作防御纵深。）
STATIC_HEALTH_START_PERIOD="${STATIC_HEALTH_START_PERIOD:-240}"
STATIC_HEALTH_WAIT="${STATIC_HEALTH_WAIT:-420}"
# 探针窗 10×3s=30s：#76 www 实证——对账补传 mirror 刚灌完 ~300MB 写，seaweedfs
# 短暂 502，旧窗 5×2s=10s 全落在恢复期内 → 部署成功却 FAILED（假阴性）
E2E_MAX_RETRIES="${E2E_MAX_RETRIES:-10}"
E2E_INTERVAL="${E2E_INTERVAL:-3}"
BACKUP_HOST_DIR="${BACKUP_HOST_DIR:-$PROJECT_ROOT/docker/volumes/backup}"
# 26h 匹配每日 03:00 NZST 备份节奏；12h 会让下午部署必然误报"备份过期"
#（2026-09-13 #42 preflight 实证——备份实际每日产出，阈值误报）
BACKUP_MAX_AGE_HOURS="${BACKUP_MAX_AGE_HOURS:-26}"
IMAGE_RETENTION_DAYS="${IMAGE_RETENTION_DAYS:-7}"

# 部署目标配置（per D-04）
DEPLOY_TARGET="${DEPLOY_TARGET:-r4s}"  # r4s 或 local（默认 r4s）
R4S_HOST="${R4S_HOST:-root@192.168.100.1}"  # r4s 主机
R4S_GIT_BRANCH="${R4S_GIT_BRANCH:-main}"   # r4s 同步分支

# 固定容器名 / 网络 / 反代容器
NETWORK_NAME="noda-network"
# 反代容器（三容器拆分 2026-09）：noda-static-prod 合并原 noda-infra-nginx 角色
# 迁移期兼容：noda-static-prod 不在运行时自动回退旧 noda-infra-nginx（见 _resolve_nginx_container*）
NGINX_CONTAINER="noda-static-prod"
NGINX_CONTAINER_LEGACY="noda-infra-nginx"
# prod 双容器（2026-09 三容器拆分 → S5 2026-09-12 frontend Node 容器退役，剩 api + static；
# 旧单容器名保留为 legacy 停旧/回滚引用）
PROD_API_CONTAINER="noda-api-prod"
PROD_STATIC_CONTAINER="noda-static-prod"
# 2026-09-13 cronjob 集中收口：产品定时 job 守护进程（与 api 同镜像不同 entrypoint，
# LAYER=api 时随 api 一起部署/回滚；见 _start_prod_jobs）
PROD_JOBS_CONTAINER="noda-jobs-prod"
PROD_CONTAINER="noda-apps-prod"  # legacy 单容器（全部新容器 healthy 后由停旧逻辑处理）

# ============================================
# 辅助函数（从 manage-containers.sh 内联）
# ============================================

# is_container_running - 检查容器是否在运行
# 参数：$1 = 容器名
# 返回：true 或 false（通过 echo 输出）
is_container_running()
{
    local name="$1"
    local running
    running=$(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null || echo "false")
    echo "$running"
}

# get_host_snippets_dir - 获取 nginx snippets 目录在宿主机上的实际路径
get_host_snippets_dir()
{
    local host_path
    local nginx_name
    nginx_name=$(_resolve_nginx_container)
    host_path=$(docker inspect "$nginx_name" --format '{{range .Mounts}}{{if eq .Destination "/etc/nginx/snippets"}}{{.Source}}{{end}}{{end}}' 2>/dev/null || true)
    if [ -n "$host_path" ] && [ -d "$host_path" ]; then
        echo "$host_path"
        return
    fi
    echo "$PROJECT_ROOT/config/nginx/snippets"
}

# _resolve_nginx_container - 解析反代容器名（本地模式）
# 三容器拆分后优先 noda-static-prod；迁移期回退旧 noda-infra-nginx
_resolve_nginx_container()
{
    local name
    for name in "$NGINX_CONTAINER" "$NGINX_CONTAINER_LEGACY"; do
        if [ "$(is_container_running "$name")" = "true" ]; then
            echo "$name"
            return 0
        fi
    done
    echo "$NGINX_CONTAINER"
}

# _resolve_nginx_container_remote - 解析反代容器名（r4s 远程模式）
_resolve_nginx_container_remote()
{
    local name
    for name in "$NGINX_CONTAINER" "$NGINX_CONTAINER_LEGACY"; do
        if [ "$(remote_exec "docker inspect -f '{{.State.Running}}' $name 2>/dev/null || echo false")" = "true" ]; then
            echo "$name"
            return 0
        fi
    done
    echo "$NGINX_CONTAINER"
}

# reload_nginx - 重载 nginx 配置
reload_nginx()
{
    if [ "$DEPLOY_TARGET" = "r4s" ]; then
        # r4s 远程模式
        local nginx_name
        nginx_name=$(_resolve_nginx_container_remote)
        if [ "$(remote_exec "docker inspect -f '{{.State.Running}}' $nginx_name")" != "true" ]; then
            log_error "反代容器（r4s）($nginx_name) 未运行"
            return 1
        fi
        remote_docker_exec "$nginx_name" "nginx -s reload"
        log_success "nginx 配置已重载（r4s: ${nginx_name}）"
    else
        # 本地模式（原有逻辑）
        local nginx_name
        nginx_name=$(_resolve_nginx_container)
        if [ "$(is_container_running "$nginx_name")" != "true" ]; then
            log_error "反代容器 ($nginx_name) 未运行"
            return 1
        fi
        docker exec "$nginx_name" nginx -s reload
        log_success "nginx 配置已重载（${nginx_name}）"
    fi
}

# ============================================
# 函数: check_backup_freshness
# ============================================
# 检查数据库备份文件是否在指定小时内
# 策略：先检查当天/昨天日期子目录，再回退全目录搜索
# 返回：0=备份新鲜，1=备份过期或不存在
# 环境变量：
#   BACKUP_HOST_DIR - 备份目录（默认 $PROJECT_ROOT/docker/volumes/backup）
#   BACKUP_MAX_AGE_HOURS - 最大允许年龄小时数（默认 26，匹配每日备份节奏）
check_backup_freshness()
{
    local backup_dir="${BACKUP_HOST_DIR:-$PROJECT_ROOT/docker/volumes/backup}"
    # 默认 26h：备份每日 03:00 NZST 跑一次，12h 阈值会让下午部署误报过期
    local max_age_hours="${BACKUP_MAX_AGE_HOURS:-26}"

    # r4s 远程模式：生产数据库和备份都在 r4s 上，本地目录是旧残留（迁移前）
    # Jenkins Pre-flight 注入 SSH_KEY_FILE 时走远程检查；本地开发无 key，走本地目录
    # r4s 是 BusyBox：find 不支持 -printf，用 -mmin 判断新鲜度（最老可接受 = 阈值小时）
    if [ -n "$SSH_KEY_FILE" ] && [ -n "$R4S_HOST" ]; then
        local remote_backup_dir="${R4S_BACKUP_DIR:-/opt/noda/noda-infra/docker/volumes/backup}"
        local max_age_minutes=$(( max_age_hours * 60 ))
        local fresh_file
        fresh_file=$(remote_exec "find '${remote_backup_dir}' -type f \( -name '*.dump' -o -name '*.sql' \) -mmin -${max_age_minutes} 2>/dev/null | head -1" 30 | grep -v '^\s*$' | head -1)
        if [ -n "$fresh_file" ]; then
            log_info "备份检查通过（r4s）: 存在 ${max_age_hours} 小时内的新备份: $fresh_file"
            return 0
        fi
        # 无新鲜文件：确认目录里是否完全没有备份文件（区分"过期"与"从未备份"）
        local any_file
        any_file=$(remote_exec "find '${remote_backup_dir}' -type f \( -name '*.dump' -o -name '*.sql' \) 2>/dev/null | sort | tail -1" 30 | grep -v '^\s*$' | tail -1)
        if [ -z "$any_file" ]; then
            log_error "r4s 上未找到任何备份文件 (查找路径: $remote_backup_dir)"
        else
            log_error "r4s 备份已过期（阈值: ${max_age_hours} 小时）"
            log_error "最新备份: $any_file"
        fi
        return 1
    fi

    # 策略：先检查当天目录，再检查前一天（D-04）
    local today today_minus1
    today=$(date +"%Y/%m/%d")
    # macOS 兼容：BSD date 使用 -v-1d 代替 GNU date -d "yesterday"
    if date -v-1d >/dev/null 2>&1; then
        today_minus1=$(date -v-1d +"%Y/%m/%d")
    else
        today_minus1=$(date -d "yesterday" +"%Y/%m/%d")
    fi

    local newest_file=""
    for search_dir in "$backup_dir/$today" "$backup_dir/$today_minus1"; do
        if [ -d "$search_dir" ]; then
            # macOS 兼容：不支持 find -printf，使用 stat 获取修改时间
            newest_file=$(find "$search_dir" -type f \( -name "*.dump" -o -name "*.sql" \) \
                -exec stat -f '%m %N' {} \; 2>/dev/null |
                sort -rn | head -1 | cut -d' ' -f2-)
            [ -n "$newest_file" ] && break
        fi
    done

    # 回退：全目录搜索最新备份文件
    if [ -z "$newest_file" ]; then
        newest_file=$(find "$backup_dir" -type f \( -name "*.dump" -o -name "*.sql" \) \
            -exec stat -f '%m %N' {} \; 2>/dev/null |
            sort -rn | head -1 | cut -d' ' -f2-)
    fi

    if [ -z "$newest_file" ]; then
        log_error "未找到任何备份文件 (查找路径: ${backup_dir})"
        return 1
    fi

    # 计算文件年龄（秒 -> 小时）
    # macOS 兼容：BSD stat 使用 -f '%m' 代替 GNU stat -c%Y
    local file_epoch now_epoch age_seconds age_hours
    if stat -f '%m' "$newest_file" >/dev/null 2>&1; then
        file_epoch=$(stat -f '%m' "$newest_file")
    else
        file_epoch=$(stat -c%Y "$newest_file")
    fi
    now_epoch=$(date +%s)
    age_seconds=$((now_epoch - file_epoch))
    age_hours=$((age_seconds / 3600))

    if [ "$age_hours" -ge "$max_age_hours" ]; then
        log_error "备份已过期 ${age_hours} 小时（阈值: ${max_age_hours} 小时）"
        log_error "最新备份: $newest_file"
        return 1
    fi

    log_info "备份检查通过: 最新备份 ${age_hours} 小时前（阈值: ${max_age_hours} 小时）"
    return 0
}

# ============================================
# Pipeline 阶段函数
# ============================================

# pipeline_preflight - 前置检查
# 检查 Docker daemon、nginx 容器、noda-network
# noda-apps 额外检查 Node.js、pnpm、package.json、lint、test
# 参数: $1 = APPS_DIR (可选，默认 $WORKSPACE/noda-apps)
pipeline_preflight()
{
    local apps_dir="${1:-$WORKSPACE/noda-apps}"
    log_info "前置检查..."

    # 远程部署模式初始化（per D-04）
    if [ "$DEPLOY_TARGET" = "r4s" ]; then
        # SSH 密钥由 Jenkins withCredentials 注入（per D-05）
        SSH_KEY_FILE="${SSH_KEY_FILE:-$HOME/.ssh/id_rsa_noda_deploy}"
        setup_remote "$SSH_KEY_FILE" "$R4S_HOST"
        log_info "远程部署模式: $R4S_HOST"

        # 并行化（2026-09-13）：preflight 不再全程持有单把锁——锁下沉到各
        # 部署函数（deploy_preprod 持 apps-preprod、deploy_prod 持 apps-prod），
        # 构建 A 在 preprod 验证时构建 B 可直接走 prod。本函数只做仓库同步与检查
        # （r4s 仓库 sync 的目标是同一 ref，并行构建重复执行幂等无害）。
        # 在 r4s 上同步最新代码（per D-08/D-10）
        log_info "同步 r4s 仓库..."
        # 使用 fetch + reset --hard origin 替代 git pull，确保即使远程历史被重写（force push）
        # 也能正确同步；用 -e 排除运行时数据目录（history/crawler-logs 等），保护生产数据
        # ⚠️ fetch 显式 refspec（+branch:refs/remotes/origin/branch）为防御性写法：
        # git ≥1.8.4 裸 `fetch origin main` 会机会式更新跟踪引用（infra #10 实测
        # 同步正常），但显式 refspec 不依赖该行为、容忍强推且意图明确
        remote_exec "cd /opt/noda/noda-infra && git fetch origin +${R4S_GIT_BRANCH}:refs/remotes/origin/${R4S_GIT_BRANCH} && git reset --hard origin/${R4S_GIT_BRANCH} && git clean -fd -e docker/volumes/" || {
            log_error "r4s 仓库同步失败"
            return 1
        }
        log_info "r4s 仓库同步完成"
    fi

    # 检查 Docker daemon（本地，用于构建）
    # 确保 PATH 包含 Docker 可执行文件路径（macOS: /usr/local/bin）
    export PATH="/usr/local/bin:/opt/homebrew/bin:$PATH"
    docker info >/dev/null 2>&1 || {
        log_error "Docker daemon 不可用"
        return 1
    }
    log_info "Docker daemon 可用"

    # 检查反代容器（r4s 模式检查远程容器；三容器拆分后为 noda-static-prod，兼容旧 noda-infra-nginx）
    if [ "$DEPLOY_TARGET" = "r4s" ]; then
        local nginx_running
        # tr 归一化：r4s 登录 shell 可能输出额外换行，避免 "\ntrue" != true 误判
        nginx_running=$(remote_exec "docker inspect -f '{{.State.Running}}' $NGINX_CONTAINER 2>/dev/null || docker inspect -f '{{.State.Running}}' $NGINX_CONTAINER_LEGACY 2>/dev/null || echo false" | tr -d '[:space:]')
        if [ "$nginx_running" != "true" ]; then
            log_error "反代容器未运行（r4s 远程检查: ${NGINX_CONTAINER} / ${NGINX_CONTAINER_LEGACY}）"
            return 1
        fi
    else
        # 本地模式（Mac）：preprod 用 docker-compose 自带 static + postgres，
        # 不需要独立的 noda-infra-nginx 容器或 noda-network
        log_info "本地模式：跳过反代/network 检查（compose 自带）"
    fi

    # noda-apps 源码检出检查
    if [ ! -d "$apps_dir" ]; then
        log_error "noda-apps 目录不存在: $apps_dir"
        log_error "请检查 Jenkinsfile Pre-flight stage 的 checkout 配置"
        return 1
    fi
    log_info "noda-apps 目录存在: $apps_dir"

    # env 模板 ↔ 代码读取对账（2026-09-16：ADMIN_ALLOWED_EMAILS / COMMENT_SERVICE_KEY
    # 模板漏配连坏生产功能，构建期对账把这类问题前移。ENV_COVERAGE_STRICT=0 可降级警告）
    if ! "$PROJECT_ROOT/scripts/check-env-coverage.sh" "$apps_dir"; then
        log_error "env 覆盖对账失败——修复：补 env-noda-api 模板，或有理有据加入 env-allowlist.txt"
        return 1
    fi

    # noda-apps 专用检查：Node.js、pnpm、package.json、lint、test、备份
    if ! command -v node >/dev/null 2>&1; then
        log_error "Node.js 未安装"
        return 1
    fi
    log_info "Node.js: $(node --version)"

    command -v pnpm >/dev/null 2>&1 || {
        log_error "pnpm 未安装，Test 阶段需要 pnpm"
        return 1
    }
    log_info "pnpm: $(pnpm --version)"

    if [ ! -f "$apps_dir/package.json" ]; then
        log_error "noda-apps/package.json 不存在: $apps_dir/package.json"
        return 1
    fi
    log_info "noda-apps/package.json 存在"

    if ! grep -q '"lint"' "$apps_dir/package.json"; then
        log_error "noda-apps/package.json 缺少 lint 脚本"
        return 1
    fi
    log_info "package.json lint 脚本存在"

    if ! grep -q '"test"' "$apps_dir/package.json"; then
        log_error "noda-apps/package.json 缺少 test 脚本"
        return 1
    fi
    log_info "package.json test 脚本存在"

    # 备份时效性检查（本地开发环境降级为警告）
    if ! check_backup_freshness; then
        log_warn "备份检查未通过，继续部署（生产环境应调查备份状态）"
    fi

    # snagme 守卫已移除（2026-09-13）：dashboard 改静态导出后 LAYER=static/all 全支持
    # 同服务互斥已上移到 Jenkinsfile 首阶段 Queue Gate（pipeline_queue_gate）——
    # 后触发构建在进入 Pre-flight 前排队等待，不再占用实际构建资源

    log_success "前置检查全部通过"
}

# pipeline_build - 构建镜像（S5 双镜像：noda-api / noda-static）
# 参数: $1 = APPS_DIR (noda-apps 目录), $2 = GIT_SHA
# Dockerfile：noda-apps/infra/docker/Dockerfile.{noda-api,noda-static}
# 反代镜像（noda-static）的独立构建入口见 pipeline_build_nginx_image（noda-infra SERVICE=nginx）
# ============================================
# LAYER 过滤（2026-09-13 noda-apps 双轨重构）
#   api    = 后端：noda-api 镜像构建/容器部署（Go 多模块单镜像，全产品共享容器）
#   static = 前端：产品静态站桶发布（pipeline_publish_product，无镜像无容器）
#   all    = 一起：api + noda-static 反代镜像顺带刷新 + 产品静态站
# 兼容：旧值 web（仅反代镜像）保留为内部别名——反代是公共 nginx 镜像，
# 常规发布归 noda-infra SERVICE=nginx，apps 侧仅随 all 顺带刷新
# Go 侧靠 Dockerfile GOCACHE 缓存挂载增量编译（改一个产品只重编该产品包）
# ============================================
_layer_want_api()    { [ "$LAYER_FILTER" = "all" ] || [ "$LAYER_FILTER" = "api" ]; }
_layer_want_web()    { [ "$LAYER_FILTER" = "all" ] || [ "$LAYER_FILTER" = "web" ]; }
_layer_want_static() { [ "$LAYER_FILTER" = "all" ] || [ "$LAYER_FILTER" = "static" ]; }

# ============================================
# 镜像 pin 防线（2026-12-15 issue #41 判例，noda-apps #1828/#1829）
# ============================================
# 事故：buildx_load_verified inspect 通过后，Build→Deploy 空窗（Test+Lint+排队，
# #1828 实测约 21 分钟）内 Docker Desktop（containerd snapshotter）磁盘压力 GC
# 清除「无容器引用」的镜像——带 tag 也删（盘谷 26G）→ Deploy 段 compose pull
# No such image → preprod 双容器下线。
# 防线：inspect 通过后立即 docker create 停泊容器（不启动）钉住引用——
# GC / image prune 不回收有容器引用的镜像。
# 生命周期：
#   创建 —— _img_pin_create：inspect 通过后，api / static 各一枚
#   兜底 —— _img_pin_stale_clean：buildx_load_verified 入口，删超过 PIN_MAX_AGE_H
#          （默认 8h，0=关闭）的陈旧 pin，回收 ABORT 班残留的孤儿 pin
#   收尾 —— img_pin_cleanup：pipeline_cleanup（Jenkinsfile post always）按本班
#          GIT_SHA 移除本班 pin；并发他班 pin 名含各自 GIT_SHA，绝不误删
# 与 docker_host_hygiene 共存性（issue #41 编排者核实项）：
#   ① hygiene 的 image prune -af 只删「无容器引用」镜像——pin 即容器引用，天然免疫；
#   ② cleanup_stopped_containers 的 container prune（until=24h）已带
#     label!=noda.img-pin=1 排除 pin（scripts/lib/cleanup.sh），双路径均不误删。
IMG_PIN_PREFIX="img-pin-"
IMG_PIN_LABEL="noda.img-pin=1"

# _img_pin_name - tag → pin 容器名（: / 清洗为 -，容器名仅允许 [a-zA-Z0-9_.-]）
_img_pin_name()
{
    printf '%s%s' "${IMG_PIN_PREFIX}" "${1//[:\/]/-}"
}

# _img_pin_stale_clean - 清理超过 PIN_MAX_AGE_H（默认 8，0=关闭）的陈旧 pin
# 只按前缀 + 年龄判定：并发在途班的 pin 是分钟级新容器永不命中；年龄解析失败
# 保守不删（同 #39 宽限期口径，宁可漏删不可误删）。非数字回退默认 8。
_img_pin_stale_clean()
{
    local max_age_h="${PIN_MAX_AGE_H:-8}"
    case "${max_age_h}" in
        ''|*[!0-9]*) max_age_h=8 ;;
    esac
    [ "${max_age_h}" -gt 0 ] 2>/dev/null || return 0
    local pins pin_name pin_epoch cutoff
    pins=$(docker ps -a --filter "name=${IMG_PIN_PREFIX}" --format '{{.Names}}\t{{.CreatedAt}}' 2>/dev/null) || return 0
    [ -n "${pins}" ] || return 0
    cutoff=$(( $(date +%s) - max_age_h * 3600 ))
    while IFS=$'\t' read -r pin_name created; do
        [ -n "${pin_name}" ] || continue
        pin_epoch=$(_image_created_to_epoch "${created}")
        if [ -n "${pin_epoch}" ] && [ "${pin_epoch}" -le "${cutoff}" ]; then
            log_info "陈旧 pin 清理(>${max_age_h}h): ${pin_name}" >&2
            docker rm -f "${pin_name}" >/dev/null 2>&1 || true
        fi
    done <<<"${pins}"
    return 0
}

# _img_pin_create - 停泊容器钉住镜像引用（#41：GC 不回收有容器引用的镜像）
# 保护措施：创建失败仅 log_warn 降级，绝不阻断构建主流程；重入幂等（已钉即跳过）
_img_pin_create()
{
    local tag="$1" pin
    pin=$(_img_pin_name "${tag}")
    if docker container inspect "${pin}" >/dev/null 2>&1; then
        return 0
    fi
    if docker create --name "${pin}" --label "${IMG_PIN_LABEL}" "${tag}" >/dev/null 2>&1; then
        log_info "镜像已 pin（防 GC 清除，#41 判例）: ${pin}" >&2
    else
        log_warn "镜像 pin 创建失败（保护降级，不阻断）: ${tag} → ${pin}" >&2
    fi
    return 0
}

# img_pin_cleanup - 移除本班 pin（pipeline_cleanup 收尾调用；GIT_SHA 未设时空转）
img_pin_cleanup()
{
    [ -n "${GIT_SHA:-}" ] || return 0
    local pin
    for pin in "$(_img_pin_name "noda-api:${GIT_SHA}")" \
               "$(_img_pin_name "noda-static:${GIT_SHA}")"; do
        if docker container inspect "${pin}" >/dev/null 2>&1; then
            docker rm -f "${pin}" >/dev/null 2>&1 || true
            log_info "本班 pin 移除: ${pin}" >&2
        fi
    done
    return 0
}

# buildx_load_verified - buildx --load 后验证 tag 真落到 daemon（#1265 判例）：
# 全 CACHED 构建时 naming done 但 tag 偶发未落（daemon 无此 tag → 部署段 compose
# pull access denied → api 容器缺失、static nginx upstream 悬空 crash loop）。
# 用法：buildx_load_verified <tag> <buildx 原参数...>——首跑后 inspect 验证，
# 缺失重试一次（解包记录已就位，重试 load 可落），再失败 fail-fast（宁可红
# 不带病进部署段）。
buildx_load_verified() {
    local tag="$1"; shift
    _img_pin_stale_clean   # 入口先回收陈旧 pin（>PIN_MAX_AGE_H 孤儿，#41 兜底）
    if ! docker buildx build --load "$@"; then
        log_error "buildx 构建失败: ${tag}"
        return 1
    fi
    if docker image inspect "$tag" >/dev/null 2>&1; then
        _img_pin_create "$tag"   # #41：立即停泊容器钉住引用，防空窗期 GC 清除
        return 0
    fi
    log_info "⚠️  buildx load 后 tag 未落 daemon（全 CACHED 丢 tag 判例），重试一次..."
    if ! docker buildx build --load "$@"; then
        log_error "buildx 重试构建失败: ${tag}"
        return 1
    fi
    if docker image inspect "$tag" >/dev/null 2>&1; then
        log_success "重试 load 后 tag 已落: ${tag}"
        _img_pin_create "$tag"   # #41：同上，重试成功路径同样钉住
        return 0
    fi
    log_error "load 重试后 tag 仍未落 daemon: ${tag}（fail-fast，不进部署段）"
    return 1
}

# _next_public_build_args - NEXT_PUBLIC_* build-args（逐行输出；noda-static 镜像构建共用）
# 照抄旧单容器清单；static 仅 www 消费其中 GA4_WWW_ID/Keycloak 等，多余变量无副作用
# 广告两层开关（2026-12-18 业主拍板纯 Google 自动投放，nearby/web
# src/lib/ads-config.ts）：ENABLED=true 重开 loader（Auto ads 注入通道），
# MANUAL_SLOTS=false 手动位保持停用（消除与 Auto ads 的重复投放）。
_next_public_build_args()
{
    cat <<'ARGS'
--build-arg
NEXT_PUBLIC_KEYCLOAK_URL=https://auth.noda.co.nz
--build-arg
NEXT_PUBLIC_KEYCLOAK_REALM=noda
--build-arg
NEXT_PUBLIC_KEYCLOAK_CLIENT_ID=noda-frontend
--build-arg
NEXT_PUBLIC_AUTH_APP_URL=https://auth.noda.co.nz
--build-arg
NEXT_PUBLIC_AUTH_BYPASS=false
--build-arg
NEXT_PUBLIC_AUTH_KEYCLOAK_CLIENT_ID=noda-auth
--build-arg
NEXT_PUBLIC_ALLOWED_ORIGINS=https://noda.co.nz,https://auth.noda.co.nz
--build-arg
NEXT_PUBLIC_SITE_URL=https://noda.co.nz
--build-arg
NEXT_PUBLIC_REMARK_URL=https://comments.noda.co.nz
--build-arg
NEXT_PUBLIC_GA4_WWW_ID=G-FPEF7LXD2F
--build-arg
NEXT_PUBLIC_GA4_NEARBY_ID=G-58CDREDT81
--build-arg
NEXT_PUBLIC_NEARBY_SITE_URL=https://noda.co.nz
--build-arg
NEXT_PUBLIC_ADSENSE_ENABLED=true
--build-arg
NEXT_PUBLIC_ADSENSE_MANUAL_SLOTS=true
ARGS
}

pipeline_build()
{
    local apps_dir="$1"
    local git_sha="$2"
    LAYER_FILTER="${LAYER_FILTER:-all}"

    # 构建上下文 = HEAD 提交树的干净导出（git archive）：
    # 工作区可能残留未提交文件/并发会话写入（2026-09-13 build 338-341 实证），
    # 直接用工作目录会让 WIP 泄入镜像且不可复现——镜像必须是提交的确定性产物
    local ctx_dir
    ctx_dir=$(mktemp /tmp/noda-buildctx.XXXXXX)
    rm -rf "$ctx_dir" && mkdir -p "$ctx_dir"
    git -C "$apps_dir" archive HEAD | tar -x -C "$ctx_dir" || {
        log_error "git archive 导出构建上下文失败"
        rm -rf "$ctx_dir"
        return 1
    }
    trap 'rm -rf "$ctx_dir"' RETURN

    local df_dir="$ctx_dir/infra/docker"

    log_info "构建镜像（S5 双镜像: noda-api / noda-static）..."

    # 缓存策略（2026-09-11 复盘）：#312 曾试专用 container builder，但在本机
    # Docker Desktop 上 buildx --bootstrap 确定性挂起（docker 命令全部正常），
    # 回退内置 desktop-linux builder。真正的历史根因是宿主磁盘 94% 满——
    # 磁盘压力下 BuildKit GC 清缓存/元数据只读，表现为「层缓存记录丢失」。
    # 前提：宿主 /System/Volumes/Data 保持 ≥25GB 可用；Dockerfile 的
    # pnpm store / .next/cache / go-build cache mount 在磁盘健康时跨构建持久。
    docker buildx inspect desktop-linux >/dev/null 2>&1 || {
        log_error "默认 builder desktop-linux 不存在"
        return 1
    }


    # 显式本地构建缓存：本机 Docker Desktop(containerd) 的内置层缓存记录不可靠
    # （多次实测大 RUN 层记录丢失、跨构建不命中），local cache 导出/导入绕开该问题。
    # 目录跨构建持久，首次构建后即热。三镜像共用同一缓存目录。
    local cache_dir="${HOME}/.cache/noda-buildcache"
    mkdir -p "$cache_dir"

    # 缓存目录有界：超过上限整目录重建（local cache 无内建淘汰，旧记录会一直累积；
    # 清空后下次构建重新导出，仅慢一次）
    local cache_max_mb="${BUILD_CACHE_MAX_MB:-12288}"
    local cache_size_mb
    cache_size_mb=$(du -sm "$cache_dir" 2>/dev/null | cut -f1)
    if [ "${cache_size_mb:-0}" -gt "$cache_max_mb" ]; then
        log_info "构建缓存 ${cache_size_mb}MB 超过上限 ${cache_max_mb}MB，清理重建..."
        rm -rf "$cache_dir"
        mkdir -p "$cache_dir"
    fi

    # r4s 远程部署模式：镜像将在 Mac 构建后通过 SSH 传输到 r4s（per D-07）
    if [ "${DEPLOY_TARGET:-}" = "r4s" ]; then
        log_info "r4s 远程部署模式：镜像将在 Mac 构建后通过 SSH 传输到 r4s（per D-07）"
    fi

    # NEXT_PUBLIC_* build-args（见 _next_public_build_args）
    # POSIX 安全：Jenkins sh 在 macOS 是 POSIX 模式 bash，不支持进程替换 <(...)
    local next_public_args=()
    local _pa _pa_file
    _pa_file=$(mktemp /tmp/noda-buildargs.XXXXXX)
    _next_public_build_args >"$_pa_file"
    while IFS= read -r _pa; do next_public_args+=("$_pa"); done <"$_pa_file"
    rm -f "$_pa_file"

    # 1/3 Go API（无 build-args；LAYER=web 时跳过——多模块 + GOCACHE 增量，只重编译改动包）
    # 只打 commit tag 不打 latest（2026-09-13）：latest 与 commit tag 指向同一镜像，
    # 纯视觉重复且会掩盖「latest 到底是哪版」的疑问；部署/回滚统一走 commit tag
    if _layer_want_api; then
    # buildx 全 CACHED 时 --load 偶发丢 tag（#1265 实证：naming done 但 daemon 无
    # tag → compose pull denied → preprod api 容器缺失、static nginx 上游悬空）。
    # load 后立即验证，缺失重试一次（重试时解包记录已在，tag 可落），再失败 fail-fast。
    buildx_load_verified "noda-api:${git_sha}" \
        --cache-from type=local,src="$cache_dir" \
        --cache-to type=local,dest="$cache_dir",mode=max \
        -t "noda-api:${git_sha}" \
        -f "$df_dir/Dockerfile.noda-api" \
        "$ctx_dir"
    log_success "镜像构建完成: noda-api:${git_sha}"
    fi

    # 2/3 Next.js Frontend Node 镜像（S5 2026-09-12 退役：auth/comment API 已 Go 化、
    # 五站页面静态化经 publish_*_static 桶发布——运行时零 Node，不再构建此镜像。
    # 回滚锚点：R4S/Mac 仍保留最后一个 noda-frontend 镜像，upstream 变量改回即可）

    # 3/3 Static（nginx + www 静态导出；LAYER=api 时跳过）
    if _layer_want_web; then
    buildx_load_verified "noda-static:${git_sha}" \
        --cache-from type=local,src="$cache_dir" \
        --cache-to type=local,dest="$cache_dir",mode=max \
        -t "noda-static:${git_sha}" \
        -f "$df_dir/Dockerfile.noda-static" \
        "${next_public_args[@]}" \
        "$ctx_dir"
    log_success "镜像构建完成: noda-static:${git_sha}"
    fi

    # 本地镜像版本保留（每仓库最新 2 版）——构建后即清，防「多次构建未部署」堆积
    docker_image_retention noda-api
    docker_image_retention noda-static
}

# ============================================
# 函数: pipeline_build_nginx_image
# ============================================
# 构建并传输 noda-static 反代镜像（noda-infra SERVICE=nginx 专用）
# 反代是公共 nginx 镜像，源码在 noda-apps 仓（Dockerfile.noda-static：nginx + www 静态导出）。
# 构建上下文 = HEAD 提交树的干净导出（git archive，防 WIP 泄入镜像，同 pipeline_build）；
# 构建后经 registry 增量传输到 r4s，pipeline_deploy_nginx 取 r4s 最新 tag 重建容器
# 参数: $1 = APPS_DIR（noda-apps 检出目录）  $2 = GIT_SHA（noda-apps HEAD 短 SHA）
pipeline_build_nginx_image()
{
    local apps_dir="$1"
    local git_sha="$2"

    local ctx_dir
    ctx_dir=$(mktemp /tmp/noda-nginx-ctx.XXXXXX)
    rm -rf "$ctx_dir" && mkdir -p "$ctx_dir"
    git -C "$apps_dir" archive HEAD | tar -x -C "$ctx_dir" || {
        log_error "git archive 导出构建上下文失败"
        rm -rf "$ctx_dir"
        return 1
    }
    trap 'rm -rf "$ctx_dir"' RETURN

    docker buildx inspect desktop-linux >/dev/null 2>&1 || {
        log_error "默认 builder desktop-linux 不存在"
        return 1
    }

    # 与 noda-apps Pipeline 共用同一 local cache（层缓存跨构建持久，nginx 发布增量快）
    local cache_dir="${HOME}/.cache/noda-buildcache"
    mkdir -p "$cache_dir"

    # POSIX 安全：Jenkins sh 在 macOS 是 POSIX 模式 bash，不支持进程替换 <(...)
    local next_public_args=()
    local _pa _pa_file
    _pa_file=$(mktemp /tmp/noda-buildargs.XXXXXX)
    _next_public_build_args >"$_pa_file"
    while IFS= read -r _pa; do next_public_args+=("$_pa"); done <"$_pa_file"
    rm -f "$_pa_file"

    log_info "构建 noda-static 反代镜像: noda-static:${git_sha} ..."
    if ! docker buildx build --load \
        --cache-from type=local,src="$cache_dir" \
        --cache-to type=local,dest="$cache_dir",mode=max \
        -t "noda-static:${git_sha}" \
        -f "$ctx_dir/infra/docker/Dockerfile.noda-static" \
        "${next_public_args[@]}" \
        "$ctx_dir"; then
        log_error "noda-static 镜像构建失败"
        return 1
    fi
    log_success "镜像构建完成: noda-static:${git_sha}"

    # 增量传输到 r4s；落地确认后才允许 pipeline_deploy_nginx 动旧容器
    if ! transfer_image "noda-static:${git_sha}" "noda-static:${git_sha}"; then
        log_error "镜像传输失败: noda-static:${git_sha}"
        return 1
    fi
    if ! remote_exec "docker image inspect noda-static:${git_sha} >/dev/null 2>&1"; then
        log_error "镜像 noda-static:${git_sha} 未在 r4s 落地，中止（旧容器未受影响）"
        return 1
    fi

    docker_image_retention noda-static
}

# ============================================
# pipeline_post_publish_cleanup - 发布后统一清理（2026-09-13）
# ============================================
# 用户要求：每次 Jenkins 发布后自动清理旧资源，preprod 与 prod 均生效：
#   ① docker 旧镜像——Mac 构建机 + r4s（docker_image_retention：每仓库保留
#      最新 2 版 = 当前 + 回滚锚点；同 ID 多 tag 折叠）
#   ② registry 旧镜像——localhost:5001 retention（keep 2）+ blob GC 回收磁盘
#      （cleanup 独立 job 已删除，现随每次发布收敛，不再有周度堆积窗口
#      数十 tag；现随每次发布收敛）
#   ③ SeaweedFS 旧对象——apps 发布不写桶；桶收敛在 *-static 发布内经
#      mc mirror --remove 完成（见 pipeline_publish_static_site，prod+stg 双桶）
# 幂等；清理失败不回滚已成功的发布（|| true 兜底，仅日志可见）。
# 调用点：pipeline_deploy_prod / pipeline_deploy_preprod 成功尾部（双环境四路径）
pipeline_post_publish_cleanup()
{
    log_info "=== 发布后清理（镜像 / registry 保留策略）==="

    # ① Mac 构建机镜像保留
    docker_image_retention noda-api || true
    docker_image_retention noda-static || true

    # ② registry retention + GC（cleanup.sh 提供；registry 不可达时内部跳过）
    registry_maintenance || true

    # ③ r4s 镜像保留（仅远程部署模式动过 r4s 时需要）
    if [ "${DEPLOY_TARGET:-}" = "r4s" ]; then
        docker_image_retention noda-api "" remote || true
        docker_image_retention noda-static "" remote || true
    fi

    log_success "发布后清理完成"
}

# _node_pkg_for_product - PRODUCT → pnpm workspace 包名映射（Node 侧 lint/test 过滤用）
# 逐个核实自 noda-apps 各 package.json 的 name 字段（2026-09-13）：
#   class   → @noda-apps/web        (class/web)
#   www     → @noda-apps/www        (www/web)
#   admin   → @noda-apps/admin      (admin/web)
#   nearby  → @noda-apps/nearby-web (nearby/web；包内无 test 脚本，turbo 静默跳过)
#   auth    → @noda-apps/auth-app   (auth；-app 后缀区分共享包 @noda-apps/auth=packages/auth)
#   comment → @noda-apps/comment    (comment；包内无 lint 脚本，同上)
# 未映射值 / PRODUCT_FILTER 未设置 → 返回空，调用方回退全仓跑（行为同旧版，防静默漏测）
_node_pkg_for_product()
{
    case "$1" in
        www)     echo "@noda-apps/www" ;;
        admin)   echo "@noda-apps/admin" ;;
        nearby)  echo "@noda-apps/nearby-web" ;;
        auth)    echo "@noda-apps/auth-app" ;;
        comment) echo "@noda-apps/comment" ;;
        *)       echo "" ;;
    esac
}

# pipeline_test - 安装依赖 + Go 模块测试 + Node lint/test（均按 LAYER/PRODUCT 过滤）
# 参数: $1 = APPS_DIR (noda-apps 目录)
pipeline_test()
{
    local apps_dir="$1"
    (
        cd "$apps_dir"
        pnpm install --frozen-lockfile
        log_success "依赖安装完成"
    )

    # Go 多模块测试（2026-09-12 补齐：此前 CI 只跑 pnpm test，Go 测试从未进流水线）。
    # LAYER=static/web（纯前端）跳过；PRODUCT 必选单产品，只测对应产品模块 + common。
    case "${LAYER_FILTER:-all}" in
        static|web) ;;
        *)
        local modules="api common common/crawler common/jobs nearby/api admin/api auth/api comment/api"
        case "${PRODUCT_FILTER:-all}" in
            nearby)           modules="nearby/api common" ;;
            admin)            modules="admin/api common" ;;
            auth)             modules="auth/api common" ;;
            comment)          modules="comment/api common" ;;
            www)              modules="" ;;
        esac
        local m
        for m in $modules; do
            log_info "Go 测试: $m"
            # -timeout 25m：nearbydata 真库轮随数据扩充泳道（#392-#396）增长，
            # CI 满载下 >默认 10m（#1468/#1473 两连 600.4s 超时实证），本地 6-8m
            # -parallel 8（#708：nearbydata 测试并行化——740 个无 Setenv/无缝写
            # 测试已加 t.Parallel；Go 语义保证串行测试全部完成后才放行并行批次，
            # 缝写入者天然先于并行读取者。上限 8 = PG max_connections 100 的
            # 余量口径（每并发 DB 测试一个独立库 + pgxpool 默认连接），过高逼近
            # 连接墙。串行挡板语义不变：任一测试红即整段红）
            ( cd "$apps_dir/$m" && go build ./... && go test -timeout 25m -parallel 8 ./... ) || return 1
        done
        log_success "Go 测试全部通过"
        ;;
    esac

    # images 清单门（#742 后续，2026-12-19，替代原 rsync 回拉门）：nearby
    # public/images 已去仓库二进制（源 = r4s live 目录冻结树）。原回拉门每班
    # rsync 全量 1.43G/353s（「ws 跨班持久」设计被内层检出 CleanBeforeCheckout
    # 的 git clean -fdx 击穿——gitignored 文件每班清零，增量永不生效；且部署面
    # 本就按「out 不含 images」全链路排除，字节纯属无效往返，#2047 剖析判例）。
    # 改为拉「文件清单」：r4s find 全树 ~16k 行文本秒级，过滤在本机做（#2044
    # 判例：BusyBox/引号展开坑），守卫经 noda-apps
    # src/test-support/images-availability.ts 的 imageExists 对账（盘上优先、
    # 缺盘查清单）；内容比对类守卫（md5/readdir/--check）由 hasImageBytes()
    # 自动 skip，本地 dev 不受影响。部署侧零改动（0b9cdcb 冻结面原样）。
    # 3 次重试（#2049 判例：班内多路 ssh 密集后 4s 处单次拉取瞬断即空——
    # 同款命令事后 1:1 复现成功，且当时 2>/dev/null 吞掉 remote_exec 内部
    # xtrace 与 ssh 报错无法定位；stderr 不吞 + 重试 = 可观测 + 容瞬断，
    # 对齐 fs 对账 3 次收敛重试先例）。清单 <1000 行 = live 树异常 fail-fast
    # 不带病进测试；3 次皆空但盘上有完整字节（旧 ws 遗留）降级告警放行。
    if [ "${LAYER_FILTER:-all}" != "api" ]; then
        case "${PRODUCT_FILTER:-}" in
            nearby|"")
                local _listing="$apps_dir/nearby/web/.images-listing.txt"
                local _disk_count _attempt _listing_ok=0
                _disk_count=$( (find "$apps_dir/nearby/web/public/images" -type f 2>/dev/null || true) | wc -l | tr -d ' ' )
                for _attempt in 1 2 3; do
                    rm -f "$_listing"
                    remote_exec "cd $PROD_STATIC_ROOT/sites/nearby/images && find . -type f" 60 | sed 's|^\./||' > "$_listing" || true
                    if [ -s "$_listing" ]; then
                        _listing_ok=1
                        break
                    fi
                    log_warn "images 清单门：r4s 清单第 ${_attempt}/3 次拉取为空（瞬断？）——重试"
                    sleep 2
                done
                if [ "$_listing_ok" = "1" ]; then
                    local _n
                    _n=$(wc -l < "$_listing" | tr -d ' ')
                    if [ "${_n:-0}" -lt 1000 ]; then
                        rm -f "$_listing"
                        log_error "images 清单门：r4s 清单仅 ${_n:-0} 行 <1000（live 树异常）——守卫将红，fail-fast"
                        return 1
                    fi
                    export IMAGES_LISTING="$_listing"
                    log_info "images 清单门：r4s live 清单 ${_n:-0} 条（#742 后续：不回拉字节，守卫清单对账）"
                elif [ "${_disk_count:-0}" -ge 1000 ]; then
                    rm -f "$_listing"
                    log_warn "r4s 清单拉取失败，但盘上字节完整（${_disk_count:-0} 文件，旧 ws 遗留）——守卫走盘上实查，降级放行"
                else
                    rm -f "$_listing"
                    log_error "images 清单门失败：3 次重试皆空（r4s 不可达）且盘上无字节（${_disk_count:-0} 文件）——守卫将红，fail-fast"
                    return 1
                fi
                ;;
        esac
    fi

    # Node 侧 lint/test（2026-09-13 补过滤：此前由 Jenkinsfile 两个独立 sh 步骤全仓
    # pnpm lint / pnpm test，static 发布也要等全仓 1-2 分钟）。
    # #708（2026-12-19 业主拍板「api 班次裁 Node 切片」）：LAYER=api 跳过——api
    # 发版不发货任何 web 代码，web 挡板（biome/vitest/tsc）由 static 班次把守
    # （static 班次本切片原样全跑），省 2.5m/班；all 班次含 static 产物，保留。
    # 用 turbo --filter '<pkg>...'（三点 = 该包 + 其 workspace 依赖，与 root 脚本同
    # 工具链且有任务缓存）；turbo 对无对应 task 的包静默跳过（nearby 无 test、
    # auth/comment 无 lint，实测 exit 0 + WARNING），依赖包先 ^build 再 test。
    local node_pkg
    node_pkg=$(_node_pkg_for_product "${PRODUCT_FILTER:-}")
    # ⚠️ 失败传播必须用 && 链，不能用 set -e：`( ... ) || return 1` 上下文里
    # bash 对被检测退出码的复合命令关闭 errexit——子 shell 内显式 `set -e` 也
    # 被 POSIX/bash 规定同样忽略（「-e being ignored」语境延续到内部）。
    # #854/#858 实证：turbo test 失败被吞、继续打 ✅ 直达部署段（#45 时代的
    # set -e 修复无效）。&& 链与 Go 段同机制，不依赖 errexit 语义。
    local node_test_ok=0
    if [ "${LAYER_FILTER:-all}" = "api" ]; then
        log_info "Node lint/test: LAYER=api 跳过（web 挡板由 static 班次把守，#708）"
        node_test_ok=1
    elif (
        cd "$apps_dir" &&
        if [ -z "$node_pkg" ]; then
            log_warn "Node lint/test: PRODUCT(${PRODUCT_FILTER:-未设置}) 无包映射，回退全仓 pnpm lint + pnpm test" &&
            pnpm lint &&
            pnpm test
        else
            log_info "Node lint/test: turbo 过滤到 $node_pkg 及其 workspace 依赖" &&
            pnpm exec turbo run lint --filter="$node_pkg..." &&
            pnpm exec turbo run test --filter="$node_pkg..." &&
            # test:i18n 为根级跨产品脚本（i18n parity 校验，秒级），无法按产品切分，保留全跑；
            # test:push-images 为根级脚本（#754 冻结树小资产推送通道守卫，白名单/对账/回滚语义，秒级），同口径全跑
            # typecheck 原随全仓 pnpm test 尾部执行，此处收窄到同一产品切片，保持挡板强度
            pnpm test:i18n &&
            pnpm test:push-images &&
            pnpm exec turbo run typecheck --filter="$node_pkg..."
        fi
    ); then
        node_test_ok=1
    fi
    if [ "$node_test_ok" != "1" ]; then
        log_error "Node lint/test 失败（PRODUCT=${PRODUCT_FILTER:-未设置}）"
        return 1
    fi
    log_success "Node lint/test 完成（PRODUCT=${PRODUCT_FILTER:-未设置}）"
}

# pipeline_lint_go - Go 门禁第二层（2026-10-05 T6 收尾批）：golangci-lint + 全仓守卫。
# 与 Test stage（宿主 go build+test，产品模块切片）的两层边界：
#   本层 = ① golangci-lint v2.16.0（12 模块 pattern，与仓库 pnpm lint:go 完全同口径，
#          经官方镜像 docker run 跑——构建机不装 golangci 二进制，版本钉死不漂移；
#          module/build cache 挂持久卷，二次构建增量命中）；
#         ② api/smoke 守卫测试（W-01 JOIN≤3 / W-02 迁移前缀 / W-04 5xx 泄漏），
#          Test stage 的产品模块切片覆盖不到 api/smoke，全仓守卫在此兜底（宿主 go）。
# LAYER=static 调用方已跳过（纯前端发布无 Go 面）。
pipeline_lint_go()
{
    local apps_dir="$1"
    local img="golangci/golangci-lint:v2.16.0"
    log_info "golangci-lint v2.16.0（docker 官方镜像，12 模块 pattern）"
    # golangci 官方镜像（v2.14.0 实证、v2.16.0 复验二进制仍在 /usr/bin）
    # ENTRYPOINT=null、CMD=[golangci-lint]——"run ./..." 传参会整体替换 CMD 把
    # "run" 当可执行文件（#606 实证 exec: "run": not found），显式钉 entrypoint
    # 兼容任意镜像配置。
    docker run --rm \
        --entrypoint /usr/bin/golangci-lint \
        -v "$apps_dir":/app -w /app \
        -v jenkins-gomodcache:/go/pkg/mod \
        -v jenkins-gocache:/root/.cache/go-build \
        -e GOFLAGS=-buildvcs=false \
        "$img" \
        run ./api/... ./common/... ./common/crawler/... ./common/jobs/... \
            ./auth/api/... ./comment/api/... \
            ./nearby/api/... ./admin/api/... ./bff/... \
        || return 1
    log_info "Go 守卫测试（api/smoke：W-01/W-02/W-04，宿主 go）"
    ( cd "$apps_dir/api" && go test -count=1 ./smoke/ ) || return 1
    log_success "Go lint + 守卫通过"
}

# _r4s_mem_available_mb - r4s 当前可用内存（MB），读取失败输出空字符串
# 用 /proc/meminfo 的 MemAvailable（含可回收页缓存），BusyBox awk 兼容
_r4s_mem_available_mb()
{
    remote_exec "awk '/MemAvailable/{print int(\$2/1024)}' /proc/meminfo" 2>/dev/null | tr -d "'" | head -1
}

# ============================================
# 内部函数: _start_prod_api / _start_prod_static
# ============================================
# 三容器启动（三容器拆分 2026-09）。
# 参数: $1 = mode(remote|local)  $2 = image  $3 = env_file（remote: r4s 路径 / local: 本地路径）
# 返回: 启动命令失败返回非零（启动前先清理同名旧容器）
# 资源配额与 docker-compose.r4s.yml / docker-compose.apps-prod.yml 保持一致：
#   api 512m/0.5cpu、static 128m/0.25cpu
# 2026-12-05 事故：api 256m 被 Go 堆爬满（无 GOMEMLIMIT 时 GC 不感知 cgroup 上限，
# 12-01 发版后 ~2.5 天贴顶）→ GC/换页停摆 → /graphql·sitemap·登录 OAuth callback
# 大面积 504。api 抬 512m 并注入 GOMEMLIMIT=450MiB（贴上限前 GC 主动回收）；
# jobs 常驻 ~19M 维持 256m 不动。
_start_prod_api()
{
    local mode="$1" image="$2" env_file="$3"
    log_info "启动容器: $PROD_API_CONTAINER ($image)"
    if [ "$mode" = "remote" ]; then
        # blobstore fs 根属主保障（#8/#123，2026-11-02 镜像失败 5/5 实证）：容器以
        # app(1001) 运行，cdn 根若由 root 建立（P0 拷贝/新根）则 1001 不可写——
        # 幂等 chown，仅 cdn 子树（sites 由 pipeline root 写、nginx 只读，不动）
        remote_exec "mkdir -p $PROD_STATIC_ROOT/cdn/nearby/crawled $PROD_STATIC_ROOT/cdn/nearby/pool $PROD_STATIC_ROOT/cdn/avatars && chown -R 1001:1001 $PROD_STATIC_ROOT/cdn" >/dev/null 2>&1 || true
        # 蓝绿切换（B4 2026-10-03）：不再先 rm 旧容器——那一步就是 /graphql
        # 停机窗的根源（rm → 新容器起 listener 之间 DNS 无可解析目标）。改为：
        #   ① 新容器以 $PROD_API_CONTAINER-next 名称启动，临时加网络别名
        #      ${PROD_API_CONTAINER}——docker DNS 对该名返回新旧双 IP 轮询，
        #      nginx resolver(valid=10s) 逐请求重解析，旧容器全程在线，零停机；
        #   ② 本函数内等新容器 healthy（迁移已跑完、listener 已就绪）；
        #   ③ rm 旧容器 + rename 新容器接管正式名（别名原样保留）。
        # 回滚：新容器 unhealthy → 本函数 rm -next 返回失败，旧容器未动过，
        # DNS 自动回落单 IP（调用方 _rollback_prod_containers 无需介入即恢复）。
        # 前提纪律：迁移必须向后兼容（只加列/可回滚——仓库迁移规范既有要求），
        # 双活窗口内新旧版本并存约 30-90s；r4s 内存高压期（Hermes 排查基线
        # MemAvailable<300MB）双 api 并存约 +190M，宜错峰发版。
        local next_container="$PROD_API_CONTAINER-next"
        remote_exec "docker rm -f $next_container >/dev/null 2>&1 || true"
        remote_exec "docker run -d \
            --name $next_container \
            --network $NETWORK_NAME \
            --network-alias $next_container \
            --network-alias $PROD_API_CONTAINER \
            --restart always \
            --stop-timeout 30 \
            --security-opt no-new-privileges \
            --cap-drop ALL \
            --read-only \
            --tmpfs /tmp \
            --tmpfs /app/crawl-output:uid=1001,gid=1001,mode=0755 \
            --tmpfs /app/crawler-logs:uid=1001,gid=1001,mode=0755 \
            -v /opt/noda/noda-infra/docker/volumes/ops-logs:/ops-logs:ro \
            -v $PROD_STATIC_ROOT/cdn:/data/blobstore \
            -v /opt/noda/noda-infra/docker/volumes/merchant-submissions:/data/merchant-submissions \
            --memory 512m \
            --memory-reservation 128m \
            --cpus 0.5 \
            --log-driver json-file \
            --log-opt max-size=10m \
            --log-opt max-file=3 \
            --env-file $env_file \
            -e GOMEMLIMIT=450MiB \
            --label com.docker.compose.project=noda-infra \
            --label com.docker.compose.service=noda-api \
            --label noda.service-group=apps \
            --label noda.environment=prod \
            --health-cmd \"wget --quiet --tries=1 --spider http://127.0.0.1:3001/api/health || exit 1\" \
            --health-interval 5s \
            --health-timeout 10s \
            --health-retries 3 \
            --health-start-period 30s \
            $image"
        if ! wait_container_healthy "$next_container" "$((HEALTH_CHECK_MAX_RETRIES * HEALTH_CHECK_INTERVAL))" true true; then
            log_error "蓝绿：新 api 容器（${next_container}）未通过健康门 — 移除新容器，旧容器继续服务"
            remote_exec "docker rm -f $next_container >/dev/null 2>&1 || true"
            return 1
        fi
        remote_exec "docker rm -f $PROD_API_CONTAINER >/dev/null 2>&1 || true"
        remote_exec "docker rename $next_container $PROD_API_CONTAINER"
        log_success "蓝绿：api 切流完成（$next_container → ${PROD_API_CONTAINER}，旧容器已退场）"
    else
        docker rm -f "$PROD_API_CONTAINER" >/dev/null 2>&1 || true
        docker run -d \
            --name "$PROD_API_CONTAINER" \
            --network "$NETWORK_NAME" \
            --network-alias "$PROD_API_CONTAINER" \
            --restart unless-stopped \
            --stop-timeout 30 \
            --security-opt no-new-privileges \
            --cap-drop ALL \
            --read-only \
            --tmpfs /tmp \
            --tmpfs /app/crawl-output:uid=1001,gid=1001,mode=0755 \
            --tmpfs /app/crawler-logs:uid=1001,gid=1001,mode=0755 \
            -v "$PROJECT_ROOT/docker/volumes/ops-logs:/ops-logs:ro" \
            -v "$PROJECT_ROOT/docker/volumes/merchant-submissions:/data/merchant-submissions" \
            --memory 512m \
            --memory-reservation 128m \
            --cpus 0.5 \
            --log-driver json-file \
            --log-opt max-size=10m \
            --log-opt max-file=3 \
            --env-file "$env_file" \
            -e GOMEMLIMIT="450MiB" \
            --label "com.docker.compose.project=noda-infra" \
            --label "com.docker.compose.service=noda-api-prod" \
            --label "noda.service-group=apps" \
            --label noda.environment=prod \
            --health-cmd "wget --quiet --tries=1 --spider http://127.0.0.1:3001/api/health || exit 1" \
            --health-interval 5s \
            --health-timeout 10s \
            --health-retries 3 \
            --health-start-period 30s \
            "$image"
    fi
}

# _start_prod_jobs - 启动 cronjob 调度守护进程容器（2026-09-13 cronjob 集中收口）
# 与 api 同镜像（noda-api:<sha>，含 noda-jobs / noda-crawler 二进制），
# 仅 entrypoint 不同。env 同 api 的 /tmp/prod-api.env（DATABASE_URL/ANTHROPIC/EVENTFINDA/NEARBY_*
# 一应俱全）。snagme env 挂载已随 2026-10-10 v2 清算摘除（镜像已无 snagme 侧二进制/监听）。
# 资源配额：192m/0.25cpu（常驻轻载；抓取子进程短时峰值由 scheduler 互斥串行化）。
# 参数: $1 = mode(remote|local)  $2 = image  $3 = env_file
_start_prod_jobs()
{
    local mode="$1" image="$2" env_file="$3"
    log_info "启动容器: $PROD_JOBS_CONTAINER ($image)"
    if [ "$mode" = "remote" ]; then
        # 同 _start_prod_api：cdn 根属主保障（app(1001) 可写）
        remote_exec "mkdir -p $PROD_STATIC_ROOT/cdn/nearby/crawled $PROD_STATIC_ROOT/cdn/nearby/pool $PROD_STATIC_ROOT/cdn/avatars && chown -R 1001:1001 $PROD_STATIC_ROOT/cdn" >/dev/null 2>&1 || true
        remote_exec "docker rm -f $PROD_JOBS_CONTAINER >/dev/null 2>&1 || true"
        remote_exec "docker run -d \
            --name $PROD_JOBS_CONTAINER \
            --network $NETWORK_NAME \
            --network-alias $PROD_JOBS_CONTAINER \
            --restart always \
            --stop-timeout 30 \
            --security-opt no-new-privileges \
            --cap-drop ALL \
            --read-only \
            --tmpfs /tmp \
            --tmpfs /app/crawl-output:uid=1001,gid=1001,mode=0755 \
            -v $PROD_STATIC_ROOT/cdn:/data/blobstore \
            -v /mnt/mmc1-4/Data/overture:/mnt/mmc1-4/Data/overture:ro \
            --memory 256m \
            --memory-reservation 64m \
            --cpus 0.5 \
            --log-driver json-file \
            --log-opt max-size=5m \
            --log-opt max-file=2 \
            --env-file $env_file \
            --entrypoint /usr/local/bin/noda-jobs \
            --label com.docker.compose.project=noda-infra \
            --label com.docker.compose.service=noda-jobs \
            --label noda.service-group=apps \
            --label noda.environment=prod \
            --health-cmd \"wget --quiet --tries=1 --spider http://127.0.0.1:3016/healthz || exit 1\" \
            --health-interval 5s \
            --health-timeout 10s \
            --health-retries 3 \
            --health-start-period 60s \
            $image"
    else
        docker rm -f "$PROD_JOBS_CONTAINER" >/dev/null 2>&1 || true
        docker run -d \
            --name "$PROD_JOBS_CONTAINER" \
            --network "$NETWORK_NAME" \
            --network-alias "$PROD_JOBS_CONTAINER" \
            --restart unless-stopped \
            --stop-timeout 30 \
            --security-opt no-new-privileges \
            --cap-drop ALL \
            --read-only \
            --tmpfs /tmp \
            --tmpfs /app/crawl-output:uid=1001,gid=1001,mode=0755 \
            -v /mnt/mmc1-4/Data/overture:/mnt/mmc1-4/Data/overture:ro \
            --memory 256m \
            --memory-reservation 64m \
            --cpus 0.5 \
            --log-driver json-file \
            --log-opt max-size=5m \
            --log-opt max-file=2 \
            --env-file "$env_file" \
            --entrypoint /usr/local/bin/noda-jobs \
            --label "com.docker.compose.project=noda-infra" \
            --label "com.docker.compose.service=noda-jobs-prod" \
            --label "noda.service-group=apps" \
            --label noda.environment=prod \
            --health-cmd "wget --quiet --tries=1 --spider http://127.0.0.1:3016/healthz || exit 1" \
            --health-interval 5s \
            --health-timeout 10s \
            --health-retries 3 \
            --health-start-period 60s \
            "$image"
    fi
}

# static：镜像内烘焙 www 静态站；反代配置由卷挂载覆盖
# r4s 实态宿主高位端口 18080/18081/18443（loopback+LAN 绑定；compose r4s overlay
# 里的 8080/8081/8443 已非实态——SERVICE=nginx 自 infra #10 起走本 docker run 块）；
# 别名 noda-infra-nginx 必须保留（cloudflared 与 KEYCLOAK_INTERNAL_URL 引用）；
# compose 服务键为 nginx（infra 栈合并管理）
# 参数: $1 = mode(remote|local)  $2 = image
#       $3 = bluegreen（可选，仅 remote：蓝绿变体——以 ${PROD_STATIC_CONTAINER}-next
#            名启动、不带宿主端口、双别名与正式容器相同、不触碰旧容器；
#            切换编排见 _deploy_prod_static_bluegreen）
_start_prod_static()
{
    local mode="$1" image="$2" variant="${3:-}"
    local config_dir="/opt/noda/noda-infra/config/nginx"
    # 过渡期宿主端口绑高位：旧 noda-infra-nginx 在退役前一直占用 8080/8081/8443，
    # 新 static 先行高位并存（流量经 docker DNS 别名 noda-infra-nginx 分流），
    # 旧 nginx 退役后由运维将宿主端口切到本容器（一次性操作，不在 pipeline 内）。
    # 2026-10-24 收口：绑定只落 loopback+LAN IP（socket 层不对 WAN 开，IPv4/IPv6
    # 皆不可达），配合 r4s fw4 显式 DROP 规则 block-wan-docker-published-ports 兜底；
    # docker 此机为 userland-proxy 模式（无 DNAT），WAN 入站本就被 wan zone REJECT。
    local ports="-p 127.0.0.1:18080:80 -p 192.168.100.1:18080:80 -p 127.0.0.1:18081:81 -p 192.168.100.1:18081:81 -p 127.0.0.1:18443:443 -p 192.168.100.1:18443:443"
    local run_name="$PROD_STATIC_CONTAINER"
    if [ "$mode" != "remote" ]; then
        config_dir="$PROJECT_ROOT/config/nginx"
        # 本地模式不占宿主端口（infra nginx 可能占用 80/81/443），仅容器网络内服务
        ports=""
    fi
    if [ "$mode" = "remote" ] && [ "$variant" = "bluegreen" ]; then
        # issue #13 蓝绿变体：-next 名启动；宿主 1808x 仍被旧容器占用且零真实
        # 消费方（cloudflared 走 docker DNS），不带 -p；双别名与正式容器一致
        # （docker DNS 对两别名返回新旧双 IP，流量双活分流）
        run_name="${PROD_STATIC_CONTAINER}-next"
        ports=""
    fi
    log_info "启动容器: $run_name ($image)"
    if [ "$mode" = "remote" ]; then
        # 普通模式清同名旧容器；蓝绿模式清 -next 残留（旧正式容器不动=回滚保障）
        remote_exec "docker rm -f $run_name >/dev/null 2>&1 || true"
        remote_exec "docker run -d \
            --name $run_name \
            --network $NETWORK_NAME \
            --network-alias $PROD_STATIC_CONTAINER \
            --network-alias noda-infra-nginx \
            --restart always \
            --stop-timeout 30 \
            --security-opt no-new-privileges \
            --cap-drop ALL \
            --cap-add NET_BIND_SERVICE \
            --cap-add CHOWN \
            --cap-add SETGID \
            --cap-add SETUID \
            --read-only \
            --tmpfs /var/cache/nginx \
            --tmpfs /var/run \
            --tmpfs /tmp \
            $ports \
            -v $config_dir/nginx.conf:/etc/nginx/nginx.conf:ro \
            -v $config_dir/conf.d:/etc/nginx/conf.d:ro \
            -v $config_dir/snippets:/etc/nginx/snippets:ro \
            -v $config_dir/ssl:/etc/nginx/ssl:ro \
            -v $config_dir/errors:/etc/nginx/errors:ro \
            -v /opt/noda/noda-infra/docker/volumes/ops-logs:/var/log/rl429:rw \
            -v $PROD_STATIC_ROOT:/var/noda-static:ro \
            --memory 128m \
            --memory-reservation 32m \
            --cpus 2 \
            --log-driver json-file \
            --log-opt max-size=10m \
            --log-opt max-file=3 \
            --label com.docker.compose.project=noda-infra \
            --label com.docker.compose.service=nginx \
            --label noda.service-group=apps \
            --label noda.environment=prod \
            --health-cmd \"wget --quiet --tries=1 --spider --header='Host: auth.noda.co.nz' http://127.0.0.1:81/health || exit 1\" \
            --health-interval 5s \
            --health-timeout 5s \
            --health-retries 3 \
            --health-start-period ${STATIC_HEALTH_START_PERIOD}s \
            $image"
    else
        docker rm -f "$PROD_STATIC_CONTAINER" >/dev/null 2>&1 || true
        # shellcheck disable=SC2086
        docker run -d \
            --name "$PROD_STATIC_CONTAINER" \
            --network "$NETWORK_NAME" \
            --network-alias "$PROD_STATIC_CONTAINER" \
            --network-alias noda-infra-nginx \
            --restart unless-stopped \
            --stop-timeout 30 \
            --security-opt no-new-privileges \
            --cap-drop ALL \
            --cap-add NET_BIND_SERVICE \
            --cap-add CHOWN \
            --cap-add SETGID \
            --cap-add SETUID \
            --read-only \
            --tmpfs /var/cache/nginx \
            --tmpfs /var/run \
            --tmpfs /tmp \
            $ports \
            -v "$config_dir/nginx.conf:/etc/nginx/nginx.conf:ro" \
            -v "$config_dir/conf.d:/etc/nginx/conf.d:ro" \
            -v "$config_dir/snippets:/etc/nginx/snippets:ro" \
            -v "$config_dir/ssl:/etc/nginx/ssl:ro" \
            -v "$config_dir/errors:/etc/nginx/errors:ro" \
            -v "$PROJECT_ROOT/docker/volumes/ops-logs:/var/log/rl429:rw" \
            --memory 128m \
            --memory-reservation 32m \
            --cpus 2 \
            --log-driver json-file \
            --log-opt max-size=10m \
            --log-opt max-file=3 \
            --label "com.docker.compose.project=noda-infra" \
            --label "com.docker.compose.service=nginx" \
            --label "noda.service-group=apps" \
            --label noda.environment=prod \
            --health-cmd "wget --quiet --tries=1 --spider --header='Host: auth.noda.co.nz' http://127.0.0.1:81/health || exit 1" \
            --health-interval 5s \
            --health-timeout 5s \
            --health-retries 3 \
            --health-start-period "${STATIC_HEALTH_START_PERIOD}s" \
            "$image"
    fi
}

# _deploy_prod_static_bluegreen - static 反代容器蓝绿切换（issue #13，2026-11-12）
# SERVICE=nginx 班次 deploy 原为 rm→run recreate（实测 ~7s 502 窗口 ×2，#95 判例），
# 本函数改为蓝绿（对齐 api B4 语义）：
#   ② 清残留 ${PROD_STATIC_CONTAINER}-next（由 _start_prod_static bluegreen 变体执行）
#   ③ 以 -next 名 docker run——run 参数与正式容器完全一致（同卷挂载/资源限制/
#      health-cmd 含 Host/双别名 noda-static-prod + noda-infra-nginx），仅两处差异：
#      名字带 -next、不带宿主端口（1808x 被旧容器占用且零真实消费方——cloudflared
#      经 docker DNS 名 noda-infra-nginx:81 直连容器，host 端口无流量）
#   ④ wait_container_healthy 健康门（120s；双别名期间 docker DNS 新旧双 IP 轮询，
#      旧容器全程在线，切换窗口零停机）
#   ⑤ 健康 → rm 旧正式容器 + rename -next 接管正式名（两步各自校验退出码，
#      任一失败返回 1——本函数经 if ! 调用 errexit 被抑制，不显式检查会打出
#      假成功日志；残留 -next 态漏检的话，下一次部署的预清理会删掉唯一在服务
#      的容器、静默退化为带停机 recreate。失败时 -next 挂双别名继续服务，人工
#      rename 收尾）；不健康 → rm -next 返回失败——旧容器全程未动 = 自动回滚
#      （DNS 回落单 IP，无需调用方介入）
# 参数: $1 = image
# 返回: 0=切换完成；1=启动失败或健康门失败或切流失败（旧容器/新容器仍在服务）
_deploy_prod_static_bluegreen()
{
    local image="$1"
    local next_container="${PROD_STATIC_CONTAINER}-next"
    log_info "蓝绿：启动新 static 容器 $next_container ($image)"
    if ! _start_prod_static remote "$image" bluegreen; then
        log_error "蓝绿：新 static 容器（${next_container}）启动失败 — 移除新容器，旧容器继续服务"
        remote_exec "docker rm -f $next_container >/dev/null 2>&1 || true"
        return 1
    fi
    # 健康门（STATIC_HEALTH_WAIT 缺省 420s：2026-11-27 #1616 判例——新构建
    # nginx 0.25 CPU 下绑定监听实测 ~120s，旧 120s 门临界失败回滚；
    # 2026-12-19 --cpus 2 后解析 23s，门保留作防御纵深）
    if ! wait_container_healthy "$next_container" "$STATIC_HEALTH_WAIT" true true; then
        log_error "蓝绿：新 static 容器（${next_container}）未通过健康门 — 移除新容器，旧容器继续服务（自动回滚）"
        remote_exec "docker rm -f $next_container >/dev/null 2>&1 || true"
        return 1
    fi
    # 切流两步（⑤）：各自校验退出码。旧容器可能本就不存在（重跑 deploy 阶段
    # 等场景）——先探存在再移除，「不存在」不算失败；真失败则新旧双容器均挂
    # 双别名在服务，流量不中断，人工补救后可安全重试
    log_info "蓝绿：移除旧容器 $PROD_STATIC_CONTAINER（$next_container 已挂双别名接管流量）..."
    if remote_exec "docker inspect $PROD_STATIC_CONTAINER >/dev/null 2>&1"; then
        if ! remote_exec "docker rm -f $PROD_STATIC_CONTAINER >/dev/null 2>&1"; then
            log_error "蓝绿：移除旧容器 $PROD_STATIC_CONTAINER 失败 — 旧容器与 $next_container 均挂双别名在服务，流量不中断；人工补救：排查后 docker rm -f $PROD_STATIC_CONTAINER && docker rename $next_container $PROD_STATIC_CONTAINER"
            return 1
        fi
    fi
    log_info "蓝绿：重命名 $next_container → $PROD_STATIC_CONTAINER ..."
    if ! remote_exec "docker rename $next_container $PROD_STATIC_CONTAINER"; then
        log_error "蓝绿：rename $next_container → $PROD_STATIC_CONTAINER 失败 — $next_container 仍挂双别名在服务，流量不中断；人工补救：docker rename $next_container $PROD_STATIC_CONTAINER"
        return 1
    fi
    log_success "蓝绿：static 切流完成（$next_container → ${PROD_STATIC_CONTAINER}，旧容器已退场）"
}

# _stop_new_prod_containers - 失败时清理本次触达的新容器（mode: remote|local）
# S5：容器只剩 api + static + jobs（jobs 与 api 同镜像，随 api 层触达）
_stop_new_prod_containers()
{
    local mode="$1"
    local name
    for name in "$PROD_STATIC_CONTAINER" "$PROD_API_CONTAINER" "$PROD_JOBS_CONTAINER"; do
        # LAYER 过滤：只清理本次部署触达的层（LAYER=api 时不得误杀在线 web 容器）
        case "$name" in
            "$PROD_API_CONTAINER") _layer_want_api || continue ;;
            "$PROD_JOBS_CONTAINER") _layer_want_api || continue ;;
            *)                     _layer_want_web || continue ;;
        esac
        if [ "$mode" = "remote" ]; then
            remote_exec "docker stop -t 10 $name >/dev/null 2>&1 || true"
            remote_exec "docker rm -f $name >/dev/null 2>&1 || true"
        else
            docker stop -t 10 "$name" >/dev/null 2>&1 || true
            docker rm -f "$name" >/dev/null 2>&1 || true
        fi
    done
}

# _rollback_jobs_container - 仅回滚 jobs 调度守护进程容器（api/static 完全不动）
# 复用 noda-api:rollback 锚点镜像（与 _tag_rollback_anchors 同源——jobs 与 api
# 同镜像）。返回 0 = 回滚容器已启动；1 = 无锚点/启动失败（容器缺失，需人工拉起）。
# 参数: $1 = mode(remote|local)
_rollback_jobs_container()
{
    local mode="$1"
    if [ "$mode" = "remote" ]; then
        if ! remote_exec "docker image inspect noda-api:rollback >/dev/null 2>&1"; then
            log_warn "无 noda-api:rollback 锚点，jobs 容器保持清理状态（需人工拉起）"
            return 1
        fi
        _start_prod_jobs remote "noda-api:rollback" "/tmp/prod-api.env"
    else
        if ! docker image inspect "noda-api:rollback" >/dev/null 2>&1; then
            log_warn "无 noda-api:rollback 锚点，jobs 容器保持清理状态（需人工拉起）"
            return 1
        fi
        local env_file rc
        if env_file=$(prepare_prod_api_env_file); then
            _start_prod_jobs local "noda-api:rollback" "$env_file"
            rc=$?
            rm -f "$env_file"
            return $rc
        fi
        log_warn "env 生成失败，跳过 jobs 回滚"
        return 1
    fi
}

# _tag_rollback_anchors - 切换前给当前 prod 容器在用镜像打 rollback 锚点（2026-09-13）
# 容器替换是破坏性的（docker rm -f 旧容器 → 启新容器），旧版回滚依赖的 legacy
# 单容器已被停止容器清理（24h 保留）吃掉——健康检查失败曾致 prod 502 需手工救火。
# 现在切换前对每个触达层 docker tag 当前镜像为 <repo>:rollback（镜像不复制只贴标签），
# 失败路径 _rollback_prod_containers 用锚点镜像原地重建。首次部署无锚点 → 降级为仅清理。
# 参数: $1 = mode(remote|local)
_tag_rollback_anchors()
{
    local mode="$1"
    local container repo image
    for repo in noda-api noda-static; do
        case "$repo" in
            noda-api)    _layer_want_api || continue ; container="$PROD_API_CONTAINER" ;;
            noda-static) _layer_want_web || continue ; container="$PROD_STATIC_CONTAINER" ;;
        esac
        if [ "$mode" = "remote" ]; then
            image=$(remote_exec "docker inspect -f '{{.Config.Image}}' $container 2>/dev/null" 2>/dev/null | tr -d '\r' | head -1)
            if [ -n "$image" ] && remote_exec "docker image inspect $image >/dev/null 2>&1"; then
                if remote_exec "docker tag $image ${repo}:rollback"; then
                    log_info "回滚锚点已打: ${repo}:rollback <- $image"
                fi
            else
                log_warn "无回滚锚点可打: $container 不在运行（首次部署?）"
            fi
        else
            image=$(docker inspect -f '{{.Config.Image}}' "$container" 2>/dev/null || true)
            if [ -n "$image" ] && docker image inspect "$image" >/dev/null 2>&1; then
                docker tag "$image" "${repo}:rollback" && log_info "回滚锚点已打: ${repo}:rollback <- $image"
            else
                log_warn "无回滚锚点可打: $container 不在运行（首次部署?）"
            fi
        fi
    done
}

# _rollback_prod_containers - 部署失败时回滚到 rollback 锚点镜像（2026-09-13）
# 先清掉本层新容器，再对每个触达层用锚点镜像原地重建（api 回滚复用本次写入
# r4s 的 /tmp/prod-api.env——env 模板同构，新旧版本兼容），任一层无锚点则该层
# 保持清理后状态（首次部署场景）。最后 reload nginx；回滚容器 healthy 为尽力
# 等待——锚点镜像都起不来属环境级故障，保留现场交人工。
# 参数: $1 = mode(remote|local)
_rollback_prod_containers()
{
    local mode="$1"
    local health_timeout="$((HEALTH_CHECK_MAX_RETRIES * HEALTH_CHECK_INTERVAL))"
    local repo container
    _stop_new_prod_containers "$mode"
    for repo in noda-api noda-static; do
        case "$repo" in
            noda-api)    _layer_want_api || continue ; container="$PROD_API_CONTAINER" ;;
            noda-static) _layer_want_web || continue ; container="$PROD_STATIC_CONTAINER" ;;
        esac
        if [ "$mode" = "remote" ]; then
            if remote_exec "docker image inspect ${repo}:rollback >/dev/null 2>&1"; then
                log_warn "回滚 ${container} -> ${repo}:rollback"
                case "$repo" in
                    noda-api)
                        _start_prod_api remote "${repo}:rollback" "/tmp/prod-api.env" || true
                        # jobs 守护进程与 api 同镜像同 env，随锚点一并回滚
                        _start_prod_jobs remote "${repo}:rollback" "/tmp/prod-api.env" || true ;;
                    noda-static) _start_prod_static remote "${repo}:rollback" || true ;;
                esac
            else
                log_warn "无 ${repo}:rollback 锚点（首次部署?），该层保持清理后状态"
            fi
        else
            if docker image inspect "${repo}:rollback" >/dev/null 2>&1; then
                log_warn "回滚 ${container} -> ${repo}:rollback"
                case "$repo" in
                    noda-api)
                        # 本地模式 env 临时文件可能已随失败路径清理——重新生成
                        local env_file
                        if env_file=$(prepare_prod_api_env_file); then
                            _start_prod_api local "${repo}:rollback" "$env_file" || true
                            _start_prod_jobs local "${repo}:rollback" "$env_file" || true
                            rm -f "$env_file"
                        else
                            log_warn "env 生成失败，跳过 api 回滚"
                        fi
                        ;;
                    noda-static) _start_prod_static local "${repo}:rollback" || true ;;
                esac
            else
                log_warn "无 ${repo}:rollback 锚点（首次部署?），该层保持清理后状态"
            fi
        fi
    done
    # 尽力等待回滚容器 healthy（失败不阻塞返回——日志可见，人工兜底）
    if [ "$mode" = "remote" ]; then
        _layer_want_api && { wait_container_healthy "$PROD_API_CONTAINER" "$health_timeout" true true || log_warn "回滚 api 容器未 healthy，请人工检查"; } || true
        _layer_want_api && { wait_container_healthy "$PROD_JOBS_CONTAINER" "$health_timeout" true true || log_warn "回滚 jobs 容器未 healthy，请人工检查（cronjob 不可用）"; } || true
        _layer_want_web && { wait_container_healthy "$PROD_STATIC_CONTAINER" "$health_timeout" true true || log_warn "回滚 static 容器未 healthy，请人工检查"; } || true
    else
        _layer_want_api && { wait_container_healthy "$PROD_API_CONTAINER" "$health_timeout" || log_warn "回滚 api 容器未 healthy，请人工检查"; } || true
        _layer_want_api && { wait_container_healthy "$PROD_JOBS_CONTAINER" "$health_timeout" || log_warn "回滚 jobs 容器未 healthy，请人工检查（cronjob 不可用）"; } || true
        _layer_want_web && { wait_container_healthy "$PROD_STATIC_CONTAINER" "$health_timeout" || log_warn "回滚 static 容器未 healthy，请人工检查"; } || true
    fi
    reload_nginx || true
    log_warn "已回滚到 rollback 锚点镜像（上一发布版本）"
}

# ============================================
# 函数: pipeline_deploy_prod
# ============================================
# 生产环境双容器部署（三容器拆分 2026-09 → S5 frontend 退役 2026-09-12）：
#   传镜像（api/static 按 LAYER）→ 打 rollback 锚点 → 依序启新容器 → 各自健康检查
#   → reload nginx 切流
# 安全措施：
#   - 镜像成功落地 r4s 前绝不动旧容器（传输失败旧容器全程未动）
#   - 切换前 docker tag 当前镜像为 <repo>:rollback（legacy 容器已被 24h 清理吃掉，
#     旧版"docker start legacy"回滚路径死亡——2026-09-13 改为锚点镜像原地重建）
#   - 任一新容器启动/健康检查失败 → _rollback_prod_containers 自动回上一版本
# 参数: $1 = GIT_SHA
pipeline_deploy_prod_inner()
{
    local git_sha="$1"
    LAYER_FILTER="${LAYER_FILTER:-all}"
    local api_image="noda-api:${git_sha}"
    local static_image="noda-static:${git_sha}"

    disk_snapshot "部署前"

    log_info "生产环境部署（LAYER=${LAYER_FILTER}）: $PROD_API_CONTAINER + $PROD_STATIC_CONTAINER ($git_sha)"

    if [ "$DEPLOY_TARGET" = "r4s" ]; then
        # r4s 远程部署模式：registry 增量传输（流式，内存占用低）——旧容器全程
        # 保持服务直到新容器 healthy。内存护栏保留为观测项（低于阈值仅告警）。
        local free_mb
        free_mb=$(_r4s_mem_available_mb)
        if [ -n "$free_mb" ] && [ "$free_mb" -lt "${TRANSFER_FIRST_MIN_FREE_MB:-1024}" ]; then
            log_warn "r4s 可用内存 ${free_mb}MB 偏低——传输与容器重建可能变慢，请关注"
        fi

        # 传输镜像（按 LAYER 裁剪；r4s 增量拉层落盘）
        log_info "r4s 远程部署模式：传输镜像到 r4s（LAYER=${LAYER_FILTER:-all}）..."
        local img
        local transfer_list=()
        if _layer_want_api; then transfer_list+=("$api_image"); fi
        if _layer_want_web; then transfer_list+=("$static_image"); fi
        for img in "${transfer_list[@]}"; do
            if ! transfer_image "$img" "$img"; then
                log_error "镜像传输失败: ${img}（旧容器未受影响，线上继续服务）"
                return 1
            fi
        done

        # 切换不变式：本次部署的镜像必须确认落地 r4s，才允许动旧容器
        for img in "${transfer_list[@]}"; do
            if ! remote_exec "docker image inspect $img >/dev/null 2>&1"; then
                log_error "镜像 $img 未在 r4s 落地（pull 未完成），保持旧容器服务，中止切换"
                return 1
            fi
        done

        # 准备 env 文件（api；S5 起 static 容器纯 nginx 无需 env）
        local tmp_api_env=""
        if _layer_want_api; then
            tmp_api_env=$(prepare_prod_api_env_file) || return 1
        fi
        log_info "传输 env 文件到 r4s..."
        if [ -n "$tmp_api_env" ]; then
            cat "$tmp_api_env" | remote_exec "cat > /tmp/prod-api.env && chmod 600 /tmp/prod-api.env"
        fi
        rm -f "$tmp_api_env"

        # 切换前打回滚锚点（破坏性替换的最后退路，见 _tag_rollback_anchors）
        _tag_rollback_anchors remote

        # 依序启动本层容器（api → static；未触达层保持原容器不动）
        # 任一失败：_rollback_prod_containers 用锚点镜像原地重建上一版本
        if _layer_want_api && ! _start_prod_api remote "$api_image" "/tmp/prod-api.env"; then
            log_error "api 容器启动失败 — 自动回滚"
            _rollback_prod_containers remote
            return 1
        fi
        if _layer_want_web && ! _start_prod_static remote "$static_image"; then
            log_error "static 容器启动失败 — 自动回滚"
            _rollback_prod_containers remote
            return 1
        fi

        # jobs 调度守护进程（cronjob 集中收口，2026-09-13）：与 api 同镜像不同
        # entrypoint。非用户面服务——启动/健康失败只回滚自身并判发版失败，
        # 不拖累已切换的 api/static（cronjob 可用性是硬要求，静默缺失不可接受）
        local jobs_failed=0
        if _layer_want_api && ! _start_prod_jobs remote "$api_image" "/tmp/prod-api.env"; then
            log_error "jobs 容器启动失败 — 仅回滚 jobs 容器（api/static 不受影响）"
            _rollback_jobs_container remote || true
            jobs_failed=1
        fi

        # 健康检查（各自容器内探测，远程）
        log_info "等待容器健康检查（r4s 远程）..."
        local health_timeout="$((HEALTH_CHECK_MAX_RETRIES * HEALTH_CHECK_INTERVAL))"
        if _layer_want_api && ! wait_container_healthy "$PROD_API_CONTAINER" "$health_timeout" true true; then
            log_error "api 容器健康检查失败 — 自动回滚"
            _rollback_prod_containers remote
            return 1
        fi
        # static 健康等待用 STATIC_HEALTH_WAIT（缺省 420s ≥ start-period 240s）——
        # 2026-11-27 #1628 判例：health_timeout(120s) < start-period(240s)，新 nginx
        # 健康位还在 starting 就判超时→误回滚（#1616 blue-green 同判例已修，直发路径
        # 此处补齐同口径）
        if _layer_want_web && ! wait_container_healthy "$PROD_STATIC_CONTAINER" "$STATIC_HEALTH_WAIT" true true; then
            log_error "static 容器健康检查失败 — 自动回滚"
            _rollback_prod_containers remote
            return 1
        fi
        if [ "$jobs_failed" = 0 ] && _layer_want_api && ! wait_container_healthy "$PROD_JOBS_CONTAINER" "$health_timeout" true true; then
            log_error "jobs 容器健康检查失败 — 仅回滚 jobs 容器（api/static 不受影响）"
            _rollback_jobs_container remote || true
            jobs_failed=1
        fi

        # 全部 healthy：reload nginx 切流（upstream 指向新容器）
        reload_nginx

        # 发布后统一清理：Mac+r4s 镜像保留、registry retention+GC（失败不回滚部署）
        pipeline_post_publish_cleanup

        if [ "$jobs_failed" = 1 ]; then
            log_error "生产部署完成但 jobs 容器未能拉起（已回滚上一版本镜像）——cronjob 不可用，请人工检查"
            return 1
        fi
        log_success "生产环境部署完成（r4s）: $PROD_API_CONTAINER + $PROD_JOBS_CONTAINER + $PROD_STATIC_CONTAINER ($git_sha)"
    else
        # 本地模式（Mac）

        # 准备 env 文件（api）
        local tmp_api_env=""
        if _layer_want_api; then
            tmp_api_env=$(prepare_prod_api_env_file) || return 1
        fi

        # 切换前打回滚锚点
        _tag_rollback_anchors local

        # 依序启动本层容器
        if _layer_want_api && ! _start_prod_api local "$api_image" "$tmp_api_env"; then
            log_error "api 容器启动失败（本地模式）— 自动回滚"
            _rollback_prod_containers local
            rm -f "$tmp_api_env"
            return 1
        fi
        if _layer_want_web && ! _start_prod_static local "$static_image"; then
            log_error "static 容器启动失败（本地模式）— 自动回滚"
            _rollback_prod_containers local
            rm -f "$tmp_api_env"
            return 1
        fi

        # jobs 调度守护进程（同 api 镜像）
        local jobs_failed=0
        if _layer_want_api && ! _start_prod_jobs local "$api_image" "$tmp_api_env"; then
            log_error "jobs 容器启动失败（本地模式）— 仅回滚 jobs 容器"
            _rollback_jobs_container local || true
            jobs_failed=1
        fi

        rm -f "$tmp_api_env"

        # reload 反代刷新 DNS 缓存（容器重建后 IP 会变）
        reload_nginx || true

        # 健康检查
        log_info "等待容器健康检查（本地模式）..."
        local health_timeout="$((HEALTH_CHECK_MAX_RETRIES * HEALTH_CHECK_INTERVAL))"
        if _layer_want_api && ! wait_container_healthy "$PROD_API_CONTAINER" "$health_timeout"; then
            log_error "api 容器健康检查失败（本地模式）— 自动回滚"
            _rollback_prod_containers local
            return 1
        fi
        if _layer_want_web && ! wait_container_healthy "$PROD_STATIC_CONTAINER" "$health_timeout"; then
            log_error "static 容器健康检查失败（本地模式）— 自动回滚"
            _rollback_prod_containers local
            return 1
        fi
        if [ "$jobs_failed" = 0 ] && _layer_want_api && ! wait_container_healthy "$PROD_JOBS_CONTAINER" "$health_timeout"; then
            log_error "jobs 容器健康检查失败（本地模式）— 仅回滚 jobs 容器"
            _rollback_jobs_container local || true
            jobs_failed=1
        fi

        # 发布后统一清理（本地模式：Mac 镜像保留 + registry；失败不回滚部署）
        pipeline_post_publish_cleanup

        if [ "$jobs_failed" = 1 ]; then
            log_error "生产部署完成但 jobs 容器未能拉起（已回滚上一版本镜像）——cronjob 不可用，请人工检查"
            return 1
        fi
        log_success "生产环境部署完成: $PROD_API_CONTAINER + $PROD_JOBS_CONTAINER + $PROD_STATIC_CONTAINER ($git_sha)"
    fi
}

# ============================================
# 内部函数: _prepare_env_file
# ============================================
# 通用 env 模板渲染：envsubst 替换 ${VAR} 后写临时文件（600 权限）
# 参数: $1 = 模板路径  $2 = 输出路径  $3 = envsubst 变量清单
_prepare_env_file()
{
    local env_template="$1" tmp_file="$2" vars="$3"
    if [ ! -f "$env_template" ]; then
        log_error "env 模板文件不存在: $env_template"
        return 1
    fi
    envsubst "$vars" <"$env_template" >"$tmp_file"
    chmod 600 "$tmp_file"
}

# ============================================
# 函数: prepare_prod_api_env_file
# ============================================
# 生成 prod api env 文件（S5：frontend env 随 Node 容器退役删除）
#   api      → env-noda-api.env       → r4s /tmp/prod-api.env
# 返回: 临时 env 文件路径（通过 echo 输出）
prepare_prod_api_env_file()
{
    local tmp_file="/tmp/noda-api-prod.env.$$"
    _prepare_env_file \
        "$PROJECT_ROOT/docker/env-noda-api.env" \
        "$tmp_file" \
        '${NODA_DISABLED_JOBS} ${POSTGRES_USER} ${POSTGRES_PASSWORD} ${RESEND_API_KEY} ${RESEND_WEBHOOK_SECRET} ${AFFILIATE_MATCH_HOSTS} ${AFFILIATE_REDIRECT_TMPL} ${RENEWAL_TOKEN_SECRET} ${ANTHROPIC_AUTH_TOKEN} ${ANTHROPIC_BASE_URL} ${ANTHROPIC_API_KEY} ${ANTHROPIC_MODEL} ${ANTHROPIC_MAX_TOKENS} ${ANTHROPIC_FALLBACK_AUTH_TOKEN} ${ANTHROPIC_FALLBACK_BASE_URL} ${ANTHROPIC_FALLBACK_API_KEY} ${ANTHROPIC_FALLBACK_MODEL} ${TOKEN_SECRET} ${EMAIL_SERVICE_API_KEY} ${STRIPE_SECRET_KEY} ${STRIPE_WEBHOOK_SECRET} ${STRIPE_PRICE_DEEP_READ} ${EVENTFINDA_API_HOST} ${EVENTFINDA_API_USERNAME} ${EVENTFINDA_API_PASSWORD} ${GOOGLE_OAUTH_CLIENT_ID} ${GOOGLE_OAUTH_CLIENT_SECRET} ${WECHAT_OAUTH_CLIENT_ID} ${WECHAT_OAUTH_CLIENT_SECRET} ${FACEBOOK_OAUTH_CLIENT_ID} ${FACEBOOK_OAUTH_CLIENT_SECRET} ${APPLE_OAUTH_CLIENT_ID} ${X_OAUTH_CLIENT_ID} ${X_OAUTH_CLIENT_SECRET} ${AUTH_STATE_SECRET} ${COMMENT_SERVICE_KEY} ${S3_ENDPOINT} ${S3_ACCESS_KEY} ${S3_SECRET_KEY} ${TELEGRAM_BOT_TOKEN} ${TELEGRAM_CHAT_ID} ${AFFILIATE_VIATOR_MATCH_HOSTS} ${AFFILIATE_VIATOR_REDIRECT_TMPL} ${NEWSLETTER_TOKEN_SECRET} ${NEARBY_PUSH_VAPID_PUBLIC_KEY} ${NEARBY_PUSH_VAPID_PRIVATE_KEY} ${GSC_SA_KEY_JSON} ${NEARBY_WIKI_ENABLED} ${NEARBY_WIKI_FACTS_LIMIT} ${WIKI_FETCH_TOKEN} ${MERCHANT_SUBMISSIONS_SALT} ${ADSENSE_OAUTH_ADC_JSON} ${ADSENSE_QUOTA_PROJECT} ${GOOGLE_MAPS_EMBED_KEY}' \
        || return 1
    echo "$tmp_file"
}

# pipeline_purge_cdn - 调用 Cloudflare API 清除 CDN 缓存
# 环境变量（由 Jenkins withCredentials 注入）：
#   CF_API_TOKEN - Cloudflare API Token
#   CF_ZONE_ID   - Cloudflare Zone ID
# 返回：0=成功或跳过（永远不阻止部署，per D-09）
pipeline_purge_cdn()
{
    # 凭据缺失时跳过（D-11）
    if [ -z "${CF_API_TOKEN:-}" ] || [ -z "${CF_ZONE_ID:-}" ]; then
        log_warn "Cloudflare 凭据未配置，跳过 CDN 缓存清除"
        return 0
    fi

    log_info "清除 CDN 缓存 (zone: $CF_ZONE_ID)..."

    # 使用临时文件传递 JSON body，避免凭据出现在命令行参数中
    local tmp_body
    tmp_body=$(mktemp)
    echo '{"purge_everything":true}' >"$tmp_body"

    local http_code
    http_code=$(curl -s -o /dev/null -w "%{http_code}" \
        -X POST "https://api.cloudflare.com/client/v4/zones/${CF_ZONE_ID}/purge_cache" \
        -H "Authorization: Bearer ${CF_API_TOKEN}" \
        -H "Content-Type: application/json" \
        -d @"$tmp_body" \
        --connect-timeout 10 \
        --max-time 30 2>/dev/null) || true

    rm -f "$tmp_body"

    if [ "$http_code" = "200" ]; then
        log_success "CDN 缓存清除完成"
    else
        # D-09: 失败不阻止部署
        log_error "CDN 缓存清除失败 (HTTP ${http_code:-timeout})，不影响部署"
    fi

    return 0
}

# pipeline_purge_cdn_urls - 按产品精准清除 CDN 入口 URL（purge_everything 的替代路径）
# 背景：全域 purge 会把同 zone 下所有产品的边缘缓存全部打掉——单产品发布后
#   其它产品的缓存无谓失效、回源放大。改为只清本产品入口 URL。
# 清单选型（每产品 1-6 个）：HTML 壳入口（首页/列表页）+ 健康端点。静态发布链路
#   HTML 本身 no-cache（桶发布注释：HTML no-cache，浏览器与 CF 均不缓存陈旧壳），
#   但边缘仍可能缓存非 HTML 来源的响应（301 跳转、API GET、历史 404），入口 URL
#   精准 purge 兜底这些情况——数量少、单次请求成本近零。
#   各产品清单与 pipeline_verify_product 的 E2E 探针域名口径一致（www 探规范域）。
# CF API v4 zones/{zone_id}/purge_cache: {"files":[...]} 单次最多 30 个 URL——
#   本表每产品上限 6 个，一次请求即可，无需分批。
# 环境变量（由 Jenkins withCredentials 注入，同 pipeline_purge_cdn）：
#   CF_API_TOKEN - Cloudflare API Token
#   CF_ZONE_ID   - Cloudflare Zone ID
# 参数: $1 = 产品名（www/admin/nearby/auth/comment）
# 返回: 0=成功或跳过（永远不阻止部署，per D-09/D-11，语义同 pipeline_purge_cdn）
pipeline_purge_cdn_urls()
{
    local product="$1"
    local urls=""

    # 入口 URL 表（与 _static_product_config 的产品维度对齐；注释一行说明选型理由）
    case "$product" in
        www)
            # 规范域首页 + zh/zh-TW 目录壳（www 301 → noda.co.nz，与 verify 一样只探规范域；
            # 2026-10-11 尾斜杠一致性（9a805b6 F5/F7）后 canonical=无斜杠，/zh/ 会 301）
            urls="https://noda.co.nz/
https://noda.co.nz/zh
https://noda.co.nz/zh-TW"
            ;;
        admin)
            # 登录页壳（发布哨兵 out/login.html）+ 登录后落地 dashboard 壳
            # + snagme 看板壳（2026-09-13 集成，out/snagme.html）
            urls="https://admin.noda.co.nz/login
https://admin.noda.co.nz/dashboard
https://admin.noda.co.nz/snagme"
            ;;
        nearby)
            # 2026-10-10 晚复盘：apex HTML 是 no-cache（cf-cache-status=DYNAMIC），清 HTML 等于空操作；
            # 真正被 CF 长缓存的只有 cdn host 静态资产——上线日 hero/favicon 全系旧图事故根因
            # （新构建同路径替换图片文件、无版本参数，边缘一直回旧对象，靠 purge_everything 收场）。
            # 故基线表改为 cdn 图片全量（icon-192 无参与 ?v=4 两键都清）；派生 HTML 追加在后，
            # cap 30 截断时先保图片（HTML 不需要清）。
            urls="https://cdn.noda.co.nz/sites/nearby/images/og.png
https://cdn.noda.co.nz/sites/nearby/images/banner/hero.webp
https://cdn.noda.co.nz/sites/nearby/images/banner/city-auckland.webp
https://cdn.noda.co.nz/sites/nearby/images/banner/city-christchurch.webp
https://cdn.noda.co.nz/sites/nearby/images/banner/city-dunedin.webp
https://cdn.noda.co.nz/sites/nearby/images/banner/city-hamilton.webp
https://cdn.noda.co.nz/sites/nearby/images/banner/city-queenstown.webp
https://cdn.noda.co.nz/sites/nearby/images/banner/city-wellington.webp
https://cdn.noda.co.nz/sites/nearby/images/banner/city-tauranga.webp
https://cdn.noda.co.nz/sites/nearby/images/cards/default-event.webp
https://cdn.noda.co.nz/sites/nearby/images/cards/default-news.webp
https://cdn.noda.co.nz/sites/nearby/images/cards/default-opening.webp
https://cdn.noda.co.nz/sites/nearby/images/cards/default-place.webp
https://cdn.noda.co.nz/sites/nearby/images/illustrations/empty-area.webp
https://cdn.noda.co.nz/sites/nearby/images/logo/mark.png
https://cdn.noda.co.nz/sites/nearby/images/favicon/icon-192.png
https://cdn.noda.co.nz/sites/nearby/images/favicon/icon-192.png?v=4
https://cdn.noda.co.nz/sites/nearby/images/favicon/icon-512.png
https://cdn.noda.co.nz/sites/nearby/images/favicon/apple-touch-icon.png
https://cdn.noda.co.nz/sites/nearby/apple-touch-icon.png
https://cdn.noda.co.nz/sites/nearby/favicon.ico"
            ;;
        auth)
            # defaultLocale=zh 无前缀：/login /register 即 zh 壳的两个认证入口
            urls="https://auth.noda.co.nz/login
https://auth.noda.co.nz/register"
            ;;
        comment)
            # 唯一静态占位页壳（其余路径走 Go commentapi 动态响应，不在桶上）
            urls="https://comments.noda.co.nz/admin"
            ;;
        *)
            # D-09: 未知产品不阻止部署（打错日志提示修正 _static_product_config 同款清单）
            # ${product} 花括号形式：紧随全角括号时 bash 3.2/C locale 会把多字节字节并入变量名
            log_error "未知产品: ${product}（可选 class/www/admin/nearby/auth/comment），跳过 CDN URL 精准清除"
            return 0
            ;;
    esac

    # 自动派生（2026-09-13）：扫描本构建产物 out/ 顶层 HTML 入口并入列表——
    # 产品新增 locale/入口页时不再需要手动同步上面的基线表。
    # 规则：out/*.html 与 out/<dir>/index.html（depth<=2）→ URL（index.html → /，
    # <dir>/index.html → /<dir>/，其余去 .html）；去重、cap 30（CF 单请求上限）。
    _static_product_config "$product" 2>/dev/null || true
    local out_dir="${NODA_APPS_DIR:-$PROJECT_ROOT/noda-apps}/${STATIC_WEB_DIR:-}/out"
    if [ -d "$out_dir" ]; then
        local base_host=""
        case "$product" in
            class)   base_host="https://class.noda.co.nz" ;;
            www)     base_host="https://noda.co.nz" ;;
            admin)   base_host="https://admin.noda.co.nz" ;;
            nearby)  base_host="https://noda.co.nz" ;;
            auth)    base_host="https://auth.noda.co.nz" ;;
            comment) base_host="https://comments.noda.co.nz" ;;
        esac
        if [ -n "$base_host" ]; then
            local f rel url _purge_list
            _purge_list=$(mktemp /tmp/noda-purge-urls.XXXXXX)
            find "$out_dir" -maxdepth 2 -name '*.html' -type f | sort >"$_purge_list"
            while IFS= read -r f; do
                rel="${f#"$out_dir"/}"
                case "$rel" in
                    index.html)      url="$base_host/" ;;
                    */index.html)    url="$base_host/${rel%/index.html}/" ;;
                    *.html)          url="$base_host/${rel%.html}" ;;
                    *)               continue ;;
                esac
                case "
$urls
" in *"
$url
"*) continue ;; esac
                urls="$urls
$url"
            done <"$_purge_list"
            rm -f "$_purge_list"
            # （find 结果经临时文件读取——POSIX 模式禁进程替换，同 build-args 教训）
            # cap 30（CF purge files 单请求上限），超出时优先保留基线表 + 字序靠前的入口
            urls=$(printf '%s\n' "$urls" | grep . | head -30)
            log_info "purge URL 列表（基线表 + 产物派生）: $(printf '%s\n' "$urls" | grep -c .) 个"
        fi
    else
        log_info "产物 out/ 不存在（本机无本次构建产物?），仅用基线 URL 表"
    fi

    # 凭据缺失时跳过（D-11，同 pipeline_purge_cdn）
    if [ -z "${CF_API_TOKEN:-}" ] || [ -z "${CF_ZONE_ID:-}" ]; then
        log_warn "Cloudflare 凭据未配置，跳过 CDN 入口 URL 清除 ($product)"
        return 0
    fi

    log_info "精准清除 CDN 入口 URL (product: $product, zone: $CF_ZONE_ID, $(printf '%s\n' "$urls" | grep -c .) 个)..."

    # 换行分隔的 URL 列表 → {"files":[...]} JSON（here-doc 而非管道：while 不进子 shell；
    # 临时文件传 body，与 pipeline_purge_cdn 同约定）
    local tmp_body
    tmp_body=$(mktemp)
    {
        printf '{"files":['
        local _sep="" _url
        while IFS= read -r _url; do
            [ -z "$_url" ] && continue
            printf '%s"%s"' "$_sep" "$_url"
            _sep=","
        done <<EOF
$urls
EOF
        printf ']}'
    } >"$tmp_body"

    local http_code
    http_code=$(curl -s -o /dev/null -w "%{http_code}" \
        -X POST "https://api.cloudflare.com/client/v4/zones/${CF_ZONE_ID}/purge_cache" \
        -H "Authorization: Bearer ${CF_API_TOKEN}" \
        -H "Content-Type: application/json" \
        -d @"$tmp_body" \
        --connect-timeout 10 \
        --max-time 30 2>/dev/null) || true

    rm -f "$tmp_body"

    if [ "$http_code" = "200" ]; then
        log_success "CDN 入口 URL 清除完成 ($product)"
    else
        # D-09: 失败不阻止部署
        log_error "CDN 入口 URL 清除失败 (HTTP ${http_code:-timeout})，不影响部署 ($product)"
    fi

    # ---- 变更长缓存资产补清（#37 营地4 教训）----
    # 入口 URL 精准清不覆盖「同路径换内容」的长缓存资产（public/ 图片等，
    # Cache-Control 长）：2026-10-10 与 2026-10-24 两次图片陈旧缓存事故同
    # 根因。按 git diff 上次成功提交→HEAD 的该产品 public/ 清单补清，30/批
    # 分次请求（CF purge files 上限 30/次），上限 600 URL 防失控。HTML 本身
    # no-cache 无需在此清。
    local domain assets_root
    case "$product" in
        class) domain="class.noda.co.nz"; assets_root="class/web/public" ;;
        nearby) domain="noda.co.nz"; assets_root="nearby/web/public" ;;
        *) domain="" ;;
    esac
    if [ -n "$domain" ] && [ -n "${WORKSPACE:-}" ] && [ -d "$WORKSPACE/noda-apps" ]; then
        local base_ref=""
        if [ -n "${GIT_PREVIOUS_SUCCESSFUL_COMMIT:-}" ] \
            && git -C "$WORKSPACE/noda-apps" cat-file -e "${GIT_PREVIOUS_SUCCESSFUL_COMMIT}^{commit}" 2>/dev/null; then
            base_ref="$GIT_PREVIOUS_SUCCESSFUL_COMMIT"
        else
            base_ref="$(git -C "$WORKSPACE/noda-apps" rev-parse HEAD~1 2>/dev/null)" || base_ref=""
        fi
        if [ -n "$base_ref" ]; then
            local changed f i
            changed="$(git -C "$WORKSPACE/noda-apps" diff --name-only "$base_ref" HEAD -- "${assets_root}/" 2>/dev/null | head -600)"
            if [ -n "$changed" ]; then
                log_info "补清变更静态资产 (product: $product, base: ${base_ref:0:8}, $(printf '%s\n' "$changed" | grep -c .) 个)..."
                i=0
                while IFS= read -r f; do
                    [ -z "$f" ] && continue
                    if [ $((i % 30)) -eq 0 ]; then
                        rm -f "$tmp_body"
                        tmp_body="$(mktemp)"
                        printf '{"files":[' >"$tmp_body"
                        _purge_sep=""
                    fi
                    printf '%s"https://%s/%s"' "$_purge_sep" "$domain" "${f#${assets_root}/}" >>"$tmp_body"
                    _purge_sep=","
                    i=$((i + 1))
                    if [ $((i % 30)) -eq 0 ]; then
                        printf ']}' >>"$tmp_body"
                        http_code="$(curl -s -o /dev/null -w '%{http_code}' \
                            -X POST "https://api.cloudflare.com/client/v4/zones/${CF_ZONE_ID}/purge_cache" \
                            -H "Authorization: Bearer ${CF_API_TOKEN}" \
                            -H "Content-Type: application/json" \
                            -d @"$tmp_body" \
                            --connect-timeout 10 \
                            --max-time 30 2>/dev/null)" || true
                        if [ "$http_code" = "200" ]; then
                            log_info "  资产批次清缓存 OK（累计 ${i}）"
                        else
                            log_error "  资产批次清缓存失败 (HTTP ${http_code:-timeout})，不影响部署"
                        fi
                    fi
                done <<EOF
$changed
EOF
                # 尾批（不足 30 的余量）
                if [ $((i % 30)) -ne 0 ] && [ -f "$tmp_body" ]; then
                    printf ']}' >>"$tmp_body"
                    http_code="$(curl -s -o /dev/null -w '%{http_code}' \
                        -X POST "https://api.cloudflare.com/client/v4/zones/${CF_ZONE_ID}/purge_cache" \
                        -H "Authorization: Bearer ${CF_API_TOKEN}" \
                        -H "Content-Type: application/json" \
                        -d @"$tmp_body" \
                        --connect-timeout 10 \
                        --max-time 30 2>/dev/null)" || true
                    if [ "$http_code" = "200" ]; then
                        log_info "  资产尾批清缓存 OK（共 ${i}）"
                    else
                        log_error "  资产尾批清缓存失败 (HTTP ${http_code:-timeout})，不影响部署"
                    fi
                fi
                rm -f "$tmp_body"
            fi
        fi
    fi
    unset _purge_sep

    # ---- nearby pool/ 前缀级补清（#784，2026-12-26）----
    # 构建期生成、不入 git 的 nearby/web/public/images/nearby/pool（228 美食插画
    # + 153 场景卡 + 153 分享图 + README）在 12-25 P1 事故里整目录短暂缺失，
    # 404 被 cdn host 按 max-age=604800 缓存进边缘；基线表与 git diff 补清两路
    # 都看不到它（冻结树，out/.noda-manifest 不含 images）。本段按池文件枚举
    # 逐 URL 清，防「目录缺失重演边缘 7 天 404」。
    if [ "$product" = "nearby" ]; then
        _purge_nearby_pool_urls
    fi

    return 0
}

# ============================================
# _nearby_pool_file_list - 枚举 nearby pool/ 相对路径清单（#784 共用件）
# ============================================
# 清单源优先级：
#   ① 构建工作区本地冻结树副本（nearby/web/public/images/nearby/pool）——
#     canonical 生成集（≈535 文件），与线上状态无关（线上缺失时它仍完整）；
#   ② r4s live 清单（remote_exec find，同 images 清单门口径，只拉清单不拉字节）；
#   ③ 双缺 → 空串（调用方按 D-09 跳过并告警，绝不阻塞部署）。
# 输出: stdout（每行一条相对 pool/ 的路径，如 food-scene-restaurant-2.svg）
# 判定阈值 100：池常态 535，<100 视为「枚举到了残树」不可信，转下一源。
_nearby_pool_file_list()
{
    local apps_dir="${NODA_APPS_DIR:-$PROJECT_ROOT/noda-apps}"
    local pool_local="$apps_dir/nearby/web/public/images/nearby/pool"
    local _n=0 _list=""
    # ⚠️ 本函数 stdout=数据（清单），log 一律 >&2——log.sh 走 stdout，不重定向
    # 会被调用方的命令替换捕进清单（首测 151/150 判例）
    if [ -d "$pool_local" ]; then
        _list=$(cd "$pool_local" && find . -type f | sed 's|^\./||' | sort)
        _n=$(printf '%s\n' "$_list" | grep -c . 2>/dev/null || true)
        if [ "${_n:-0}" -ge 100 ]; then
            printf '%s\n' "$_list"
            return 0
        fi
        log_warn "pool 本地副本仅 ${_n:-0} 文件（<100，疑似残树）——转 r4s live 清单" >&2
    fi
    _list=$(remote_exec "cd $PROD_STATIC_ROOT/sites/nearby/images/nearby/pool && find . -type f" 120 2>/dev/null | sed 's|^\./||' | sort) || _list=""
    _n=$(printf '%s\n' "$_list" | grep -c . 2>/dev/null || true)
    if [ "${_n:-0}" -ge 100 ]; then
        printf '%s\n' "$_list"
        return 0
    fi
    log_warn "pool 清单双缺（本地 ${_n:-0} 文件 + r4s 拉取失败/空）——pool 清除跳过" >&2
    return 0
}

# _purge_nearby_pool_urls - pool/ 枚举式前缀清除（#784；D-09/D-11 语义）
# CF purge files 无前缀模式（Enterprise 才有 prefixes），按全量枚举逐 URL 清，
# 30/批（单请求上限）分次 POST；URL 三形态覆盖双主机寻址（同一物理目录）：
#   ① https://cdn.noda.co.nz/sites/nearby/images/nearby/pool/<f>     —— 7 天边缘
#     缓存主放大面（事故面），排首位优先清；美食插画页面引用即裸地址无版本参数
#   ② https://noda.co.nz/images/nearby/pool/<f>?v=<SCENE_ASSET_VERSION>
#     —— apex 场景卡形态（scene-asset.ts ?v= 指纹；版本从源码 grep，缺失跳该形态）
#   ③ https://noda.co.nz/images/nearby/pool/<f>                      —— apex og/
#     分享图形态（裸地址；边缘按静态扩展名缓存、Browser Cache TTL 覆写浏览器侧）
# 上限 1680（535×3）防失控；CF 凭据缺失/清单为空一律跳过不阻塞（与入口 URL
# 清除同语义）。~56 请求 × ~0.3s，班内秒级成本。
_purge_nearby_pool_urls()
{
    if [ -z "${CF_API_TOKEN:-}" ] || [ -z "${CF_ZONE_ID:-}" ]; then
        log_warn "Cloudflare 凭据未配置，跳过 nearby pool 清除"
        return 0
    fi
    local _pool_list
    _pool_list=$(_nearby_pool_file_list)
    if [ -z "$(printf '%s\n' "$_pool_list" | grep . 2>/dev/null)" ]; then
        return 0
    fi
    # SCENE_ASSET_VERSION 从源码常量行 grep（`export const SCENE_ASSET_VERSION = 2;`）
    local _scene_v=""
    _scene_v=$(grep -E 'SCENE_ASSET_VERSION[[:space:]]*=[[:space:]]*[0-9]+' \
        "${NODA_APPS_DIR:-$PROJECT_ROOT/noda-apps}/nearby/web/src/lib/scene-asset.ts" 2>/dev/null \
        | grep -oE '[0-9]+' | head -1) || _scene_v=""
    local _urls_file
    _urls_file=$(mktemp /tmp/noda-pool-purge.XXXXXX)
    while IFS= read -r f; do
        [ -z "$f" ] && continue
        printf 'https://cdn.noda.co.nz/sites/nearby/images/nearby/pool/%s\n' "$f"
        [ -n "$_scene_v" ] && printf 'https://noda.co.nz/images/nearby/pool/%s?v=%s\n' "$f" "$_scene_v"
        printf 'https://noda.co.nz/images/nearby/pool/%s\n' "$f"
    done <<EOF | head -1680 >"$_urls_file"
$_pool_list
EOF
    # POSIX 模式禁进程替换；head 截断在管道尾（超出上限按形态序保优先级）
    local _total _sep _http_code
    _total=$(grep -c . "$_urls_file" 2>/dev/null || echo 0)
    if [ "${_total:-0}" -ge 1680 ]; then
        log_warn "pool 清除 URL 达上限 1680，已截断（枚举异常膨胀？查池清单源）"
    fi
    log_info "pool 前缀级清除（#784）：${_total} URL（cdn 裸地址优先，apex ?v=${_scene_v:-skip}/裸地址随行）..."
    # 30/请求（CF purge files 上限）——split 切批后逐批装配 POST
    local _tmp_body
    split -l 30 "$_urls_file" "${_urls_file}.chunk."
    local _chunk _ok=0 _fail=0
    local _chunk _ok=0 _fail=0
    for _chunk in "${_urls_file}".chunk.*; do
        [ -f "$_chunk" ] || continue
        _tmp_body=$(mktemp)
        {
            printf '{"files":['
            _sep=""
            while IFS= read -r _url; do
                [ -z "$_url" ] && continue
                printf '%s"%s"' "$_sep" "$_url"
                _sep=","
            done <"$_chunk"
            printf ']}'
        } >"$_tmp_body"
        _http_code=$(curl -s -o /dev/null -w '%{http_code}' \
            -X POST "https://api.cloudflare.com/client/v4/zones/${CF_ZONE_ID}/purge_cache" \
            -H "Authorization: Bearer ${CF_API_TOKEN}" \
            -H "Content-Type: application/json" \
            -d @"$_tmp_body" \
            --connect-timeout 10 \
            --max-time 30 2>/dev/null) || _http_code="000"
        if [ "$_http_code" = "200" ]; then
            _ok=$((_ok + 1))
        else
            _fail=$((_fail + 1))
        fi
        rm -f "$_tmp_body"
    done
    rm -f "$_urls_file" "${_urls_file}".chunk.* 2>/dev/null
    if [ "${_fail:-0}" -eq 0 ]; then
        log_success "pool 前缀级清除完成（#784）：${_ok} 批 × 30 URL"
    else
        log_error "pool 前缀级清除部分失败（${_fail}/${_ok}+${_fail} 批），不影响部署——残留负缓存由 404 no-store（#784 nginx）兜底不再放大"
    fi
    return 0
}

# pipeline_cleanup - 清理旧镜像
# 官方镜像服务（Keycloak 等）跳过 SHA 镜像清理，仅清理 dangling images
pipeline_cleanup()
{
    # 本班镜像 pin 移除（issue #41）：pin 只护 Build→Deploy 空窗，收尾即撤，
    # 让后续 retention / prune 按常规语义回收；pin 名含本班 GIT_SHA，
    # 并发在途班的 pin（各自 GIT_SHA）不受影响。GIT_SHA 未设时空转。
    img_pin_cleanup

    # 官方镜像服务（Keycloak 等）不需要 SHA 镜像清理
    # S5 双容器：本 Mac 侧清理覆盖 noda-api / noda-static
    if [ -z "${SERVICE_IMAGE:-}" ]; then
        local _img_repo
        for _img_repo in noda-api noda-static; do
            cleanup_by_date_threshold "$_img_repo" "${IMAGE_RETENTION_DAYS:-7}"
        done
    else
        # 仅清理 dangling images
        cleanup_dangling
    fi

    # === registry 保留策略（每仓库最新 2 版；retired 仓库全删）===
    # 先本地清理再清 registry：retention 删除的 tag 其 blob 可能仍被本地 tag 引用
    registry_retention || true

    # === 部署后全面清理（per D-03）===
    cleanup_after_deploy "${WORKSPACE:-$PWD}"

    # === 清理 r4s 上的旧镜像（保留当前运行 + 上一个版本用于回滚）===
    if [ "${DEPLOY_TARGET:-}" = "r4s" ] && [ -n "${SSH_KEY_FILE:-}" ]; then
        log_info "清理 r4s 旧镜像..."
        # S5 双容器：noda-api / noda-static 各保留最新 2 版（当前 + 回滚）。
        # 2026-09-15 修复：此前内联脚本按 tag 字符串倒序取"最新"——tag 是短 SHA，
        # 字典序与创建时间无关，过期镜像能否存活全凭字母顺序碰运气；现统一走
        # docker_image_retention（按 CreatedAt 逆序、同 ID 多 tag 去重）。
        docker_image_retention noda-api 2 remote || true
        docker_image_retention noda-static 2 remote || true
        remote_exec "docker image prune -f 2>/dev/null" 2>/dev/null || true
        log_info "r4s 镜像清理完成"
    fi
}

# pipeline_failure_cleanup - 部署失败时捕获日志并清理
pipeline_failure_cleanup()
{
    # 捕获容器日志（S5 双容器 api + static；如果容器存在）
    docker logs "$PROD_API_CONTAINER" >deploy-failure-api.log 2>&1 || true
    docker logs "$PROD_STATIC_CONTAINER" >deploy-failure-static.log 2>&1 || true

    # 捕获反代容器日志（legacy 容器名兜底）
    docker logs "$(_resolve_nginx_container)" --tail 50 >deploy-failure-nginx.log 2>&1 || true

    # 清理失败的新容器
    docker rm -f "$PROD_API_CONTAINER" "$PROD_STATIC_CONTAINER" 2>/dev/null || true

    log_info "失败日志已保存: deploy-failure-{api,static,nginx}.log"
}

# _cleanup_ws_err_tolerable - 判断收尾清理的 stderr 是否全为「不存在」类（#42）
# 语义：全量错误行都命中 "No such file or directory" 才容忍——条目已被并发
# 回收（disk-guard 竞态）属于这类；混入任何其他错误（Permission denied /
# Operation not permitted 等）或空报错都不容忍，如实上抛。
_cleanup_ws_err_tolerable()   # $1=stderr 文件路径 → 0=容忍（不存在类）/ 1=不容忍
{
    local f="$1" total enoent
    [ -s "$f" ] || return 1
    total=$(grep -c . "$f" 2>/dev/null) || total=0
    enoent=$(grep -ci "no such file or directory" "$f" 2>/dev/null) || enoent=0
    [ "${total}" -gt 0 ] && [ "${enoent}" -eq "${total}" ]
}

# pipeline_cleanup_overflow_workspace - 溢出工作区收尾清空，幂等（#42，#1910 判例）
# 背景：Jenkins noda-apps 班次收尾清空 ws-N@2 的 find ... -exec rm -rf 与
# disk-guard 对该目录的并发回收相撞返回 exit 1——Build/Test/门禁/归档全绿
# 的班次被收尾步打成 FAILURE（#1910）。幂等语义：目标不存在 → log_warn 按
# 成功；删除中条目消失（ENOENT 类，同上属并发回收竞态）→ 容忍；其余真实
# 错误 → 仍报错（只容忍「不存在」类）。与 disk-guard 窗口一致性：disk-guard
# 回收溢出工作区要求「无在途班次 + 无进程引用 + OVERFLOW_WS_GRACE_MIN（默认
# 15min）无写入」，本函数在其判定通过的瞬间开始竞速，撞上的形态必是目录/
# 条目消失，即「不存在」类。
# 用法：pipeline_cleanup_overflow_workspace <workspace路径>
# 行为红线保持不变：逐项删顶层条目而不删目录本身；符号链接只删链接不跟进。
pipeline_cleanup_overflow_workspace()   # $1=溢出工作区绝对路径（如 ws-N@2）
{
    local ws="${1:-}"
    if [ -z "$ws" ]; then
        log_error "溢出工作区清理：未传工作区路径（用法: pipeline_cleanup_overflow_workspace <路径>）"
        return 1
    fi
    if [ ! -d "$ws" ]; then
        log_warn "溢出工作区清理：${ws} 不存在（已被并发回收，disk-guard 竞态），按成功处理"
        return 0
    fi
    local rc=0 errfile
    errfile=$(mktemp "${TMPDIR:-/tmp}/noda-ws-clean.XXXXXX")
    find "$ws" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>"$errfile" || rc=$?
    if [ "$rc" -eq 0 ]; then
        log_info "溢出工作区已清空（目录本身保留）: $ws"
        rm -f "$errfile"
        return 0
    fi
    if [ ! -d "$ws" ]; then
        log_warn "溢出工作区清理：${ws} 在清理中被并发回收（disk-guard 竞态），按成功处理"
        rm -f "$errfile"
        return 0
    fi
    if _cleanup_ws_err_tolerable "$errfile"; then
        log_warn "溢出工作区清理：${ws} 部分条目已被并发回收（ENOENT 竞态），按成功处理"
        rm -f "$errfile"
        return 0
    fi
    log_error "溢出工作区清理失败（非「不存在」类错误，rc=${rc}）: $ws 原始报错："
    sed 's/^/    /' "$errfile" >&2
    rm -f "$errfile"
    return 1
}

# ============================================
# 基础设施服务 Pipeline 函数
# ============================================
# 用于 Jenkinsfile.infra 统一基础设施 Pipeline
# 仅公共基础设施服务: nginx, seaweedfs, noda-ops, postgres
# 每种服务使用独立的部署/健康检查策略
# ============================================

# ============================================
# 函数: pipeline_infra_preflight
# ============================================
# 基础设施服务前置检查（统一入口）
# 参数: $1 = SERVICE (nginx/seaweedfs/noda-ops/postgres)
# 返回: 0=检查通过，1=检查失败
pipeline_infra_preflight()
{
    local service="$1"

    log_info "基础设施前置检查: $service"

    # 同服务互斥已上移到 Jenkinsfile 首阶段 Queue Gate（pipeline_queue_gate）——
    # 后触发构建在进入 Pre-flight 前排队等待，不再占用实际构建资源。
    # 共享设施互斥（infra-core）在 Deploy 阶段经 pipeline_infra_core_enter 获取。

    if [ "$DEPLOY_TARGET" = "r4s" ]; then
        # r4s 远程模式：同步仓库 + 检查远程 Docker daemon
        log_info "r4s 远程模式前置检查..."

        # 同步 r4s 仓库
        log_info "同步 r4s 仓库..."
        # 使用 fetch + reset --hard 替代 git pull，确保即使远程历史被重写（force push）
        # 也能正确同步；清理本地修改避免冲突
        # 注意: git clean -fd 不删除 .gitignore 忽略的文件（如 backup/logs）；
        # 用 -e 排除运行时数据目录（history/crawler-logs 等），保护生产数据
        # ⚠️ fetch 显式 refspec 为防御性写法（git ≥1.8.4 裸 fetch 亦会机会式更新
        # 跟踪引用，infra #10 实测同步正常；显式写法不依赖该行为且容忍强推）
        remote_exec "cd /opt/noda/noda-infra && git fetch origin +${R4S_GIT_BRANCH}:refs/remotes/origin/${R4S_GIT_BRANCH}" || {
            log_error "r4s 仓库 fetch 失败"
            return 1
        }
        remote_exec "cd /opt/noda/noda-infra && git reset --hard origin/${R4S_GIT_BRANCH} && git clean -fd -e docker/volumes/" || {
            log_error "r4s 仓库 reset 失败"
            return 1
        }
        log_info "r4s 仓库同步完成"

        # 检查远程 Docker daemon
        log_info "r4s 远程模式前置检查..."
        remote_exec "docker info >/dev/null 2>&1" || {
            log_error "r4s Docker daemon 不可用"
            return 1
        }
        log_info "r4s Docker daemon 可用"

        # 检查远程反代容器（三容器拆分后为 noda-static-prod，legacy noda-infra-nginx 兜底）
        local running
        running=$(remote_exec "docker inspect -f '{{.State.Running}}' $NGINX_CONTAINER 2>/dev/null || docker inspect -f '{{.State.Running}}' $NGINX_CONTAINER_LEGACY 2>/dev/null || echo false")
        if [ "$running" != "true" ]; then
            if [ "$service" = "nginx" ]; then
                log_info "反代容器未运行，正在通过 docker run 启动（r4s 远程）..."
                # apps 流水线只发 commit tag（r4s 无 latest）——与 pipeline_deploy_nginx
                # 同口径：取 r4s 最新本地 noda-static tag；无镜像即响亮失败（93 号
                # 构建事故根因 = compose 模板回退 noda-static:latest 必 pull denied）。
                # 兜底启动同样走 _start_prod_static docker run 块（infra #10）：
                # 与 prod 实态/noda-apps 班次单源对齐（health-cmd 含 Host 头，
                # 不会被 :81 catch-all 444 误杀——1ef8aaf/633577a 判例）
                local _fb_static_tag
                _fb_static_tag=$(remote_exec "docker images noda-static --format '{{.Tag}}' | grep -v '<none>' | head -1" 2>/dev/null | tr -d '\r')
                if [ -z "$_fb_static_tag" ]; then
                    log_error "r4s 上无任何 noda-static 镜像——无法兜底启动反代容器（请先跑 noda-apps 流水线产出静态镜像）"
                    return 1
                fi
                log_info "反代兜底启动使用静态镜像: noda-static:${_fb_static_tag}"
                _start_prod_static remote "noda-static:${_fb_static_tag}" || {
                    log_error "docker run 启动反代容器失败（r4s）"
                    return 1
                }
                # 等待反代容器就绪
                local _wait=0
                while [ "$_wait" -lt 30 ]; do
                    running=$(remote_exec "docker inspect -f '{{.State.Running}}' $NGINX_CONTAINER 2>/dev/null || docker inspect -f '{{.State.Running}}' $NGINX_CONTAINER_LEGACY 2>/dev/null || echo false")
                    if [ "$running" = "true" ]; then
                        log_info "反代容器已启动（等待 ${_wait} 秒）"
                        break
                    fi
                    sleep 1
                    _wait=$((_wait + 1))
                done
                running=$(remote_exec "docker inspect -f '{{.State.Running}}' $NGINX_CONTAINER 2>/dev/null || docker inspect -f '{{.State.Running}}' $NGINX_CONTAINER_LEGACY 2>/dev/null || echo false")
                if [ "$running" != "true" ]; then
                    log_error "反代容器启动超时（30秒）"
                    return 1
                fi
            else
                log_error "反代容器未运行（请先通过 noda-infra Pipeline 部署 nginx）"
                return 1
            fi
        else
            log_info "反代容器运行中（r4s）"
        fi

        # 检查远程 noda-network
        remote_exec "docker network inspect $NETWORK_NAME >/dev/null 2>&1" || {
            log_error "r4s Docker 网络 $NETWORK_NAME 不存在"
            return 1
        }
        log_info "r4s Docker 网络 $NETWORK_NAME 存在"

        # 服务专属检查（r4s 模式）
        case "$service" in
            nginx)
                # 无额外检查
                ;;
            noda-ops)
                # 无额外检查
                ;;
            postgres)
                # 检查 postgres 容器是否 running（远程）
                running=$(remote_exec "docker inspect -f '{{.State.Running}}' noda-infra-postgres-prod 2>/dev/null || echo false")
                if [ "$running" != "true" ]; then
                    log_error "noda-infra-postgres-prod 容器未运行（r4s）"
                    return 1
                fi
                log_info "noda-infra-postgres-prod 容器运行中（r4s）"
                ;;
            seaweedfs)
                # 无额外检查（S3 凭据由 Doppler 注入）
                ;;
            *)
                log_error "未知服务: $service"
                return 1
                ;;
        esac
    else
        # 本地模式：保持现有逻辑
        # 检查 Docker daemon
        docker info >/dev/null 2>&1 || {
            log_error "Docker daemon 不可用"
            return 1
        }
        log_info "Docker daemon 可用"

        # 检查反代容器（三容器拆分后为 noda-static-prod，legacy noda-infra-nginx 兜底）
        if [ "$(is_container_running "$NGINX_CONTAINER")" != "true" ] && [ "$(is_container_running "$NGINX_CONTAINER_LEGACY")" != "true" ]; then
            if [ "$service" = "nginx" ]; then
                log_info "反代容器未运行，正在通过 docker compose 启动..."
                docker compose -f docker/docker-compose.yml -f docker/docker-compose.prod.yml up -d --no-deps nginx || {
                    log_error "docker compose 启动反代容器失败"
                    return 1
                }
                # 等待反代容器就绪
                local _wait=0
                while [ "$_wait" -lt 30 ]; do
                    if [ "$(is_container_running "$NGINX_CONTAINER")" = "true" ] || [ "$(is_container_running "$NGINX_CONTAINER_LEGACY")" = "true" ]; then
                        log_info "反代容器已启动（等待 ${_wait} 秒）"
                        break
                    fi
                    sleep 1
                    _wait=$((_wait + 1))
                done
                if [ "$(is_container_running "$NGINX_CONTAINER")" != "true" ] && [ "$(is_container_running "$NGINX_CONTAINER_LEGACY")" != "true" ]; then
                    log_error "反代容器启动超时（30秒）"
                    return 1
                fi
            else
                log_error "反代容器未运行（请先通过 noda-infra Pipeline 部署 nginx）"
                return 1
            fi
        else
            log_info "反代容器运行中"
        fi

        # 检查 noda-network
        docker network inspect "$NETWORK_NAME" >/dev/null 2>&1 || {
            log_error "Docker 网络 noda-network 不存在"
            return 1
        }
        log_info "Docker 网络 noda-network 存在"

        # 服务专属检查
        case "$service" in
            nginx)
                # 无额外检查
                ;;
            noda-ops)
                # 无额外检查
                ;;
            postgres)
                # 检查 postgres 容器是否 running
                if [ "$(is_container_running "noda-infra-postgres-prod")" != "true" ]; then
                    log_error "noda-infra-postgres-prod 容器未运行"
                    return 1
                fi
                log_info "noda-infra-postgres-prod 容器运行中"
                ;;
            seaweedfs)
                # 无额外检查（S3 凭据由 Doppler 注入）
                ;;
            *)
                log_error "未知服务: $service"
                return 1
                ;;
        esac
    fi

    log_success "前置检查全部通过"
}


# ============================================
# 函数: pipeline_backup_database
# ============================================
# 部署前自动备份
# 参数: $1 = SERVICE（仅 postgres 需要备份，其余服务直接跳过）
# 环境变量: BACKUP_HOST_DIR
# 返回: 0=备份成功或跳过，1=备份失败
# 导出: INFRA_BACKUP_FILE（备份文件路径）
pipeline_backup_database()
{
    local service="$1"

    # 仅 postgres 有持久化数据需要备份
    if [ "$service" != "postgres" ]; then
        log_info "$service 不需要备份（无持久化数据）"
        return 0
    fi

    if [ "$DEPLOY_TARGET" = "r4s" ]; then
        # r4s 远程模式：备份文件存储在 r4s 上
        local backup_dir="/opt/noda/noda-infra/docker/volumes/backup/infra-pipeline/${service}"
        local timestamp
        timestamp=$(date +"%Y%m%d-%H%M%S")
        local backup_file="${backup_dir}/${timestamp}.sql.gz"

        # 在 r4s 上创建备份目录
        remote_exec "mkdir -p $backup_dir"

        log_info "部署前备份（r4s）: $service -> $backup_file"

        # #47：timeout=90 → exec 1800s（2026-12-19 判例：420MB 库在同盘并发重 I/O 下 600s 被杀）
        remote_docker_exec "noda-infra-postgres-prod" \
            "pg_dumpall -U postgres --clean --if-exists | gzip > ${backup_file}" 90

        # 验证备份文件大小 > 1KB（在 r4s 上检查）
        local file_size
        file_size=$(remote_exec "stat -c%s ${backup_file} 2>/dev/null || echo 0")
        if [ "$file_size" -lt 1024 ]; then
            log_error "备份文件异常（${file_size} 字节），中止部署"
            return 1
        fi

        log_success "备份完成（r4s）: $backup_file (${file_size} bytes)"
        INFRA_BACKUP_FILE="$backup_file"
        export INFRA_BACKUP_FILE
    else
        # 本地模式：保持现有逻辑
        local backup_dir="${BACKUP_HOST_DIR:-$PROJECT_ROOT/docker/volumes/backup}/infra-pipeline/${service}"
        local timestamp
        timestamp=$(date +"%Y%m%d-%H%M%S")
        local backup_file="${backup_dir}/${timestamp}.sql.gz"

        mkdir -p "$backup_dir"

        log_info "部署前备份: $service -> $backup_file"

        docker exec noda-infra-postgres-prod pg_dumpall -U postgres --clean --if-exists |
            gzip >"$backup_file"

        # 验证备份文件大小 > 1KB
        local file_size
        file_size=$(stat -f%z "$backup_file" 2>/dev/null || stat -c%s "$backup_file" 2>/dev/null || echo "0")
        if [ "$file_size" -lt 1024 ]; then
            log_error "备份文件异常（${file_size} 字节），中止部署"
            return 1
        fi

        log_success "备份完成: $backup_file (${file_size} bytes)"
        INFRA_BACKUP_FILE="$backup_file"
        export INFRA_BACKUP_FILE
    fi
}


# pipeline_infra_core_enter - 进入共享设施互斥区（infra-core 锁）
# Deploy 阶段起持有（Health/Verify 延续持有），post always 的
# pipeline_release_lock 统一释放；防止 nginx 重建窗口内其它核心服务并发操作
pipeline_infra_core_enter()
{
    NODA_LOCK_NAME="infra-core"
    export NODA_LOCK_NAME
    if ! acquire_deploy_lock 3600 "infra-core"; then
        log_error "无法获取部署锁 [infra-core]，可能有其他基础设施部署进行中"
        return 1
    fi
}

# ============================================
# 函数: pipeline_infra_deploy
# ============================================
# 部署分发（根据服务类型调用对应部署策略）
# 仅公共基础设施服务：nginx / seaweedfs / noda-ops / postgres
# 产品静态站发布已迁往 noda-apps Pipeline（pipeline_publish_product）
# 参数: $1 = SERVICE
# 返回: 由子函数决定
pipeline_infra_deploy()
{
    disk_snapshot "部署前"

    local service="$1"

    case "$service" in
        nginx)
            pipeline_deploy_nginx
            ;;
        noda-ops)
            pipeline_deploy_noda_ops
            ;;
        postgres)
            pipeline_deploy_postgres
            ;;
        seaweedfs)
            pipeline_deploy_seaweedfs
            ;;
        *)
            log_error "未知服务: ${service}（可选 nginx/seaweedfs/noda-ops/postgres）"
            return 1
            ;;
    esac
}

# ============================================
# 函数: pipeline_deploy_nginx
# ============================================
# Nginx 蓝绿切换（issue #13，2026-11-12；此前为 docker run recreate 秒级中断）
# noda-infra SERVICE=nginx：反代镜像（noda-static，源码在 noda-apps 仓）已由
# pipeline_build_nginx_image 构建并传输到 r4s，此处取 r4s 最新 tag 蓝绿切容器
# r4s 路径容器启动走 _start_prod_static docker run 块（infra #10，2026-11-11）：
#   compose 路径两大缺陷——①镜像模板 fallback noda-static:latest 在 r4s/registry
#   无此 tag 必 pull denied（#93 事故根因）；②compose r4s overlay 的 healthcheck
#   不带 Host 头，:81 catch-all 444 会误杀健康检查（1ef8aaf/633577a 判例）。
#   docker run 块与 prod 实态（noda-apps 班次同款）单源对齐：卷挂载/health-cmd
#   含 Host/资源限制/网络别名 noda-infra-nginx/loopback+LAN 高端口全套。
# 返回: 0=成功，1=失败
pipeline_deploy_nginx()
{
    if [ "$DEPLOY_TARGET" = "r4s" ]; then
        # r4s 远程部署模式
        log_info "Nginx 蓝绿部署（r4s 远程 docker run 蓝绿切换）"

        # 从 Doppler 恢复 SSL 证书（确保 git reset --hard 后证书仍在）
        restore_ssl_certs || return 1

        # docker run 需要具体镜像 tag（apps 只发 commit tag，r4s 无 latest）——
        # 取 r4s 上最新 noda-static 的 tag；无静态镜像即响亮失败，不再回退
        # compose 模板 latest fallback（该回退在 registry 无 latest 必 pull
        # denied，#93 事故根因）
        local static_tag
        static_tag=$(remote_exec "docker images noda-static --format '{{.Tag}}' | grep -v '<none>' | head -1" 2>/dev/null | tr -d '\r')
        if [ -z "$static_tag" ]; then
            log_error "r4s 上无任何 noda-static 镜像——无法重建反代容器（镜像由 Deploy 阶段 pipeline_build_nginx_image 传输，请查上一步日志）"
            return 1
        fi
        log_info "nginx 蓝绿切换使用静态镜像: noda-static:${static_tag}"

        # 部署前预检（2026-09-16 GeoIP2 引入双仓联动后的防呆）：镜像源码在
        # noda-apps 仓、nginx 配置在本仓——两仓发布节奏一旦 skew（conf 引用
        # 新指令而镜像没带模块，反之亦然），直接 recreate 会让 nginx 起不来。
        # 用「新镜像 × 新配置」先跑 nginx -t，失败即中止——此刻旧容器仍在跑，
        # 中止零影响（镜像/配置已就位，修复后重跑即可）。
        # Static 卷（:ro）必挂（#15 判例）：conf.d zh-longtail 薄壳 include
        # /var/noda-static/nginx-conf/ 数据文件——预检容器缺该挂载时 -t 必炸
        # 「No such file or directory」（2026-11-12 #97 构建实锤，防护正确拦下）
        log_info "部署前预检: noda-static:${static_tag} × 新配置 nginx -t ..."
        if ! remote_exec "docker run --rm -v /opt/noda/noda-infra/config/nginx/nginx.conf:/etc/nginx/nginx.conf:ro -v /opt/noda/noda-infra/config/nginx/conf.d:/etc/nginx/conf.d:ro -v /opt/noda/noda-infra/config/nginx/snippets:/etc/nginx/snippets:ro -v /opt/noda/noda-infra/config/nginx/ssl:/etc/nginx/ssl:ro -v /opt/noda/noda-infra/config/nginx/errors:/etc/nginx/errors:ro -v /mnt/mmc1-4/Noda/Static:/var/noda-static:ro noda-static:${static_tag} nginx -t"; then
            log_error "预检失败：新镜像与新配置组合 nginx -t 不通过——中止部署（旧容器未动，站点无影响）"
            return 1
        fi
        log_success "部署前预检通过"

        # 旧容器由蓝绿函数健康门后 rm+rename 接管（切换期双活，旧容器不动）；
        # legacy 名兜底清理保留（三容器拆分前的旧 noda-infra-nginx 残留）
        log_info "清理 legacy 反代容器（r4s）..."
        remote_exec "docker stop $NGINX_CONTAINER_LEGACY 2>/dev/null || true"
        remote_exec "docker rm $NGINX_CONTAINER_LEGACY 2>/dev/null || true"

        # 蓝绿切换（issue #13）：docker run 参数经 _start_prod_static bluegreen
        # 变体与正式容器单源对齐（compose 路径退役理由见函数头注释）；健康门
        # 不过=新容器移除旧容器未动，自动回滚
        if ! _deploy_prod_static_bluegreen "noda-static:${static_tag}"; then
            log_error "蓝绿切换反代容器失败（r4s，旧容器仍在服务）"
            return 1
        fi

        # 等待反代容器启动
        log_info "等待反代容器就绪（r4s）..."
        local _max_wait=30
        local _elapsed=0
        while [ $_elapsed -lt $_max_wait ]; do
            local _running
            _running=$(remote_exec "docker inspect --format='{{.State.Running}}' $(_resolve_nginx_container_remote) 2>/dev/null || echo false")
            if [ "$_running" = "true" ]; then
                log_info "反代容器已就绪（等待 ${_elapsed} 秒）"
                break
            fi
            sleep 1
            _elapsed=$((_elapsed + 1))
        done
        if [ $_elapsed -ge $_max_wait ]; then
            log_error "反代容器未在 ${_max_wait} 秒内就绪（r4s）"
            remote_exec "docker logs $NGINX_CONTAINER --tail 20 2>/dev/null || true"
            return 1
        fi

        log_success "Nginx 蓝绿切换完成（r4s）"
    else
        # 本地模式：保持现有逻辑
        log_info "Nginx 重建部署（docker compose recreate）"

        # 从 Doppler 恢复 SSL 证书（确保 git reset --hard 后证书仍在）
        restore_ssl_certs || return 1

        # 部署前预检（同 r4s 分支：防两仓 conf/镜像 skew 导致 recreate 后起不来）。
        # 本地分支挂数据目录（#15 判例）：conf.d 通配含 zh-longtail 薄壳（include
        # /var/noda-static/nginx-conf/）——挂 shared/nginx-conf（与 static-stg
        # 桶同级，mc mirror 碰不到；数据滞后于 prod 可容忍，preprod 演练域
        # 实际走 snippets 全量拷贝不消费该文件，挂载只为 -t 可解析）
        local static_tag
        static_tag=$(docker images noda-static --format '{{.Tag}}' | grep -v '<none>' | head -1)
        if [ -n "$static_tag" ]; then
            log_info "部署前预检: noda-static:${static_tag} × 新配置 nginx -t ..."
            if ! docker run --rm \
                -v "$(pwd)/config/nginx/nginx.conf:/etc/nginx/nginx.conf:ro" \
                -v "$(pwd)/config/nginx/conf.d:/etc/nginx/conf.d:ro" \
                -v "$(pwd)/config/nginx/snippets:/etc/nginx/snippets:ro" \
                -v "$(pwd)/config/nginx/ssl:/etc/nginx/ssl:ro" \
                -v "$(pwd)/config/nginx/errors:/etc/nginx/errors:ro" \
                -v "$HOME/.jenkins/noda-apps/shared/nginx-conf:/var/noda-static/nginx-conf:ro" \
                "noda-static:${static_tag}" nginx -t; then
                log_error "预检失败：新镜像与新配置组合 nginx -t 不通过——中止部署（旧容器未动）"
                return 1
            fi
            log_success "部署前预检通过"
        fi

        # 先停止并移除旧容器，再创建新容器
        # 不使用 --force-recreate：该选项在新容器创建时网络连接尚未就绪，
        # 导致 nginx 解析 upstream DNS 失败并进入 restart 循环
        # 三容器拆分：容器名为 noda-static-prod（compose 服务键仍为 nginx）；legacy 名兜底清理
        log_info "停止旧反代容器..."
        docker stop "$NGINX_CONTAINER" 2>/dev/null || true
        docker rm "$NGINX_CONTAINER" 2>/dev/null || true
        docker stop "$NGINX_CONTAINER_LEGACY" 2>/dev/null || true
        docker rm "$NGINX_CONTAINER_LEGACY" 2>/dev/null || true

        docker compose -f docker/docker-compose.yml -f docker/docker-compose.prod.yml \
            up -d --no-deps nginx

        # 等待反代容器启动
        log_info "等待反代容器就绪..."
        local _max_wait=30
        local _elapsed=0
        while [ $_elapsed -lt $_max_wait ]; do
            local _running
            _running=$(docker inspect --format='{{.State.Running}}' "$(_resolve_nginx_container)" 2>/dev/null || echo "false")
            if [ "$_running" = "true" ]; then
                log_info "反代容器已就绪（等待 ${_elapsed} 秒）"
                break
            fi
            sleep 1
            _elapsed=$((_elapsed + 1))
        done
        if [ $_elapsed -ge $_max_wait ]; then
            log_error "反代容器未在 ${_max_wait} 秒内就绪"
            docker logs "$NGINX_CONTAINER" --tail 20 2>/dev/null || true
            return 1
        fi

        log_success "Nginx 重建完成"
    fi
}


# ============================================
# 函数: _static_product_config / pipeline_publish_product / pipeline_publish_static_site
# ============================================
# 产品静态站发布（noda-apps Pipeline LAYER=static 前端路径；原 infra *-static 服务迁入）
# 流程：本地构建（pnpm build → out/）→ alpine/socat 临时中继
#   （R4S registry mirror 受限拉不动 minio/mc，复用 prod 种子期同款中继）
#   → mc mirror 增量同步到 SeaweedFS 桶 noda-static/sites/<product>/ → 中继即拆
#   （S3 端口不常驻暴露 LAN）→ 桶内对象数验证 + 哨兵文件
# 凭据：/etc/noda/jobs.env 的 S3_ACCESS_KEY/S3_SECRET_KEY——经 ssh 读入本地 shell
#   变量后传给 mc，不回显、不落盘、不进日志
# nginx 侧无需重启：桶内容更新即时生效（HTML no-cache，浏览器与 CF 均不缓存陈旧壳）
# 并行安全：publish-<product> 锁 + 中继容器名/端口（9333-9340 固定映射）/mc alias
#   全部带产品维度——跨产品并行发布互不覆盖
# 依赖：本机 mc（brew install minio/stable/mc）、NODA_APPS_DIR（默认 $PROJECT_ROOT/noda-apps）

# _static_product_config - 产品发布配置表
# 设置: STATIC_WEB_DIR（相对 noda-apps 根） STATIC_SENTINEL（相对 out/） STATIC_MIN_OBJS
# 阈值防「整树漏传」类事故；GA4 分站 property 构建期烤进 bundle（静态构建无运行时 env），
# 值同 LAYER=all 镜像构建的 --build-arg，此处显式 export 防漂移
_static_product_config()
{
    case "$1" in
        class)
            # 39 个 html + 资产 ≈ 422 对象；阈值 30
            STATIC_WEB_DIR="class/web";  STATIC_SENTINEL="out/en.html";      STATIC_MIN_OBJS=30 ;;
        www)
            # 188 对象量级；阈值 50
            STATIC_WEB_DIR="www/web";    STATIC_SENTINEL="out/index.html";   STATIC_MIN_OBJS=50 ;;
        admin)
            # 77 对象量级；阈值 20
            STATIC_WEB_DIR="admin/web";  STATIC_SENTINEL="out/login.html";   STATIC_MIN_OBJS=20 ;;
        nearby)
            # 9 个 HTML + 图片/字体资产 ≈ 200 对象量级；阈值 60；sitemap.xml 由 nearbyapi 出
            export NEXT_PUBLIC_GA4_NEARBY_ID=G-58CDREDT81
            # 广告两层开关（2026-12-18 晚业主拍板：Auto ads 体验差，回退手动位模式
            # ——Auto ads/Auto optimise 后台关闭，手动位回归）——LAYER=static
            # 是宿主侧导出（无运行时 env），与镜像构建 --build-arg 并行双写防漂移
            #（同 GA4 手法）：ENABLED=true loader 常开（手动位服务通道）；
            # MANUAL_SLOTS=true 手动位回归（4 单元）
            export NEXT_PUBLIC_ADSENSE_ENABLED=true
            export NEXT_PUBLIC_ADSENSE_MANUAL_SLOTS=true
            STATIC_WEB_DIR="nearby/web"; STATIC_SENTINEL="out/en.html";      STATIC_MIN_OBJS=60 ;;
        comment)
            # admin 占位页（阈值 20；API 由 Go commentapi 承接）
            STATIC_WEB_DIR="comment";    STATIC_SENTINEL="out/admin.html";   STATIC_MIN_OBJS=20 ;;
        auth)
            # 静态壳（~35 HTML + 资产；阈值 60）；zh 无前缀 canonical（defaultLocale=zh）
            # ——哨兵文件用 out/zh/login.html；API 端点不在静态产物（Go authapi :3004 承接）
            STATIC_WEB_DIR="auth";       STATIC_SENTINEL="out/zh/login.html"; STATIC_MIN_OBJS=60 ;;
        shuotong)
            # SvelteKit adapter-static 独立仓 shuotong.wang（2026-10-11 WS4）：
            # 非 noda-apps 子目录——产物由 Jenkinsfile.shuotong 预构建后垫入
            # $NODA_APPS_DIR/shuotong-out/out/（平铺 .html + _app/ 资产，56 对象
            # 含 2 指纹文件；阈值 20 防「整树漏传」类事故），故
            # pipeline_build_static_artifacts 不适用（构建在 Jenkinsfile 自带）
            STATIC_WEB_DIR="shuotong-out"; STATIC_SENTINEL="out/index.html";  STATIC_MIN_OBJS=20 ;;
        *)
            log_error "未知静态站产品: ${1}（可选 class/www/admin/nearby/auth/comment/shuotong）"
            return 1
            ;;
    esac
}

# ============================================
# 函数: pipeline_sync_zh_longtail_map
# ============================================
# zh 长尾 301 map 数据同步（GSC Not found 404 修复，2026-11-12）：
# noda-apps 构建产物 nearby/web/scripts/generated/zh-longtail-301.conf
# （prune-zh-longtail.mjs 每次构建全量重生成，exact-only 双 map）→ r4s
# /mnt/mmc1-4/Noda/Static/nginx-conf/zh-longtail-301.map.conf（prod nginx
# conf.d 薄壳 include 该路径，见 nearby-zh-longtail-301.map.conf 头注释）。
# 原子替换（.new 落地 → .bak 备份 → mv）+ nginx -t 闸门（失败回滚 .bak，
# reload 不发生、线上旧配置继续跑）+ reload。
# 前置：setup_remote 已初始化（pipeline_publish_product 调用链内已保证——
# 同链路的桶 mirror 走 r4s 中继）；调用方持 static-publish/publish-nearby 锁。
pipeline_sync_zh_longtail_map()
{
    local apps_dir="${NODA_APPS_DIR:-$PROJECT_ROOT/noda-apps}"
    local src="$apps_dir/nearby/web/scripts/generated/zh-longtail-301.conf"
    local dst_dir="/mnt/mmc1-4/Noda/Static/nginx-conf"
    local dst="$dst_dir/zh-longtail-301.map.conf"
    local nginx_name

    if [ ! -f "$src" ]; then
        log_error "zh 长尾 map 数据源缺失: $src（noda-apps 构建产物未产出？）"
        return 1
    fi
    # 条目数哨兵（2026-11-25 重校准，#1596 误红判例）：本 map=「zh 富化未
    # 达标的退场面」，随 EnrichTracks 批次推进单调收缩（11-03 首版 2,866 →
    # 11-24 2,062 → 11-25 1,923：单批 content-enrich 翻转 139 条 track 转可
    # 索引，zh 详情总页数恒 7,227 零丢失实证）——固定高下限与机制终态相悖，
    # 会误红合法构建。改双重哨兵防真正的生成物损坏：
    # ① 灾难下限 100：空表/近空表（prune 误删光）落进 nginx 会让全部退场页
    #    404，宁红勿发；
    # ② 同源一致性：conf 301 表条目数（grep 口径仅命中 redirect 段，bypass
    #    段缩进不同零命中，2026-11-25 ws 实证）必须等于同轮产物
    #    zh-longtail-retired.json 的 retired 数——同一扫描产物，divergence
    #    即截断/损坏签名。
    local entries
    entries=$(grep -c '^    /zh/places/' "$src" || true)
    if [ "$entries" -lt 100 ]; then
        log_error "zh 长尾 map 条目异常（${entries} 条 <100 灾难下限），疑似误删光: $src"
        return 1
    fi
    local manifest="$apps_dir/nearby/web/out/zh-longtail-retired.json"
    if [ -f "$manifest" ]; then
        local manifest_count
        manifest_count=$(python3 -c 'import json,sys;print(len(json.load(open(sys.argv[1]))["retired"]))' "$manifest" 2>/dev/null || echo -1)
        if [ "$manifest_count" -ne "$entries" ]; then
            log_error "zh 长尾 map 与退役面清单不一致（conf=${entries} vs manifest=${manifest_count}），疑似生成物损坏: $src"
            return 1
        fi
    fi

    # 内容哈希跳过（#708 性能批，2026-12-19）：conf 逐字节与线上一致 → 整段
    # nginx 舞蹈免掉。实测：nginx -t（r4s 大 map 解析）143s + reload 128s
    # ≈ 4.5m/班（#1973 Deploy Prod 实证），而 conf 数据源已升级为构建期决策
    # 清单（noda-apps #708）——富化面不变时逐字节相同，多数班次可跳。
    # 判定 = 远端文件 sha256 == 本地 sha256；远端缺失/读数失败 = 不跳（fail
    # ——safe，宁走全流程勿错跳）。
    local _map_local_sha _map_remote_sha
    _map_local_sha=$(shasum -a 256 "$src" | awk '{print $1}')
    _map_remote_sha=$(remote_exec "sha256sum '$dst' 2>/dev/null | awk '{print \$1}'" 30 2>/dev/null | tr -d '[:space:]')
    if [ -n "$_map_remote_sha" ] && [ "$_map_remote_sha" = "$_map_local_sha" ]; then
        log_success "zh 长尾 map 内容未变更（sha=${_map_local_sha:0:12}…），跳过 put/nginx -t/reload（#708）"
        return 0
    fi

    remote_exec "mkdir -p $dst_dir" || return 1
    remote_put_file "$src" "$dst.new" || return 1
    remote_exec "cp $dst $dst.bak 2>/dev/null || true; mv $dst.new $dst; wc -l < $dst" || return 1

    nginx_name=$(_resolve_nginx_container_remote)
    if ! remote_docker_exec "$nginx_name" "nginx -t"; then
        log_error "nginx -t 失败——回滚数据文件 .bak（线上 reload 未发生）"
        remote_exec "mv $dst.bak $dst 2>/dev/null || true" || true
        return 1
    fi
    reload_nginx || return 1
    log_success "zh 长尾 301 map 已同步并重载（${entries} 条 redirect 表条目）"
}

# pipeline_publish_product - 产品静态站发布入口（noda-apps 调用）
# 参数: $1 = PRODUCT  $2 = TARGET（stg=preprod 桶 / prod=生产桶）
# publish-<product> 锁互斥同产品发布；锁登记到 NODA_LOCK_REGISTRY，
# post always 的 pipeline_release_lock 兜底释放
pipeline_publish_product()
{
    local product="$1"
    local target="${2:-prod}"
    case "$target" in
        stg|prod) ;;
        *) log_error "未知发布目标: ${target}（stg=preprod 桶 / prod=生产桶）"; return 1 ;;
    esac
    _static_product_config "$product" || return 1
    # 全局静态互斥（2026-09-30 #381/#382/#371 撞车教训）：静态发布共享一次性
    # 资源——r4s 临时中继容器（失败清理 docker rm -f）、seaweedfs 桶、本机
    # ~/.mc 别名表——跨产品并行 mirror 会互拆中继致 0 对象/列举截断/挂死 6h。
    # 先全局后产品的固定取锁顺序防死锁；两把锁都登记 NODA_LOCK_REGISTRY，
    # post always 的 pipeline_release_lock 统一释放（属主=本构建重取幂等）。
    if ! acquire_deploy_lock 3600 "static-publish"; then
        log_error "无法获取静态发布全局锁 [static-publish]，可能有其他静态站发布进行中"
        return 1
    fi
    NODA_LOCK_NAME="publish-${product}"
    export NODA_LOCK_NAME
    if ! acquire_deploy_lock 3600 "$NODA_LOCK_NAME"; then
        log_error "无法获取发布锁 [publish-${product}]，可能有同产品发布进行中"
        return 1
    fi
    local rc=0
    pipeline_publish_static_site "$product" "$target" || rc=1
    # nearby prod 桶发布成功后同步 zh 长尾 301 map（GSC 404 修复闭环：
    # exact 表与桶面同源同时；static-publish 锁内做，与桶 mirror 互斥）。
    # 桶发布失败（rc=1）不同步——数据先于桶到位无意义且 -t 闸门可能拦。
    if [ "$rc" -eq 0 ] && [ "$product" = "nearby" ] && [ "$target" = "prod" ]; then
        pipeline_sync_zh_longtail_map || rc=1
    fi
    release_deploy_lock "$NODA_LOCK_NAME"
    return $rc
}

# ============================================
# pipeline_build_static_artifacts - 前端静态产物构建（Build 阶段调用）
# ============================================
# 构建与发布解耦（2026-09-14 简化）：产物 out/ 在 Build 阶段产出一次，
# stg/prod 两桶发布（pipeline_publish_static_site）只做 mirror，不再各自构建——
# prod 发布零编译（传输即发布）。产物校验：哨兵文件在位才算就绪。
# 参数: $1 = PRODUCT
pipeline_build_static_artifacts()
{
    local product="$1"
    _static_product_config "$product" || return 1
    local apps_dir="${NODA_APPS_DIR:-$PROJECT_ROOT/noda-apps}"
    local web_dir="$apps_dir/$STATIC_WEB_DIR"

    # node/pnpm 就绪：Jenkins launchd 环境 PATH 不含 nvm——显式注入
    # （#743 B7 升 26.15.1 LTS：noda-apps 同款 v26.15.1 优先，其次任意 nvm 版本；
    # homebrew node 仅作兜底）
    local nvm_bin
    if [ -d "$HOME/.nvm/versions/node/v26.15.1/bin" ]; then
        nvm_bin="$HOME/.nvm/versions/node/v26.15.1/bin"
    else
        nvm_bin=$(ls -d "$HOME"/.nvm/versions/node/*/bin 2>/dev/null | sort | tail -1)
    fi
    if [ -n "$nvm_bin" ] && [ -x "$nvm_bin/node" ]; then
        export PATH="$nvm_bin:/usr/local/bin:/opt/homebrew/bin:$PATH"
    fi
    if ! command -v pnpm >/dev/null 2>&1; then
        # nvm node 未带 pnpm 时用 corepack 激活（packageManager 字段锁定版本）
        if command -v corepack >/dev/null 2>&1; then
            corepack enable pnpm >/dev/null 2>&1 || true
        fi
    fi
    if ! command -v pnpm >/dev/null 2>&1; then
        log_error "pnpm 不可用（nvm/corepack/homebrew 均未找到）"
        return 1
    fi

    # 依赖就绪（2026-10-01 修订）：node_modules 改为常驻槽位（Jenkinsfile 置
    # SKIP_NODE_MODULES_CLEANUP=1，不再每次构建后删除）——实测 pnpm 全局 store
    # 恒热，缺失场景的全量 install 也只需 ~6s，"install 是分钟级波动主因"的
    # 旧结论系归因错误（波动真因=发布互斥锁排队，见 #424 时序分析）。
    # install 因此**常跑不跳**：lockfile 未变时是秒级幂等校验；lockfile 变更时
    # 在此补链——node_modules 常驻后这步是唯一能追上依赖漂移的地方，不能省。
    # 持久热缓存保留，仅服务于全新执行机/全局 store 被清的灾难场景。
    local nm_cache="$HOME/.jenkins/.cache/noda-apps-node-modules/${product}"
    if [ ! -d "$web_dir/node_modules" ] && [ -f "$nm_cache/node_modules/.noda-ok" ]; then
        log_info "node_modules 缺失——从持久缓存热身（rsync ${nm_cache}）..."
        mkdir -p "$web_dir"
        if rsync -a "$nm_cache/node_modules/" "$web_dir/node_modules/"; then
            log_info "node_modules 热身完成（rsync）"
        else
            log_warn "node_modules 热身失败——回退 pnpm install"
            rm -rf "$web_dir/node_modules"
        fi
    fi
    log_info "pnpm install --frozen-lockfile ($apps_dir)..."
    (cd "$apps_dir" && pnpm install --frozen-lockfile) || {
        log_error "pnpm install 失败: $apps_dir"
        return 1
    }
    if [ ! -f "$nm_cache/node_modules/.noda-ok" ]; then
        # 缓存冷（每产品一次）→ 原子回写持久缓存（staging 构建完整体后 mv 换入
        # + 完整性标记）；缓存已热则不回写——每构建 rsync 1.5G 纯属浪费
        if mkdir -p "$nm_cache" && rm -rf "$nm_cache/.staging" && rsync -a "$web_dir/node_modules/" "$nm_cache/.staging/"; then
            rm -rf "$nm_cache/node_modules"
            mv "$nm_cache/.staging" "$nm_cache/node_modules"
            touch "$nm_cache/node_modules/.noda-ok"
            log_info "node_modules 已回写持久缓存（${product}）"
        else
            log_warn "持久缓存回写失败（不影响本次构建）"
        fi
    fi

    # workspace 共享包构建产物（gitignore 不入库：database/auth/shared tsc dist +
    # design-tokens style-dictionary build）——fresh checkout 必需；auth 依赖 database，
    # 经 turbo 依赖图按序构建，增量幂等（本命令早于站点 pnpm build，全部产品受益）
    log_info "构建 workspace 共享包（turbo: database/auth/shared/design-tokens）..."
    if ! (cd "$apps_dir" && pnpm exec turbo run build \
        --filter=@noda-apps/database \
        --filter=@noda-apps/auth \
        --filter=@noda-apps/shared \
        --filter=@noda-apps/design-tokens); then
        log_error "workspace 共享包构建失败: $apps_dir"
        return 1
    fi

    log_info "构建 $product 静态站（pnpm build → out/）..."
    # 2026-09-30 事故防护：workspace 持久化的 .next（turbopack 增量缓存）会让
    # 增量构建静默产出旧代码（class #356/#360/#362 三连实证——编译 7.4s 全走
    # 缓存，GA 埋点代码丢失、mirror 忠实上桶）。构建前整删 .next 换确定性全量。
    rm -rf "$web_dir/.next"
    # issue#16 专题互通桥（TopicNearbyBridge）构建期预取 BFF GraphQL——Jenkins
    # 宿主无本地 BFF，缺省回落 localhost:3060 会让桥在静态导出中静默缺席，
    # 故 nearby 构建显式指向线上公网端点（按城缓存，仅 ~21 次 /graphql 请求）
    if [ "$product" = "nearby" ]; then
        export BFF_URL="${NEARBY_BUILD_BFF_URL:-https://noda.co.nz}"
    fi
    if ! (cd "$web_dir" && pnpm build); then
        log_error "$product 静态站构建失败: $web_dir"
        return 1
    fi
    if [ ! -f "$web_dir/$STATIC_SENTINEL" ]; then
        log_error "构建产物缺失 $web_dir/${STATIC_SENTINEL}（output:export 校验失败）"
        return 1
    fi

    # noda-infra#32：导出完成后 .next/server（nearby 实测 9-13G，.rsc/.html 的导出
    # 中间副本）与 .next/cache 即无用——后续 Test / 审批门（最长 6h）/ 发布 /
    # rebuild_preprod 只用 out/，原设计却要躺到班次 post always 才回收。此处即时
    # 回收：.next 14G + out 约 10G 两份独立副本，班次驻留的构建产物从约 24G 降到
    # 约 10G（只剩 out/）。
    # 只删 server/ 与 cache/：.next/types（72K）必须保留——next-env.d.ts 直接
    # import 其 routes.d.ts / root-params.d.ts，删了会让 Test 阶段 typecheck 报错。
    rm -rf "$web_dir/.next/server" "$web_dir/.next/cache"

    # 产物指纹 + 逐文件清单（2026-09-30 rclone 化底账）：
    #   .noda-artifact-hash: "<git-sha> <tree-hash> <count>" → 同 sha+count 整段跳过
    #   .noda-manifest:      "<sha>  <./path>" 每文件一行 → 清单 diff 只传变更文件
    # 两个元文件自身不入清单；count+2 = 计入两个元文件（桶侧对象数与 find 口径一致）
    local b_sha b_tree b_count
    b_sha=$(cd "$apps_dir" && git rev-parse HEAD 2>/dev/null || echo unknown)
    # ⚠️ 逐文件 while+shasum 循环在 set -x 下每文件 2-4 行 trace，26k 文件≈10 万行
    # 日志风暴曾把 durable-task 日志 tailer 打挂（#574：Build 中途控制台全程冻结、
    # 后续所有 stage 无输出，但流水线照常推进——观测断而执行未断）。xargs 单进程
    # 只有一行 trace；-print0/-0 兼容 $ 与空格文件名，输出与旧循环逐字节同格式。
    # __next.*（Next 16 segment cache 悬停预取 payload；snagme 实测占对象数 66%）
    # 不入清单=不上传：文件仅服务鼠标悬停预取，缺失只降级为硬导航预取失败回退，
    # 站内点击仍经页面 .txt 软导航（2026-10-08 拍板剔除）。旧对象由清单 diff 的
    # deleted 列表随下次 stg 发布清出；蓝绿路径新前缀天然无此文件。
    # 2026-10-27 部分放行（#76）：__next._tree.txt 是客户端软导航的路由树 payload，
    # 缺失时 en 页每页 console RSC fetch Error + 导航降级（#70 走查实锤）——只放行
    # _tree.txt，其余悬停 payload 维持剔除口径不变。
    (cd "$web_dir/out" && find . -type f ! -name '.noda-manifest' ! -name '.noda-artifact-hash' \
        ! \( -name '__next.*' ! -name '__next._tree.txt' \) \
        -print0 | LC_ALL=C sort -z | xargs -0 -P 8 -n 500 shasum -a 256 | LC_ALL=C sort) \
        > "$web_dir/out/.noda-manifest"
    b_tree=$(shasum -a 256 < "$web_dir/out/.noda-manifest" | awk '{print $1}')
    b_count=$(( $(wc -l < "$web_dir/out/.noda-manifest" | tr -d ' ') + 2 ))
    printf '%s %s %s\n' "$b_sha" "$b_tree" "$b_count" > "$web_dir/out/.noda-artifact-hash"
    log_info "产物指纹: sha=${b_sha} tree=${b_tree} objects=${b_count}（清单就绪）"

    log_success "$product 静态产物构建完成: $web_dir/out/"
}


# ============================================
# pipeline_publish_static_site - 产品静态站单桶发布
# ============================================
# 参数: $1 = PRODUCT  $2 = TARGET（stg=preprod 桶 / prod=生产桶）
# 构建已由 pipeline_build_static_artifacts 在 Build 阶段完成——发布只做
# mirror + 对账 + 哨兵。
#   stg  = noda-static-stg（本机 seaweedfs-stg，127.0.0.1:8333 直连，preprod 验证环境）
#   prod = noda-static（r4s seaweedfs，经产品维度 socat 中继）
pipeline_publish_static_site()
{
    local product="$1"
    local target="${2:-prod}"
    _static_product_config "$product" || return 1

    if ! command -v rclone >/dev/null 2>&1; then
        log_error "本机未安装 rclone（brew install rclone）——静态发布已 rclone 化（mc 归档停维护）"
        return 1
    fi

    # 构建与发布解耦的契约：产物必须已在（Build 阶段产出，发布不再代建）
    local apps_dir="${NODA_APPS_DIR:-$PROJECT_ROOT/noda-apps}"
    local web_dir="$apps_dir/$STATIC_WEB_DIR"
    if [ ! -f "$web_dir/$STATIC_SENTINEL" ]; then
        log_error "构建产物缺失 $web_dir/${STATIC_SENTINEL}——请先执行 pipeline_build_static_artifacts"
        return 1
    fi

    if [ "$target" = "stg" ]; then
        _publish_static_to_stg "$product" || return 1
    else
        _publish_static_to_prod "$product" || return 1
    fi
}

# ============================================
# _publish_static_to_prod - 生产桶发布：noda-static/sites/<product>/（rclone 版）
# ============================================
# 2026-09-30 rclone 化：minio mc 已归档停维护；且 mc mirror --overwrite 每次
# 全量重传（fresh build mtime 全新 → 比较全差异），snagme 1340 对象双份拷贝
# 曾是 40-60 分钟发版的主体。现改为：清单差量镜像（只传变更/新增/删除）+
# 服务端快照轮转（seaweedfs CopyObject 只过控制面）。中继仍按产品隔离
# （容器名/端口 9333-9340 固定映射），只承载 API 调用与差量数据。
_publish_static_to_prod()
{
    local product="$1"
    # #8 双后端：目标机 .backend-fs 标记存在 → fs 路径（rsync+mv+cp -al）；
    # 缺失/探测失败 → 下方既有 s3 路径（回退锚，一字不动）
    local backend
    backend=$(prod_static_backend)
    if [ "$backend" = "fs" ]; then
        _publish_static_to_prod_fs "$product" || return 1
        return 0
    fi
    local min_objs="$STATIC_MIN_OBJS"
    local apps_dir="${NODA_APPS_DIR:-$PROJECT_ROOT/noda-apps}"
    local web_dir="$apps_dir/$STATIC_WEB_DIR"
    local relay_name="tmp-s3-relay-${product}"
    case "$product" in
        class)   local relay_port="9333" ;;
        www)     local relay_port="9334" ;;
        admin)   local relay_port="9335" ;;
        nearby)  local relay_port="9337" ;;
        auth)    local relay_port="9338" ;;
        comment) local relay_port="9339" ;;
        *)       local relay_port="9341" ;;
    esac
    local endpoint="http://192.168.100.1:${relay_port}"

    _publish_site_cleanup()
    {
        remote_exec "docker rm -f $relay_name >/dev/null 2>&1 || true" || true
    }

    # 临时 S3 中继：192.168.100.1:<port> → seaweedfs:8333（noda-network 内）
    _publish_site_cleanup
    if ! remote_exec "docker rm -f $relay_name >/dev/null 2>&1 || true; docker run -d --name $relay_name --network $NETWORK_NAME -p 192.168.100.1:${relay_port}:8333 alpine/socat tcp-listen:8333,fork,reuseaddr tcp:seaweedfs:8333"; then
        log_error "S3 中继启动失败"
        _publish_site_cleanup
        return 1
    fi

    local s3a s3s
    # jobs.env 的契约是 docker --env-file（cron 容器消费），不是 shell 文件：
    # NEARBY_COUNCIL_WHERE 等值含空格/括号，source 会语法报错（ash: unexpected "("）
    # 或把空格后内容当命令——按行 grep 抽取，对值内容零假设
    s3a=$(remote_exec "grep -E '^S3_ACCESS_KEY=' /etc/noda/jobs.env | head -1 | cut -d= -f2-" 2>/dev/null | tr -d '\r"')
    s3s=$(remote_exec "grep -E '^S3_SECRET_KEY=' /etc/noda/jobs.env | head -1 | cut -d= -f2-" 2>/dev/null | tr -d '\r"')
    if [ -z "$s3a" ] || [ -z "$s3s" ]; then
        log_error "S3 凭据读取失败（/etc/noda/jobs.env）"
        _publish_site_cleanup
        return 1
    fi

    # 内容未变更判定（2026-09-30；2026-10-04 主判据改为内容树哈希+对象数——
    # docs-only 提交内容零变化但 git sha 前进，不再白白全量）→ 镜像与快照皆为
    # 无操作，整段跳过（中继即拆即走，持锁秒级）
    if _static_content_unchanged "$endpoint" "$s3a" "$s3s" "noda-static" "sites/$product" "$web_dir/out"; then
        _publish_site_cleanup
        log_success "$product 内容未变更，跳过镜像与快照：noda-static/sites/$product/（中继已拆除）"
        return 0
    fi

    # ==========================================
    # 蓝绿发布（2026-10-07，STATIC_BLUEGREEN=1 默认；置 0 回退下方轮转路径）：
    # Turbopack 放大器时代一次小改动=42k 页重写，旧「轮转 50k copy + 覆盖 42k」
    # 每次发布产生 ~92k 垃圾 needle 并把单盘打到 util 96%/iowait 89%（#680 实证，
    # 发布后自动 vacuum 风暴同源）。蓝绿=green 全量上传（零覆盖零垃圾）→ 对账
    # 通过才切换 → fs.mv 元数据原子切换（旧主前缀天然成回滚锚点，轮转整段删除）
    # → 夜间 02:00 weed-vacuum-nightly.sh 删 -old + vacuum 清账。
    # 失败语义：green 上传/对账失败=主前缀未动；mv1 失败=未动；mv2 失败=自动
    # 反向 mv 回滚。绿桶残留（上次切换失败）会被清单 diff 增量复用，无害。
    # ==========================================
    if [ "${STATIC_BLUEGREEN:-1}" = "1" ]; then
        local bg_prefix="sites/$product-green"
        if ! _static_manifest_sync "$endpoint" "$s3a" "$s3s" "noda-static" "$bg_prefix" "$web_dir/out" "$product"; then
            log_error "绿桶同步失败（主前缀未动）"
            _publish_site_cleanup
            return 1
        fi

        # 绿桶对账（重试 3 次 + 全量 sync 收敛同旧路径；不平绝不切换）。
        # 计数必须走 mc 平铺列举（#711/#712 实证）：rclone 递归 lsf 按目录
        # delimiter 分页行走，在特定树形下会整子树漏报（snagme 去重后绿桶
        # 漏 570/11,930，且 3 次 sync 收敛无效——对象其实在桶里，mc 平铺
        # 11,930/11,930 全中），漏报→对账永假→发布被误杀。mc ls -r 单趟
        # 平铺分页不受该 bug 影响；sync 仍走 rclone（上传语义正确，漏报对象
        # 会被当作缺失反复补传，幂等无害）。
        local objs src_objs attempt
        src_objs=$(find "$web_dir/out" -type f 2>/dev/null | wc -l | tr -d ' ')
        objs=0
        local mc_alias="reconcile-${product}"
        mc alias set "$mc_alias" "$endpoint" "$s3a" "$s3s" >/dev/null 2>&1 || true
        for attempt in 1 2 3; do
            objs=$(mc ls --recursive "$mc_alias/noda-static/$bg_prefix/" 2>/dev/null | wc -l | tr -d ' ')
            if [ "${objs:-0}" -eq "${src_objs:-0}" ]; then
                break
            fi
            log_warn "绿桶列举 ${objs} ≠ 源 ${src_objs}——全量 sync 收敛（第 ${attempt} 次）..."
            _rc "$endpoint" "$s3a" "$s3s" sync "$web_dir/out/" "SW:noda-static/$bg_prefix/" >/dev/null 2>&1 || true
        done
        mc alias remove "$mc_alias" >/dev/null 2>&1 || true
        if [ "${objs:-0}" -ne "${src_objs:-0}" ] || [ "${objs:-0}" -lt "$min_objs" ]; then
            log_error "绿桶对账失败（源 $src_objs ≠ 桶 ${objs:-0}）——不切换，主前缀保持旧版"
            _publish_site_cleanup
            return 1
        fi

        # 原子切换（spike 2026-10-07：50k 对象预计 50-60s，180s 看门狗）
        local mv_main="/buckets/noda-static/sites/$product"
        local mv_old="/buckets/noda-static/sites/$product-old"
        local _mv1_done=0
        if [ -n "$(_rc "$endpoint" "$s3a" "$s3s" lsf -R --files-only "SW:noda-static/sites/$product/" 2>/dev/null | head -1)" ]; then
            log_info "蓝绿切换 [1/2]：主前缀 → $product-old（回滚锚点，预计 ~1 分钟静默）..."
            if ! _weed_fs_mv "$mv_main" "$mv_old"; then
                log_error "mv 主前缀→old 失败——绿桶保留（下次增量复用），主前缀未动"
                _publish_site_cleanup
                return 1
            fi
            _mv1_done=1
        else
            log_info "首次发布（主前缀不存在），跳过 mv1"
        fi
        if ! _weed_fs_mv "/buckets/noda-static/sites/$product-green" "$mv_main"; then
            if [ -n "$(_rc "$endpoint" "$s3a" "$s3s" lsf -R --files-only "$mv_old/" 2>/dev/null | head -1)" ]; then
                if _weed_fs_mv "$mv_old" "$mv_main"; then
                    log_warn "mv green→主前缀失败，已回滚（主前缀=旧版）"
                else
                    log_error "mv green→主前缀失败且回滚失败——主前缀缺失！立即人工：fs.mv $mv_old $mv_main"
                fi
            fi
            _publish_site_cleanup
            return 1
        fi
        # images 冻结回植（#742）：green 从 out 全量上传不含 images——mv2 后把
        # 回滚锚里的 images 子树一次元数据 rename 回植 live（零对象拷贝）。
        # 失败反向回滚（green 退回绿位、old 复位主前缀=旧版带图继续服务）。
        # ⚠️ #784 判例注：lsf old/images 瞬断返回空会让本步静默跳过（原实现无
        # else 分支零日志）——跳过必留日志，live 计数由下方 pool 守卫复核兜底。
        if [ "$_mv1_done" = "1" ]; then
            if [ -n "$(_rc "$endpoint" "$s3a" "$s3s" lsf -R --files-only "$mv_old/images/" 2>/dev/null | head -1)" ]; then
                if ! _weed_fs_mv "$mv_old/images" "$mv_main/images"; then
                    log_error "images 回植 mv 失败——反向回滚（主前缀=旧版带图）..."
                    if _weed_fs_mv "$mv_main" "/buckets/noda-static/sites/$product-green" \
                        && _weed_fs_mv "$mv_old" "$mv_main"; then
                        log_warn "已回滚（主前缀=旧版，images 完整）；绿桶保留待排查"
                    else
                        log_error "反向回滚失败——立即人工：fs.mv $mv_old $mv_main"
                    fi
                    _publish_site_cleanup
                    return 1
                fi
                log_info "images 冻结回植完成（#742）：$mv_old/images → $mv_main/images"
            else
                log_warn "images 回植跳过：old 锚 images 列举为空（lsf 瞬断？）——pool 守卫将复核 live 计数（#784）"
            fi
        fi
        # pool 回补守卫（#784）：切换后池计数不足时从 -old 锚回补；仍不足班内红
        _static_pool_replant_guard "$product" "s3" "$endpoint" "$s3a" "$s3s" || {
            _publish_site_cleanup
            return 1
        }
        log_success "蓝绿切换完成（原子 rename，旧版保留于 $product-old 待夜间清理）"

        # 切换后哨兵确认（对账已在绿桶做过，这里只做单点兜底）
        local sentinel="${STATIC_SENTINEL#out/}"
        if [ -f "$web_dir/out/$sentinel" ]; then
            if [ -z "$(_rc "$endpoint" "$s3a" "$s3s" lsf "SW:noda-static/sites/$product/$sentinel" 2>/dev/null)" ]; then
                log_error "切换后哨兵缺失：sites/${product}/${sentinel}"
                _publish_site_cleanup
                return 1
            fi
        fi

        _publish_site_cleanup
        log_success "$product 静态站蓝绿发布完成：noda-static/sites/$product/（$objs 个对象，与源一致，中继已拆除）"
        return 0
    fi

    # ---------- 旧路径（STATIC_BLUEGREEN=0 回退用）：轮转 + 覆盖式差量 ----------
    # 发布前快照轮转：走 r4s 本机 rclone（内网直连 seaweedfs，免中继逐对象
    # RTT——经中继 ~200ms/对象×1341×2 层≈10 分钟，r4s 内网 ~1 分钟）
    _static_snapshot_rotate_prod "$product" "noda-static" "$endpoint" "$s3a" "$s3s"

    # 清单差量镜像：只传变更/新增/删除（详见 _static_manifest_sync）
    if ! _static_manifest_sync "$endpoint" "$s3a" "$s3s" "noda-static" "sites/$product" "$web_dir/out" "$product"; then
        log_error "静态站同步失败"
        _publish_site_cleanup
        return 1
    fi

    # 对象级对账（2026-09-13 build 72 实证 mc mirror 曾静默漏传；rclone 化后
    # 保留同款策略：列举重试 3 次、不一致只重跑幂等补传（无 --files-from 的
    # copy，rclone 自身按 size/mtime 比较会补齐缺失对象），绝不清空前缀；
    # 哨兵单对象存在性兜底。
    local objs src_objs attempt
    local _img_sync_ex=""
    _static_images_frozen "$product" && _img_sync_ex="--exclude /images/**"
    src_objs=$(find "$web_dir/out" -type f -not -path '*/images/*' 2>/dev/null | wc -l | tr -d ' ')
    objs=0
    for attempt in 1 2 3; do
        objs=$(_rc "$endpoint" "$s3a" "$s3s" lsf -R --files-only "SW:noda-static/sites/$product/" 2>/dev/null | grep -vE '(^|/)images/' | wc -l | tr -d ' ')
        if [ "${objs:-0}" -eq "${src_objs:-0}" ]; then
            break
        fi
        # 不平（少=漏传/截断，多=中止发布的孤儿）→ 全量 sync 收敛（含删除）后重数
        # （images 冻结 #742：sync 排除 images 树，桶里 16k 图不经发布删除）
        log_warn "桶列举 ${objs} ≠ 源 ${src_objs}——全量 sync 收敛（第 ${attempt} 次）..."
        _rc "$endpoint" "$s3a" "$s3s" sync "$web_dir/out/" "SW:noda-static/sites/$product/" $_img_sync_ex >/dev/null 2>&1 || true
    done

    local publish_ok="true"
    if [ "${objs:-0}" -lt "$min_objs" ]; then
        log_error "桶内对象数异常（${objs} < ${min_objs}），发布疑似不完整"
        publish_ok="false"
    fi
    if [ "${objs:-0}" -ne "${src_objs:-0}" ]; then
        log_error "镜像对账失败：源 out/ $src_objs 个文件 ≠ 桶 $objs 个对象——镜像静默漏传，发布不完整"
        publish_ok="false"
    fi
    local sentinel="${STATIC_SENTINEL#out/}"
    if [ -f "$web_dir/out/$sentinel" ]; then
        if [ -z "$(_rc "$endpoint" "$s3a" "$s3s" lsf "SW:noda-static/sites/$product/$sentinel" 2>/dev/null)" ]; then
            log_error "哨兵对象缺失：sites/${product}/${sentinel}（镜像静默漏传）"
            publish_ok="false"
        fi
    fi

    # 产物指纹上送（#574 实证）：指纹不在清单内，清单差量路径从不携带——桶内
    # 指纹永远停留在最近一次全量打底（prod 实为 #571 的 26750d30），stg 甚至
    # 缺失 → 内容未变更判定形同虚设，同内容重发仍走全量。
    # ⚠️ 必须在 _publish_site_cleanup 之前：cleanup 拆 socat 中继，晚了打到死
    # 端点必失败（#580 实证仅告警、prod 指纹停在旧值）。仅对账通过才送。
    # 重试 3 次退避 45s：大发布触发 weed 自动 vacuum，vacuum 期卷瞬时只读、
    # PUT 500（#585 实证发布完成即撞 vacuum 窗口）；单次尝试 RC_MAX_DURATION
    # 收紧到 120s 防内部重试拖时（子 shell 包 env 防 POSIX 持久化），最坏
    # 3×(120+45)s≈8min，不顶爆 stage 超时。最终失败仅告警（下次全量自愈）。
    if [ "$publish_ok" = "true" ]; then
        local _fp_try
        for _fp_try in 1 2 3; do
            if ( RC_MAX_DURATION=120 _rc "$endpoint" "$s3a" "$s3s" copyto \
                    "$web_dir/out/.noda-artifact-hash" \
                    "SW:noda-static/sites/$product/.noda-artifact-hash" ) 2>/dev/null; then
                break
            fi
            if [ "$_fp_try" = "3" ]; then
                log_warn "产物指纹上送失败（下次同内容重发仍走全量，不影响本次发布）"
            else
                log_warn "产物指纹上送第 ${_fp_try} 次失败（疑遇 vacuum），45s 后重试..."
                sleep 45
            fi
        done
    fi

    _publish_site_cleanup
    if [ "$publish_ok" != "true" ]; then
        return 1
    fi

    log_success "$product 静态站发布完成：noda-static/sites/$product/（$objs 个对象，与源一致，中继已拆除）"
}

# ============================================
# _publish_static_to_stg - preprod 桶发布：noda-static-stg/sites/<product>/（rclone 版）
# ============================================
# Jenkins 与 seaweedfs-stg 同机，S3 只绑 127.0.0.1:8333 直连，无需中继。
# 2026-09-30 rclone 化（同 prod：清单差量 + 服务端轮转）。凭据缺失/同步
# 失败/对账不符从告警升级为失败，防「stg 静默没发成、探活探的是旧内容」
# 让 preprod 门禁形同虚设。
_publish_static_to_stg()
{
    local product="$1"
    # #8 双后端：本机 .backend-fs 标记存在 → fs 路径（本地 rsync+mv+cp -al）；
    # 缺失 → 下方既有 s3 路径（回退锚，一字不动）
    if [ "$(stg_static_backend)" = "fs" ]; then
        _publish_static_to_stg_fs "$product" || return 1
        return 0
    fi
    local apps_dir="${NODA_APPS_DIR:-$PROJECT_ROOT/noda-apps}"
    local web_dir="$apps_dir/$STATIC_WEB_DIR"
    local endpoint="http://127.0.0.1:8333"

    local stg_a="" stg_s=""
    if [ -n "${STG_S3_ACCESS_KEY:-}" ] && [ -n "${STG_S3_SECRET_KEY:-}" ]; then
        stg_a="$STG_S3_ACCESS_KEY"; stg_s="$STG_S3_SECRET_KEY"
    else
        local stg_json="$PROJECT_ROOT/config/seaweedfs/s3.json"
        [ -f "$stg_json" ] || stg_json="$HOME/Project/noda-infra/config/seaweedfs/s3.json"
        if [ -f "$stg_json" ]; then
            stg_a=$(python3 -c "import json;d=json.load(open('$stg_json'));print(d['identities'][0]['credentials'][0]['accessKey'])" 2>/dev/null)
            stg_s=$(python3 -c "import json;d=json.load(open('$stg_json'));print(d['identities'][0]['credentials'][0]['secretKey'])" 2>/dev/null)
        fi
    fi
    if [ -z "$stg_a" ] || [ -z "$stg_s" ]; then
        log_error "stg S3 凭据缺失（STG_S3_ACCESS_KEY/SECRET_KEY 或 config/seaweedfs/s3.json）——preprod 桶发布中止"
        return 1
    fi

    local rc=0
    # S3 活性探测（build #60 实证：seaweedfs-stg 在构建高负载下会崩溃循环，
    # 约 40s 一个周期）——先等 S3 可列举再动手，最多 60s；探测用 30s 短看门狗
    local probe_ok="false" probe_i
    for probe_i in 1 2 3 4 5 6; do
        # ⚠️ 必须套子 shell：VAR=x func args 对【函数】调用时赋值会持久留存
        # （POSIX 语义，函数≠外部命令）——曾在探测后把 RC_MAX_DURATION=30 留在
        # 环境里，把正式 copy 的默认看门狗（时值 2400s，现 2700s）污染成 30s
        # （#564-#570 stg 同步六连败实证，26k 对象差量 30s 必死）
        if ( RC_MAX_DURATION=30 _rc "$endpoint" "$stg_a" "$stg_s" lsf "SW:noda-static-stg" >/dev/null 2>&1 ); then
            probe_ok="true"
            break
        fi
        log_warn "stg S3 未就绪（第 ${probe_i}/6 次探测），10s 后重试..."
        sleep 10
    done
    if [ "$probe_ok" != "true" ]; then
        log_error "stg S3 持续不可达（60s）——preprod 桶发布中止"
        return 1
    fi

    # 桶自愈（2026-09-13 实证：seaweedfs-stg 崩溃重建后桶元数据丢失，
    # preprod 全站 404）——rclone mkdir 幂等确保桶在位
    _rc "$endpoint" "$stg_a" "$stg_s" mkdir "SW:noda-static-stg" >/dev/null 2>&1 || true

    # 内容未变更判定（与 prod 路径同款；上一次 stg 发布成功过即有效，
    # 未成功过则桶内无指纹自然不跳）
    if _static_content_unchanged "$endpoint" "$stg_a" "$stg_s" "noda-static-stg" "sites/$product" "$web_dir/out"; then
        log_success "$product 内容未变更，跳过 stg 镜像与快照：noda-static-stg/sites/$product/"
        return 0
    fi

    # 发布前快照轮转（rclone 服务端 sync）
    if [ -n "$(_rc "$endpoint" "$stg_a" "$stg_s" lsf -R --files-only "SW:noda-static-stg/sites/$product/" 2>/dev/null | head -1)" ]; then
        _static_snapshot_rotate "$endpoint" "$stg_a" "$stg_s" "noda-static-stg" "$product"
    fi

    # 清单差量镜像
    if ! _static_manifest_sync "$endpoint" "$stg_a" "$stg_s" "noda-static-stg" "sites/$product" "$web_dir/out" "$product"; then
        log_error "preprod 桶（noda-static-stg）同步失败"
        return 1
    fi

    # stg 对象级对账（策略与 prod 同构；直连无中继截断问题，最终不符判失败）。
    # 计数走 mc 平铺列举——rclone 递归 lsf 分页行走会整子树漏报（#711/#712
    # snagme 570/11,930 实证，对象其实在桶），漏报→对账永假→发布被误杀
    local stg_src_objs stg_objs stg_attempt
    stg_src_objs=$(find "$web_dir/out" -type f -not -path '*/images/*' 2>/dev/null | wc -l | tr -d ' ')
    stg_objs=0
    local stg_mc_alias="reconcile-stg-${product}"
    local _stg_img_ex=""
    _static_images_frozen "$product" && _stg_img_ex="--exclude /images/**"
    mc alias set "$stg_mc_alias" "$endpoint" "$stg_a" "$stg_s" >/dev/null 2>&1 || true
    for stg_attempt in 1 2 3; do
        # images 冻结（#742）：计数过滤桶里 images 子树（不经发布通道删除）
        stg_objs=$(mc ls --recursive "$stg_mc_alias/noda-static-stg/sites/$product/" 2>/dev/null | grep -vE '(^|/)images/' | wc -l | tr -d ' ')
        if [ "${stg_objs:-0}" -eq "${stg_src_objs:-0}" ] && [ "${stg_objs:-0}" -gt 0 ]; then
            break
        fi
        log_warn "stg 桶列举 ${stg_objs:-0} ≠ 源 ${stg_src_objs:-0}——全量 sync 收敛（第 ${stg_attempt} 次），10s 后执行..."
        _rc "$endpoint" "$stg_a" "$stg_s" sync "$web_dir/out/" "SW:noda-static-stg/sites/$product/" $_stg_img_ex >/dev/null 2>&1 || true
        sleep 10
    done
    mc alias remove "$stg_mc_alias" >/dev/null 2>&1 || true
    if [ "${stg_objs:-0}" -lt "${stg_src_objs:-0}" ] || [ "${stg_objs:-0}" = "0" ]; then
        log_error "stg 桶对账失败：源 $stg_src_objs 个文件 ≠ 桶 ${stg_objs:-0} 个对象——preprod 内容可能不完整"
        rc=1
    fi
    # 哨兵单点校验（计数巧合对不上单点缺失）
    if [ "$rc" = "0" ]; then
        local sentinel="${STATIC_SENTINEL#out/}"
        if [ -f "$web_dir/out/$sentinel" ]; then
            if [ -z "$(_rc "$endpoint" "$stg_a" "$stg_s" lsf "SW:noda-static-stg/sites/$product/$sentinel" 2>/dev/null)" ]; then
                log_error "stg 哨兵对象缺失：sites/${product}/${sentinel}"
                rc=1
            fi
        fi
    fi

    if [ "$rc" = "0" ]; then
        # 产物指纹上送（同 prod，#574 实证 stg 桶指纹缺失）：对账通过后补送，
        # 内容未变更判定才能在下次同内容重发时命中；重试退避同 prod（vacuum 窗口）。
        local _fp_try
        for _fp_try in 1 2 3; do
            if ( RC_MAX_DURATION=120 _rc "$endpoint" "$stg_a" "$stg_s" copyto \
                    "$web_dir/out/.noda-artifact-hash" \
                    "SW:noda-static-stg/sites/$product/.noda-artifact-hash" ) 2>/dev/null; then
                break
            fi
            if [ "$_fp_try" = "3" ]; then
                log_warn "stg 产物指纹上送失败（下次同内容重发仍走全量，不影响本次发布）"
            else
                log_warn "stg 产物指纹上送第 ${_fp_try} 次失败（疑遇 vacuum），45s 后重试..."
                sleep 45
            fi
        done
        log_success "$product preprod 桶发布完成：noda-static-stg/sites/$product/"
    fi
    return $rc
}

# ============================================
# pipeline_verify_static_preprod - preprod 静态站探活（stg 桶发布后的验证关口）
# ============================================
# 链路：公网 *-preprod 域名 → r4s nginx（*-preprod server 块反代）→ Mac
# preprod-noda-static → seaweedfs-stg 桶。探活 URL 与各产品哨兵文件同源。
# 参数: $1 = PRODUCT
pipeline_verify_static_preprod()
{
    local product="$1"
    local retries="${E2E_MAX_RETRIES:-10}"
    local interval="${E2E_INTERVAL:-3}"
    local checks=""

    case "$product" in
        class)   checks="https://class-preprod.noda.co.nz/en|class preprod 静态壳" ;;
        www)     checks="https://www-preprod.noda.co.nz/|www preprod 首页" ;;
        admin)   checks="https://admin-preprod.noda.co.nz/login|admin preprod 登录页" ;;
        # 2026-12-14 #1819 判例：fa52815（#35 业主拍板接入）把 /en/ 剥前缀 map
        # 接入 preprod nginx 后 /en 按设计 301 归一，探活改根路径（与 www 同式）
        nearby)  checks="https://nearby-preprod.noda.co.nz/|nearby preprod 静态壳" ;;
        auth)    checks="https://auth-preprod.noda.co.nz/login|auth preprod 登录页" ;;
        comment) checks="https://comments-preprod.noda.co.nz/admin|comment preprod 占位页" ;;
        *)
            log_error "未知产品: ${product}（可选 class/www/admin/nearby/auth/comment）"
            return 1
            ;;
    esac

    local entry url label code i all_ok="true"
    while IFS= read -r entry; do
        [ -z "$entry" ] && continue
        url="${entry%%|*}"
        label="${entry#*|}"
        code="000"
        # sitemap 反代 Go 动态渲染（3.3 万 URL，20MB 级），10s 窗口恒超时假阴性
        # （2026-10-16 #850/#851 发版实证）——该类 URL 放宽到 40s
        local mt=10
        case "$url" in *sitemap.xml*) mt=40 ;; esac
        for i in $(seq 1 "$retries"); do
            code=$(curl -sk -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time "$mt" "$url" 2>/dev/null || echo "000")
            if [ "$code" = "200" ]; then
                break
            fi
            log_info "等待 $label → 200 ... (${i}/${retries}, HTTP ${code})"
            sleep "$interval"
        done
        if [ "$code" = "200" ]; then
            log_success "$label → 200 ($url)"
        else
            log_error "preprod 静态探活失败: $label ($url) 最后状态 HTTP ${code}"
            all_ok="false"
        fi
    done <<EOF
$checks
EOF

    if [ "$all_ok" != "true" ]; then
        return 1
    fi
    log_success "产品 $product preprod 静态站探活全部通过"
}

# ============================================
# _rc - rclone S3 访问（2026-09-30，替代已归档停维护的 minio mc）
# ============================================
# remote 配置全部走 env（RCLONE_CONFIG_*），无落盘配置文件——mc 的
# ~/.mc/config.json 曾是并发构建互踩点。--max-duration 内建墙钟看门狗
# （替代 mc_t：中继半死不再拖到 Jenkins 全局超时）。RC_MAX_DURATION 秒。
# 默认并发 8→16（noda-apps #103 第 7 条，2026-10-30）：蓝绿首轮全量 sync 走本
# 默认值，nearby 109k 对象实测 8 流≈128 obj/s（~62ms/对象 RTT 主导）占 #1119
# 全程 42%。内存纪律推演（同文件 _static_manifest_sync 处 34MB/并发流实测）：
# 16 流峰值≈基础 650MB+544MB≈1.2G=cgroup 2.5G 限额的 48%，zram swap 上线后
# 线上余量更宽；24 流是清单差量路径既有值、32 流历史上限（1.76G=88% 已否决）。
# 差量路径自带的 RC_TRANSFERS=24 覆盖不受影响。
# 用法: _rc <endpoint> <ak> <sk> <rclone 子命令...>
_rc()
{
    local endpoint="$1" ak="$2" sk="$3"; shift 3
    RCLONE_CONFIG_SW_TYPE=s3 \
    RCLONE_CONFIG_SW_PROVIDER=Other \
    RCLONE_CONFIG_SW_ENDPOINT="$endpoint" \
    RCLONE_CONFIG_SW_ACCESS_KEY_ID="$ak" \
    RCLONE_CONFIG_SW_SECRET_ACCESS_KEY="$sk" \
    RCLONE_TRANSFERS="${RC_TRANSFERS:-16}" \
    RCLONE_CHECKERS="${RC_CHECKERS:-32}" \
        rclone --max-duration "${RC_MAX_DURATION:-2700}s" "$@"
}

# ============================================
# 静态存储双后端原语（#8 SeaweedFS 退役，2026-11；fs 与 s3 并存期）
# ============================================
# 后端由目标机标记文件探测（.backend-fs 存在=fs，缺失=s3）——切换/回退只落/删
# 一个标记文件，Jenkins 配置零改动。fs 后端 = rsync 推送 + mv 原子蓝绿切换 +
# cp -al 硬链接快照；s3 后端 = 既有 seaweedfs 路径原样保留（回退锚，一字不动）。
# 探测失败（ssh 不通/根目录未建）一律回落 s3——行为与退役前完全一致。
# stg 静态根必须是 Jenkins 槽位无关的共享绝对路径（build 1165 实证）：各 job
# 按 BUILD_NUMBER 取模轮换 workspace，工作区级 static-stg 会被 checkout 清空
# （sites 丢失 + .backend-fs 标记消失 → 后端误判 s3 → 内容发进桶、容器却 bind
# 空工作区目录 → preprod 探活 404）。共享根一次播种（clonefile 种子），apps/
# shuotong/rollback 所有 job 与 compose 卷插值（经 export 透传）同根。
export STG_STATIC_ROOT="${STG_STATIC_ROOT:-$HOME/.jenkins/noda-apps/shared/static-stg}"
PROD_STATIC_ROOT="/mnt/mmc1-4/Noda/Static"

# prod_static_backend - 探测 r4s 生产静态后端（echo fs 或 s3；失败回落 s3）
prod_static_backend()
{
    [ "$(remote_exec "test -f $PROD_STATIC_ROOT/.backend-fs && echo fs || echo s3" 30 2>/dev/null)" = "fs" ] && echo fs || echo s3
}

# stg_static_backend - 探测本机 preprod 静态后端（echo fs 或 s3）
# 标记自愈（2026-12-16 发版门三连败判例 #1859-#1861）：外部清理把 shared/static-stg
# 整目录删走时 .backend-fs 一起消失 → fs 后端被误判 s3 → 探测 8333，而 seaweedfs-stg
# 容器在 #8 退役后已不存在 → Pre-prod 桶分支必败。仅当「目录在、标记缺、seaweedfs-stg
# 容器不存在（退役终态）」三条件齐备时重建标记并告警；真要回退 s3 后端的人会先重建
# seaweedfs-stg 容器，不会被误伤。
stg_static_backend()
{
    if [ -d "$STG_STATIC_ROOT" ] && [ ! -f "$STG_STATIC_ROOT/.backend-fs" ] \
        && ! docker inspect seaweedfs-stg >/dev/null 2>&1; then
        : > "$STG_STATIC_ROOT/.backend-fs"
        log_warn "STG_STATIC_ROOT 存在但 .backend-fs 缺失且 seaweedfs-stg 容器不存在——已重建 fs 后端标记（#1859-#1861 判例自愈）"
    fi
    [ -f "$STG_STATIC_ROOT/.backend-fs" ] && echo fs || echo s3
}

# _fs_static_content_unchanged - fs 后端「未变更跳过」判定
# 双条件口径同 _static_content_unchanged（内容树哈希+对象数；指纹文件随 rsync
# 整目录推送，无需 s3 路径的手动 copyto 上送）。STATIC_PUBLISH_FORCE=1 强制完整
# 发布——仅 fs 路径生效（s3 路径的 FORCE_STATIC_PUBLISH 不受影响）。
# 参数: $1=目标机指纹首行（可空） $2=out 目录
_fs_static_content_unchanged()
{
    if [ "${STATIC_PUBLISH_FORCE:-0}" = "1" ]; then
        log_info "STATIC_PUBLISH_FORCE=1，跳过未变更判定，走完整发布（fs）"
        return 1
    fi
    local fp="$2/.noda-artifact-hash"
    [ -f "$fp" ] || return 1
    [ -n "$1" ] || return 1
    local r_sha r_tree r_cnt l_sha l_tree l_cnt
    read -r r_sha r_tree r_cnt <<EOF
$1
EOF
    read -r l_sha l_tree l_cnt < "$fp"
    case "$r_sha" in
        *[!0-9a-f]*|'') return 1 ;;
    esac
    if [ "$r_tree" = "$l_tree" ] && [ "$r_cnt" = "$l_cnt" ]; then
        log_info "内容树一致（fs）：tree=${l_tree:0:12}… objects=${l_cnt}（git ${l_sha:0:12}…→${r_sha:0:12}…）→ 判定内容未变更"
        return 0
    fi
    return 1
}

# _fs_snapshot_prod - prod fs 发布前快照轮转（cp -al 硬链接，元数据级近零成本）
# 链命名 0 起：<p>-prev0（最新）… <p>-prev<N>（最旧）；MAX_STATIC_SNAPSHOTS 控层数
# （默认 1，与 s3 口径同值）。轮转 = 删最旧溢出层（prev<MAX-1>，满链时被挤出）→
# 深到浅 rename 外移（rename 同设备零拷贝）→ cp -al 当前主目录 → prev0——prev0
# 即「上一版」回滚锚（对齐 s3 发布前轮转语义：快照先于切换落盘）。
# 超过 MAX 的历史残留层（调小配置遗留）不轮转不清理——同 s3 -prev2 残留判例。
# cp -al 失败（跨设备/FS 不支持硬链）降级 cp -a 全量拷贝；快照失败仅告警绝不
# 阻塞发布（主目录未动，$p-old 切换锚仍在）。参数: $1=product
_fs_snapshot_prod()
{
    local product="$1"
    local root="$PROD_STATIC_ROOT/sites"
    local max_snap="${MAX_STATIC_SNAPSHOTS:-1}"
    if ! remote_exec "test -d $root/$product"; then
        log_info "首次发布（$product 主目录不存在），跳过快照（fs）"
        return 0
    fi
    local i
    remote_exec "rm -rf $root/$product-prev$((max_snap - 1))" || true
    i=$((max_snap - 1))
    while [ "$i" -ge 1 ]; do
        remote_exec "mv $root/$product-prev$((i - 1)) $root/$product-prev$i 2>/dev/null" || true
        i=$((i - 1))
    done
    # prev0 残留保险清除（防 cp 落进已存在目录变嵌套拷贝）后硬链快照
    if remote_exec "rm -rf $root/$product-prev0; cp -al $root/$product $root/$product-prev0 2>/dev/null"; then
        log_info "快照轮转完成（fs）：$product → $product-prev0（cp -al 硬链接）"
    else
        remote_exec "rm -rf $root/$product-prev0 2>/dev/null" || true
        if remote_exec "cp -a $root/$product $root/$product-prev0"; then
            log_warn "cp -al 不可用（跨设备/FS 限制），已降级 cp -a 全量快照（fs，$product-prev0）"
        else
            log_warn "快照失败（fs，$product-prev0）——回滚锚点未更新，不影响本次发布"
        fi
    fi
    return 0
}

# _fs_snapshot_stg - stg fs 发布前快照轮转（本机，同 _fs_snapshot_prod 逻辑）
_fs_snapshot_stg()
{
    local product="$1"
    local root="$STG_STATIC_ROOT/sites"
    local max_snap="${MAX_STATIC_SNAPSHOTS:-1}"
    if [ ! -d "$root/$product" ]; then
        log_info "首次发布（$product 主目录不存在），跳过快照（fs stg）"
        return 0
    fi
    local i
    rm -rf "$root/$product-prev$((max_snap - 1))" 2>/dev/null || true
    i=$((max_snap - 1))
    while [ "$i" -ge 1 ]; do
        mv "$root/$product-prev$((i - 1))" "$root/$product-prev$i" 2>/dev/null || true
        i=$((i - 1))
    done
    rm -rf "$root/$product-prev0" 2>/dev/null || true
    if cp -al "$root/$product" "$root/$product-prev0" 2>/dev/null; then
        log_info "快照轮转完成（fs stg）：$product → $product-prev0（cp -al 硬链接）"
    elif cp -a "$root/$product" "$root/$product-prev0" 2>/dev/null; then
        log_warn "cp -al 不可用（本机 FS 限制），已降级 cp -a 全量快照（fs stg，$product-prev0）"
    else
        log_warn "快照失败（fs stg，$product-prev0）——回滚锚点未更新，不影响本次发布"
    fi
    return 0
}

# _fs_switch_prod - prod fs 原子蓝绿切换（mv 双跳，语义对齐 s3 蓝绿切换）：
# mv1 失败=主目录未动；mv2 失败=自动反向 mv 回滚。残留 $p-old 先清——mv 落在
# 已存在目录会嵌套进目标而非报错，不清会静默损坏目录树（与 weed fs.mv 的
# 覆盖语义不同，这是 POSIX mv 的坑）。参数: $1=product；返回 0=切换成功
_fs_switch_prod()
{
    local product="$1"
    local root="$PROD_STATIC_ROOT/sites"
    if remote_exec "test -d $root/$product"; then
        log_info "蓝绿切换 [1/2]（fs）：主目录 → $product-old（回滚锚点）..."
        if ! remote_exec "cd $root && rm -rf $product-old && mv $product $product-old"; then
            log_error "mv 主目录→old 失败（fs）——绿目录保留（下次 rsync 增量复用），主目录未动"
            return 1
        fi
    else
        log_info "首次发布（$product 主目录不存在），跳过 mv1（fs）"
    fi
    if ! remote_exec "cd $root && mv $product-green $product"; then
        if remote_exec "test -d $root/$product-old"; then
            if remote_exec "cd $root && mv $product-old $product"; then
                log_warn "mv green→主目录失败，已回滚（主目录=旧版，fs）"
            else
                log_error "mv green→主目录失败且回滚失败——主目录缺失！立即人工：ssh $R4S_HOST mv $root/$product-old $root/$product"
            fi
        fi
        return 1
    fi
    log_success "蓝绿切换完成（fs，mv 原子换名，旧版保留于 $product-old）"
    return 0
}

# _fs_switch_stg - stg fs 原子蓝绿切换（本机，同 _fs_switch_prod 逻辑）
_fs_switch_stg()
{
    local product="$1"
    local root="$STG_STATIC_ROOT/sites"
    if [ -d "$root/$product" ]; then
        log_info "蓝绿切换 [1/2]（fs stg）：主目录 → $product-old（回滚锚点）..."
        if ! (cd "$root" && rm -rf "$product-old" && mv "$product" "$product-old"); then
            log_error "mv 主目录→old 失败（fs stg）——绿目录保留，主目录未动"
            return 1
        fi
    else
        log_info "首次发布（$product 主目录不存在），跳过 mv1（fs stg）"
    fi
    if ! (cd "$root" && mv "$product-green" "$product"); then
        if [ -d "$root/$product-old" ]; then
            if (cd "$root" && mv "$product-old" "$product"); then
                log_warn "mv green→主目录失败，已回滚（主目录=旧版，fs stg）"
            else
                log_error "mv green→主目录失败且回滚失败——主目录缺失！立即人工：mv $root/$product-old $root/$product"
            fi
        fi
        return 1
    fi
    log_success "蓝绿切换完成（fs stg，mv 原子换名，旧版保留于 $product-old）"
    return 0
}

# _static_images_frozen - images 冻结面判定（#742 仓库去二进制化，2026-12-19）。
# nearby 的 images 树（~1.43G/16k 文件）源上桶、仓库不再持有（public/images 已
# untrack）→ out/ 与 .noda-manifest 从此不含 images。所有发布路径的「删除面」
# 必须把 images 排除，否则下一班发布按清单差集/全量 sync 把桶里 16k 张图全删
# （清桶事故面）；对账计数两侧同步排除（images 树不参与蓝绿 diff，随 cp -al
# 快照/old 锚原地随行）。仅 nearby 冻结；其余产品 public/images 仍随 out 发布。
# 参数: $1=product
_static_images_frozen() { [ "$1" = "nearby" ]; }

# _static_images_filter_list - 冻结时从清单差集列表剔除 images/ 条目。
# ⚠️ grep 退出码与 mv 解耦：差集全部为 images（#742 场景 deleted=全部 16k 图）
# 时 grep -v 零输出退出 1，&& 短路会让过滤失效——恰在最危险场景失效。
# 参数: $1=product $2=列表文件
_static_images_filter_list()
{
    _static_images_frozen "$1" || return 0
    [ -f "$2" ] || return 0
    grep -v '^images/' "$2" > "$2.noimg" || true
    mv "$2.noimg" "$2" 2>/dev/null || true
}

# ============================================
# _static_pool_replant_guard - nearby pool/ 切换后回补守卫（#784，2026-12-26）
# ============================================
# 池（sites/<p>/images/nearby/pool，构建期生成 ≈535 文件）是冻结树资产：
# out/.noda-manifest 不含 images，蓝绿切换后 live 是否带池完全取决于切换路径
# 是否把 images 带齐——
#   fs 差量路径（cp -al 克隆 live→green）天然带池；
#   fs 全量 rsync 兜底路径 --exclude=/images/ → 绿目录无池，mv2 后 live 裸奔
#     （12-25 P1 事故形态：池缺 33 分钟才被人工发现，CDN 404 放大 7 天）；
#   s3 路径 images 回植有静默跳过分支（lsf old/images 瞬断返回空 → 无日志跳过）。
# 本守卫在切换成功后数 live 池文件数：≥POOL_MIN_FILES（默认 500，canonical
# 535 留 6.5% 余量，env 可覆盖）即过；不足则从同产品 -old 回滚锚的池子树回补：
#   live 池目录整体缺失 → mv rename 零拷贝回植（原子，目标不存在才 mv——
#     不覆盖任何新鲜班次产物；池是冻结树非发布产物，「新鲜」概念不适用，
#     rename 语义天然保证不覆盖）；
#   live 池目录部分缺失 → cp -aln 硬链接补缺（-n 不覆盖已有文件；跨设备降级
#     cp -an，再降级 cp -an 失败只告警交探测门兜底）。
# 回补后仍 < 阈值 → log_error + 返回 1（班 FAILURE → 触发侧 TG 告警）；
# 切换不回滚——站点主体已在服务，缺池要的是「班内红」而不是回到旧版。
# 参数: $1=product $2=backend（fs|s3） $3=endpoint（s3 必填） $4=ak $5=sk
# 返回: 0=池在位或回补后达标；1=回补后仍 < 阈值；非 nearby 恒 0
POOL_MIN_FILES="${POOL_MIN_FILES:-500}"
POOL_SUBTREE="images/nearby/pool"
_static_pool_replant_guard()
{
    local product="$1" backend="$2" endpoint="${3:-}" ak="${4:-}" sk="${5:-}"
    _static_images_frozen "$product" || return 0
    local live_n old_n
    if [ "$backend" = "fs" ]; then
        local root="$PROD_STATIC_ROOT/sites"
        live_n=$(remote_exec "find $root/$product/$POOL_SUBTREE -type f 2>/dev/null | wc -l" 120 2>/dev/null | tr -d '[:space:]') || live_n=0
        [ -z "$live_n" ] && live_n=0
        if [ "$live_n" -ge "$POOL_MIN_FILES" ]; then
            log_info "pool 守卫（fs）：live 池 ${live_n} 文件 ≥ ${POOL_MIN_FILES}，在位（#784）"
            return 0
        fi
        old_n=$(remote_exec "find $root/$product-old/$POOL_SUBTREE -type f 2>/dev/null | wc -l" 120 2>/dev/null | tr -d '[:space:]') || old_n=0
        [ -z "$old_n" ] && old_n=0
        if [ "${old_n:-0}" -eq 0 ]; then
            log_error "pool 守卫（fs）：live 池仅 ${live_n} 且 -old 锚无池可回补（${old_n}）——池面失守且无自救源，班内红（#784）"
            return 1
        fi
        log_warn "pool 守卫（fs）：live 池仅 ${live_n} < ${POOL_MIN_FILES}，从 -old 锚回补（${old_n} 文件，#784）..."
        if [ "$live_n" -eq 0 ]; then
            # 整池缺失：rename 回植（mv 目标不存在语义 = 零覆盖）
            if remote_exec "mkdir -p $root/$product/images/nearby && mv $root/$product-old/$POOL_SUBTREE $root/$product/$POOL_SUBTREE"; then
                log_success "pool 守卫（fs）：rename 回植完成（#784）"
            else
                log_error "pool 守卫（fs）：rename 回植失败——立即人工：ssh $R4S_HOST mv $root/$product-old/$POOL_SUBTREE $root/$product/$POOL_SUBTREE"
                return 1
            fi
        else
            # 部分缺失：硬链接补缺（-n 不覆盖已有）
            if remote_exec "cp -aln $root/$product-old/$POOL_SUBTREE/. $root/$product/$POOL_SUBTREE/" \
                || remote_exec "cp -an $root/$product-old/$POOL_SUBTREE/. $root/$product/$POOL_SUBTREE/"; then
                log_success "pool 守卫（fs）：cp -aln 补缺完成（#784）"
            else
                log_error "pool 守卫（fs）：cp 补缺失败（-aln 与 -an 皆败）——池面不齐，交探测门红班（#784）"
            fi
        fi
    else
        # s3 后端（seaweedfs）：计数走 mc 平铺列举（#711/#712 判例：rclone 递归
        # lsf 按目录分页会整子树漏报，对账/计数一律 mc）
        local mc_alias="pool-guard-${product}"
        mc alias set "$mc_alias" "$endpoint" "$ak" "$sk" >/dev/null 2>&1 || true
        live_n=$(mc ls --recursive "$mc_alias/noda-static/sites/$product/$POOL_SUBTREE/" 2>/dev/null | wc -l | tr -d ' ')
        mc alias remove "$mc_alias" >/dev/null 2>&1 || true
        if [ "${live_n:-0}" -ge "$POOL_MIN_FILES" ]; then
            log_info "pool 守卫（s3）：live 池 ${live_n} 文件 ≥ ${POOL_MIN_FILES}，在位（#784）"
            return 0
        fi
        log_warn "pool 守卫（s3）：live 池仅 ${live_n:-0} < ${POOL_MIN_FILES}，从 -old 锚回补（#784）..."
        if [ "${live_n:-0}" -eq 0 ]; then
            # 整池缺失：fs.mv 元数据 rename（零对象拷贝，目标不存在=零覆盖）
            if _weed_fs_mv "/buckets/noda-static/sites/$product-old/$POOL_SUBTREE" "/buckets/noda-static/sites/$product/$POOL_SUBTREE"; then
                log_success "pool 守卫（s3）：fs.mv 回植完成（#784）"
            else
                log_error "pool 守卫（s3）：fs.mv 回植失败（old 锚无池？）——班内红（#784）"
                return 1
            fi
        else
            # 部分缺失：rclone copy 增量补缺（只补缺失/校和不齐对象，不清删除面）
            if _rc "$endpoint" "$ak" "$sk" copy "SW:noda-static/sites/$product-old/$POOL_SUBTREE" "SW:noda-static/sites/$product/$POOL_SUBTREE/" >/dev/null 2>&1; then
                log_success "pool 守卫（s3）：rclone copy 补缺完成（#784）"
            else
                log_error "pool 守卫（s3）：rclone copy 补缺失败——池面不齐，交探测门红班（#784）"
            fi
        fi
    fi
    # 回补后复核
    if [ "$backend" = "fs" ]; then
        live_n=$(remote_exec "find $PROD_STATIC_ROOT/sites/$product/$POOL_SUBTREE -type f 2>/dev/null | wc -l" 120 2>/dev/null | tr -d '[:space:]') || live_n=0
    else
        local mc_alias2="pool-guard2-${product}"
        mc alias set "$mc_alias2" "$endpoint" "$ak" "$sk" >/dev/null 2>&1 || true
        live_n=$(mc ls --recursive "$mc_alias2/noda-static/sites/$product/$POOL_SUBTREE/" 2>/dev/null | wc -l | tr -d ' ')
        mc alias remove "$mc_alias2" >/dev/null 2>&1 || true
    fi
    [ -z "$live_n" ] && live_n=0
    if [ "${live_n:-0}" -lt "$POOL_MIN_FILES" ]; then
        log_error "pool 守卫：回补后 live 池 ${live_n:-0} 仍 < ${POOL_MIN_FILES}——班内红（#784）；排查池真源（nearby/web/public/images/nearby/pool → push-images 白名单外需专项通道）"
        return 1
    fi
    log_success "pool 守卫通过：live 池 ${live_n:-0} 文件（#784）"
    return 0
}

# _rsync_changed_parallel - 绿目录差量并行传输（noda-infra#50，2026-12-20）。
# 历史单进程 rsync --files-from 逐文件推送实测 ~18 对象/秒（#2037：13,121 对象
# 725s）——瓶颈是每文件串行往返（SSH RTT + delta 基线读 + 目标 SD/eMMC 逐文件
# 创建），非带宽。这里把 changed 清单切成 N 份互斥分片，N 个 rsync 并发同推
# 同一 green 目录：
#   - 文件集互斥（清单 diff 语义保证）→ 目标目录相同也无写冲突；
#   - rsync 默认 temp+rename 断开硬链接（蓝绿隔离红线不变，禁 --inplace）；
#   - --whole-file 跳过 delta 基线读：清单差量文件本就是内容哈希有差，整文件
#     直传更省每文件两次往返。
# 并发真连接 + 错峰发射（#50 三判例演进）：
#   ① dropbear 未认证连接上限 ~5，第 6 条并发建连被 kex reset（#2056 判例：
#      8 分片同发 → 分片 6/8、7/8、8/8 全灭）→ 分片间隔 STATIC_RSYNC_STAGGER
#      （默认 1s）错峰，前一连接完成认证后下一分片才建连，未认证窗口恒 ≤1；
#   ② 不用 ControlMaster：mux 单 TCP 内 channel 被 dropbear 串行处理，
#      #2059 实测 45 对象/秒聚合（13k 传输 288s）vs #2056 真连接 ~234 对象/秒
#      （1405 对象 ≤6s）——真连接才拿得到 8 倍并发；
#   ③ 分片失败 fail-closed（返回 1 → 调用方 set -e 中止发布，不切换）：
#      对账门只数文件数不校验内容（#2056 判例：分片失败后 green 里旧内容
#      硬链接照样凑数 → 内容盲区静默上线），「不阻断+收敛」语义已被判例
#      否决；蓝绿红线=绝不带伤切换。
# STATIC_RSYNC_PARALLEL=1 回退历史单进程路径（回滚锚，|| true 语义不变）。
# 参数: $1=changed清单 $2=源目录 $3=目标目录（可含 host:） $4=ssh命令串（本机传空串）
# 返回: 0=全部分片成功；1=有分片失败（单进程回退路径恒 0）
_RSYNC_PARALLEL_DEFAULT=8
_RSYNC_STAGGER_DEFAULT=1
_RSHARD_MIN=250
_rsync_changed_parallel()
{
    local changed="$1" src="$2" dst="$3" ssh_cmd="$4"
    local parallel="${STATIC_RSYNC_PARALLEL:-$_RSYNC_PARALLEL_DEFAULT}"
    case "$parallel" in ''|*[!0-9]*) parallel=$_RSYNC_PARALLEL_DEFAULT ;; esac
    local n
    n=$(wc -l < "$changed" | tr -d ' ')
    if [ "$parallel" -le 1 ] || [ "$n" -le "$_RSHARD_MIN" ]; then
        log_info "绿目录差量传输（单进程）：${n} 对象"
        rsync -a --files-from="$changed" ${ssh_cmd:+-e "$ssh_cmd"} "$src/" "$dst/" || true
        return 0
    fi
    local shards=$(( (n + _RSHARD_MIN - 1) / _RSHARD_MIN ))
    [ "$shards" -gt "$parallel" ] && shards=$parallel
    local shard_size=$(( (n + shards - 1) / shards ))
    local stagger="${STATIC_RSYNC_STAGGER:-$_RSYNC_STAGGER_DEFAULT}"
    case "$stagger" in ''|*[!0-9]*) stagger=$_RSYNC_STAGGER_DEFAULT ;; esac
    local work
    work=$(mktemp -d /tmp/noda-rsync-shards.XXXXXX)
    split -l "$shard_size" "$changed" "$work/shard."
    local _pid_map="" _sh _i=0
    for _sh in "$work"/shard.*; do
        [ -f "$_sh" ] || continue
        # 错峰：非首分片先等 stagger 秒再建连——上一连接已过 dropbear 未认证窗
        if [ -n "$_pid_map" ] && [ "$stagger" -gt 0 ]; then
            sleep "$stagger"
        fi
        _i=$((_i + 1))
        log_info "绿目录差量并行传输（#50）：分片 ${_i}/${shards}（$(wc -l < "$_sh" | tr -d ' ') 对象）"
        rsync -a --files-from="$_sh" --whole-file ${ssh_cmd:+-e "$ssh_cmd"} \
            "$src/" "$dst/" > "$work/log.$_i" 2>&1 &
        _pid_map="$_pid_map $!=${_i}"
    done
    local _pair _pid _idx _rc_fail=0
    for _pair in $_pid_map; do
        _pid="${_pair%%=*}"
        _idx="${_pair##*=}"
        if ! wait "$_pid"; then
            _rc_fail=$((_rc_fail + 1))
            log_warn "并行分片 ${_idx}/${shards} 失败（fail-closed，不切换）：$(tail -c 200 "$work/log.$_idx" 2>/dev/null | tr '\n' ' ')"
        fi
    done
    rm -rf "$work"
    if [ "$_rc_fail" -gt 0 ]; then
        log_error "绿目录差量并行传输：${_rc_fail}/${shards} 分片失败——发布中止（蓝绿不切换，内容盲区判例 #2056）"
        return 1
    fi
    return 0
}

# ============================================
# 绿目录内容校验门（noda-infra#51，2026-12-20）
# ============================================
# 文件数对账（find|wc -l 两侧相等即过）存在内容盲区：#2056 判例——分片失败后
# green 里旧内容硬链接照样占位凑数，数量相等、内容陈旧 → SUCCESS + 切换 =
# 部分页面旧内容静默上线。#50 已在传输层 fail-closed（分片失败中止发布），
# 本门是对账层的内容级兜底：切换前按 .noda-manifest（新清单=切换契约）抽样
# sha256 核对 green 侧文件内容，抽中不一致/目标侧哈希失败即拒绝切换
# （fail-closed，绝不带伤切换）。
# 抽样规模 STATIC_CONTENT_VERIFY_RATIO（百分比；0=关闭不建议；100=全量）：
#   默认 3%（floor 32 / cap 400）。依据（2026-12-20 r4s 实测，iStoreOS aarch64
#   BusyBox sha256sum）：
#   - 纯哈希吞吐 ~35MB/s（640MiB/19s，管道喂零）；
#   - green 挂载面（mmc ext4）随机小文件读 ~20ms/文件（200 文件 4s）；
#   - 静态树以小文件为主 → 单文件均摊 ~25ms → cap 400 ≈ 10s；
#   - Deploy ≤300s 门切 ~20s 给内容门：大差量班次传输已贴近门值（#2062：
#     13,032 对象 293.5s），400×25ms 取一半余量；
#   - 3% × nearby ~13k 树 ≈ 390 ≤ cap；floor 32 保证小产品（admin 几十对象）
#     有最低检出面。
#   实弹班超预算 → 调低比例（1% ≈ 130 文件 ~3.3s）并留档。
# images 冻结面（#742）：out/ 与清单本不含 images，抽样再按 images/ 前缀
#   双保险剔除——与现守卫同口径（16k images 不参与内容门）。
_STATIC_CONTENT_GATE_RATIO_DEFAULT=3
_STATIC_CONTENT_GATE_MIN=32
_STATIC_CONTENT_GATE_MAX=400

# _green_content_pick - 从清单随机抽 n 行（冻结产品剔 images/ 前缀）。
# macOS BSD sort 无 -R——awk rand 打键 + 排序取前 n（可移植）。
# 参数: $1=product $2=清单 $3=样本数 $4=输出样本文件（全行 <sha>  <./path> 格式）
_green_content_pick()
{
    local product="$1" manifest="$2" n="$3" out_list="$4"
    if _static_images_frozen "$product"; then
        grep -v '  \./images/' "$manifest" > "$out_list" || true
    else
        cat "$manifest" > "$out_list"
    fi
    local total
    total=$(wc -l < "$out_list" | tr -d ' ')
    [ "$n" -gt "$total" ] && n=$total
    if [ "$n" -lt "$total" ]; then
        awk -v seed="$RANDOM-$$-$total" 'BEGIN { srand(seed) } { print rand() "\t" $0 }' "$out_list" \
            | LC_ALL=C sort -k1,1 | head -n "$n" | cut -f2- > "$out_list.s"
        mv "$out_list.s" "$out_list"
    fi
}

# _green_content_verify - 内容校验门本体：抽样清单条目 → 目标侧一趟 sha256 →
# 与清单逐条比对。任何不一致/文件缺失/目标侧哈希失败 = rc 1（fail-closed）。
# 单趟执行（一条 ssh 内 cd+xargs 哈希全部样本，非逐文件往返——逐文件 ssh 往返
# 每条 ~200ms 会把预算打爆）；样本经 stdin 喂 xargs（同绿目录控删 dchunk 先例）。
# 参数: $1=product $2=本地清单（out/.noda-manifest） $3=green 目录（remote 模式
#       下为 r4s 路径，拼入 ssh 命令串） $4=模式（remote=r4s 经 remote_exec /
#       local=本机直哈希，macOS 无 coreutils 时 shasum 兜底）
# 返回: 0=抽中全对；1=不一致或无法确认（不切换）
_green_content_verify()
{
    local product="$1" manifest="$2" green_dir="$3" mode="${4:-remote}"
    local ratio="${STATIC_CONTENT_VERIFY_RATIO:-$_STATIC_CONTENT_GATE_RATIO_DEFAULT}"
    case "$ratio" in ''|*[!0-9]*) ratio=$_STATIC_CONTENT_GATE_RATIO_DEFAULT ;; esac
    if [ "$ratio" -le 0 ]; then
        log_warn "内容校验门已关闭（STATIC_CONTENT_VERIFY_RATIO=0）——切换无内容级防线（不建议，#51）"
        return 0
    fi
    if [ ! -s "$manifest" ]; then
        # ⚠️ 变量后接全角字符必须加大括号：bash 3.2 在 UTF-8 locale 下会把全角
        # 括号字节连进变量名（unbound variable 假报；C locale 正常——Jenkins
        # 环境未爆但本机/开发环境必炸，$manifest（ 形态禁用）
        log_error "内容校验门：清单缺失/为空（${manifest}）——不切换"
        return 1
    fi
    local total
    total=$(wc -l < "$manifest" | tr -d ' ')
    local n=$(( (total * ratio + 99) / 100 ))
    [ "$n" -lt "$_STATIC_CONTENT_GATE_MIN" ] && n=$_STATIC_CONTENT_GATE_MIN
    [ "$n" -gt "$_STATIC_CONTENT_GATE_MAX" ] && n=$_STATIC_CONTENT_GATE_MAX
    local work
    work=$(mktemp -d /tmp/noda-content-gate.XXXXXX) || { log_error "内容校验门：临时目录创建失败"; return 1; }
    _green_content_pick "$product" "$manifest" "$n" "$work/sample"
    local nsample
    nsample=$(wc -l < "$work/sample" | tr -d ' ')
    # 样本行 → 纯路径列。清单行定长格式 <64hex>␣␣<./path>，第 67 字符起为路径，
    # 含空格路径安全（与清单 diff 的空格守卫同源认知）；comm 需有序输入
    cut -c67- "$work/sample" | LC_ALL=C sort > "$work/sample.paths"
    local sha_cmd got
    if [ "$mode" = "local" ] && ! command -v sha256sum >/dev/null 2>&1; then
        sha_cmd="shasum -a 256"   # macOS 本机无 coreutils sha256sum 时兜底（同为两空格格式）
    else
        sha_cmd="sha256sum"
    fi
    # xargs 部分失败 rc=123（个别文件缺失）不得清掉已产出的哈希——缺多少交给
    # 下方 ngot≠nsample 判缺（|| : 只吞退出码，保留部分 stdout；ssh 全挂则
    # stdout 为空，同样落入缺失败支）
    if [ "$mode" = "remote" ]; then
        got=$(remote_exec "cd $green_dir && xargs -r $sha_cmd" 120 < "$work/sample.paths" 2>/dev/null | tr -d '\r') || :
    else
        got=$( (cd "$green_dir" && xargs -r $sha_cmd) < "$work/sample.paths" 2>/dev/null | tr -d '\r') || :
    fi
    printf '%s\n' "$got" | sed '/^$/d' > "$work/got"
    local ngot
    ngot=$(wc -l < "$work/got" | tr -d ' ')
    if [ "$ngot" -ne "$nsample" ]; then
        cut -c67- "$work/got" | LC_ALL=C sort > "$work/got.paths"
        local missing
        missing=$(comm -23 "$work/sample.paths" "$work/got.paths" | head -5 | tr '\n' ' ')
        log_error "内容校验门：目标侧哈希 ${ngot} 个 ≠ 抽样 ${nsample}（文件缺失/哈希失败：${missing:-输出为空}）——不切换（#51 fail-closed）"
        rm -rf "$work"
        return 1
    fi
    # 不一致检测：got 行哈希 vs 清单行哈希（按定长 64hex+两空格解析，空格路径安全）
    local bad
    bad=$(awk 'NR==FNR { m[substr($0, 67)] = substr($0, 1, 64); next }
         { p = substr($0, 67); if (!(p in m) || m[p] != substr($0, 1, 64)) print p }' \
            "$manifest" "$work/got" | head -5 | tr '\n' ' ')
    if [ -n "$bad" ]; then
        log_error "内容校验门：green 内容与清单哈希不符（#2056 内容盲区判例形态）：${bad}——不切换，主目录保持旧版（修复：r4s 删除 live/.noda-manifest 触发下一班全量 rsync 收敛）"
        rm -rf "$work"
        return 1
    fi
    rm -rf "$work"
    log_info "内容校验门通过（${mode}）：抽样 ${nsample}/${total}（ratio ${ratio}%，sha256 全对）"
    return 0
}

# _publish_static_to_prod_fs - prod fs 后端发布（#8：rsync 推送 + mv 蓝绿切换 +
# cp -al 快照）。无中继/无 S3 凭据/无 mc 对账/无 vacuum 交互。绿目录全量 rsync
# （--delete 收敛上次残留）→ 文件数对账（3 次收敛重试，不平绝不切换，对齐 s3
# 蓝绿口径）→ 内容校验门（#51 抽样 sha256）→ 快照轮转 → mv 双跳切换 → 哨兵。
# 参数: $1=product
_publish_static_to_prod_fs()
{
    local product="$1"
    local min_objs="$STATIC_MIN_OBJS"
    local apps_dir="${NODA_APPS_DIR:-$PROJECT_ROOT/noda-apps}"
    local web_dir="$apps_dir/$STATIC_WEB_DIR"
    local out_dir="$web_dir/out"
    local root="$PROD_STATIC_ROOT/sites"

    log_info "prod 静态后端=fs（.backend-fs 标记）：rsync 蓝绿发布 → $root/$product/"
    # 目标根幂等兜底（M1 建根；不动 .backend-fs 标记）
    if ! remote_exec "mkdir -p $root"; then
        log_error "无法创建 ${root}（r4s）"
        return 1
    fi

    # 内容未变更判定（同 s3 路径语义：指纹一致整段跳过）
    local remote_fp
    remote_fp=$(remote_exec "cat $root/$product/.noda-artifact-hash 2>/dev/null | head -1" 30 2>/dev/null | head -1 || true)
    if _fs_static_content_unchanged "$remote_fp" "$out_dir"; then
        log_success "$product 内容未变更，跳过镜像与快照（fs）：$root/$product/"
        return 0
    fi

    # 绿目录填充（#708 性能批，2026-12-19）：原 `rsync -az --delete` 每班全量
    # 重推 ~10G/29k 对象（新构建 mtime 全新 → size+mtime 比较全差量）。改
    # 「硬链接快照 + 清单差量」：cp -al 瞬时克隆 live → green（零数据拷贝），
    # 按 .noda-manifest 内容 diff 只传变更/新增（rsync temp+rename 断开共享
    # inode，live 旧内容不受污染——蓝绿隔离红线，禁 --inplace）、分块 rm 删除。
    # live 缺席/清单缺失/含空格路径（首发/异常）→ 回退全量 rsync（历史路径
    # 一字不动）。推送失败不单独处理——下方文件数对账失败自会走全量 rsync 收敛。
    local _live_dir="$root/$product"
    local _green_dir="$root/$product-green"
    # ⚠️ 不用 ControlMaster 复用（#50 双判例）：mux 把 8 分片压进单条 TCP，
    # dropbear 单进程串行处理 channel → 每分片逐文件往返排队（#2059 实测
    # 45 对象/秒聚合、13k 传输 288s）；真连接各自独立 dropbear 子进程真并发
    # （#2056 判例 5 分片同窗 ~234 对象/秒）。并发真连接撞 dropbear 未认证
    # 上限（~5，第 6 条起 kex reset）由 _rsync_changed_parallel 错峰发射规避。
    local rsync_ssh="ssh -o StrictHostKeyChecking=no -o ServerAliveInterval=10 -o ServerAliveCountMax=6"
    if [ -n "${SSH_KEY_FILE:-}" ]; then
        rsync_ssh="ssh -i $SSH_KEY_FILE -o StrictHostKeyChecking=no -o ServerAliveInterval=10 -o ServerAliveCountMax=6"
    fi
    # images 冻结面（#742）：--delete 的收敛语义必须跳过 images 树（out 不含
    # images，不排除=按 --delete 把 live 里 16k 张图删光）；对账 find 同步排除
    local _img_ex=""
    _static_images_frozen "$product" && _img_ex="--exclude=/images/"
    if [ "$(remote_exec "test -f $_live_dir/.noda-manifest && echo y || echo n" 30 2>/dev/null | tr -d '[:space:]')" = "y" ] \
        && remote_exec "rm -rf $_green_dir && cp -al $_live_dir $_green_dir"; then
        local _work; _work=$(mktemp -d /tmp/noda-fs-diff.XXXXXX) || _work=""
        if [ -n "$_work" ] \
            && remote_exec "cat $_live_dir/.noda-manifest" > "$_work/remote.manifest" 2>/dev/null \
            && [ -s "$_work/remote.manifest" ] \
            && ! grep -qE '^[0-9a-f]{64}  \./.* ' "$_work/remote.manifest" "$out_dir/.noda-manifest" 2>/dev/null; then
            awk 'NR==FNR { r[substr($2, 3)] = $1; next }
                 { p = substr($2, 3); if (!(p in r) || r[p] != $1) print p }' \
                "$_work/remote.manifest" "$out_dir/.noda-manifest" > "$_work/changed"
            awk 'NR==FNR { l[substr($2, 3)] = $1; next }
                 { p = substr($2, 3); if (!(p in l)) print p }' \
                "$out_dir/.noda-manifest" "$_work/remote.manifest" > "$_work/deleted"
            # images 冻结（#742）：out 清单不含 images → 差集会把桶里 16k 图全判
            # 删除——两个差集列表先剔 images/ 条目再计数控删
            _static_images_filter_list "$product" "$_work/changed"
            _static_images_filter_list "$product" "$_work/deleted"
            local _n_ch _n_del
            _n_ch=$(wc -l < "$_work/changed" | tr -d ' ')
            _n_del=$(wc -l < "$_work/deleted" | tr -d ' ')
            log_info "绿目录差量（fs #708）：cp -al 快照 + 传 ${_n_ch} 删 ${_n_del}（总 $(wc -l < "$out_dir/.noda-manifest" | tr -d ' ')）"
            if [ "$_n_del" -gt 0 ]; then
                # 删除走分块 rm（--files-from 无法表达「源缺应删」；500 行/块防
                # ssh 命令行溢出）。仅作用 green——live 旧版硬链接不受影响。
                split -l 500 "$_work/deleted" "$_work/dchunk."
                local _dch
                for _dch in "$_work"/dchunk.*; do
                    [ -f "$_dch" ] || continue
                    remote_exec "cd $_green_dir && xargs -r rm -f --" < "$_dch" || true
                done
            fi
            if [ "$_n_ch" -gt 0 ]; then
                # #50 并行分片传输（STATIC_RSYNC_PARALLEL=1 回退历史单进程）
                _rsync_changed_parallel "$_work/changed" "$out_dir" \
                    "$R4S_HOST:$_green_dir/" "$rsync_ssh"
            fi
            # 元文件不走 diff 清单（manifest 生成时自排除）——显式推送新清单/
            # 指纹，否则下一班 diff 对陈旧面产生幻影重传、版本断言读到旧 sha
            rsync -a -e "$rsync_ssh" \
                "$out_dir/.noda-manifest" "$out_dir/.noda-artifact-hash" \
                "$R4S_HOST:$_green_dir/" || true
            rm -rf "$_work"
        else
            [ -n "$_work" ] && rm -rf "$_work"
            log_warn "绿目录差量前置缺失（live 清单/临时目录）——回退全量 rsync（fs）"
            rsync -az --delete $_img_ex -e "$rsync_ssh" "$out_dir/" "$R4S_HOST:$_green_dir/" || {
                log_error "绿目录 rsync 失败（fs）——主目录未动"
                return 1
            }
        fi
    else
        log_warn "live 目录/清单缺失（首发或异常）——回退全量 rsync（fs）"
        rsync -az --delete $_img_ex -e "$rsync_ssh" "$out_dir/" "$R4S_HOST:$_green_dir/" || {
            log_error "绿目录 rsync 失败（fs）——主目录未动"
            return 1
        }
    fi

    # 文件数对账：本地 find 计数 vs 目标 find 计数（本地 FS 强一致，重试纯兜底；
    # 不平重推幂等收敛，3 次后仍不平绝不切换）
    local src_objs objs attempt
    # images 冻结（#742）：计数两侧过滤 images 子树。⚠️ 过滤必须在本机 grep 做：
    # r4s BusyBox find 无 -not（#2044 判例：远程 -not 报错被 2>/dev/null 吞 → 目标 0）；
    # 变量内带引号的模式经 bash 展开不重新解析引号（本地排除同样静默失效 → 源多算）
    src_objs=$(find "$out_dir" -type f 2>/dev/null | grep -vE '(^|/)images/' | wc -l | tr -d ' ')
    objs=0
    for attempt in 1 2 3; do
        objs=$(remote_exec "find $root/$product-green -type f 2>/dev/null" 120 2>/dev/null | grep -vE '(^|/)images/' | wc -l | tr -d '[:space:]') || objs=0
        [ -z "$objs" ] && objs=0
        if [ "$objs" -eq "$src_objs" ]; then
            break
        fi
        log_warn "绿目录列举 ${objs} ≠ 源 ${src_objs}——全量 rsync 收敛（第 ${attempt} 次，fs）..."
        rsync -az --delete $_img_ex -e "$rsync_ssh" "$out_dir/" "$R4S_HOST:$root/$product-green/" >/dev/null 2>&1 || true
    done
    if [ "$objs" -ne "$src_objs" ] || [ "$objs" -lt "$min_objs" ]; then
        log_error "绿目录对账失败（源 $src_objs ≠ 目标 ${objs}）——不切换，主目录保持旧版（fs）"
        return 1
    fi

    # images 冻结守卫（#742）：切换前确认 green 的 images 树与 live 一致
    # （差量误删/漏传在此拦截，绝不带伤切换）
    if _static_images_frozen "$product"; then
        local _img_live _img_green
        _img_live=$(remote_exec "find $root/$product/images -type f 2>/dev/null | wc -l" 120 2>/dev/null | tr -d '[:space:]') || _img_live=0
        _img_green=$(remote_exec "find $root/$product-green/images -type f 2>/dev/null | wc -l" 120 2>/dev/null | tr -d '[:space:]') || _img_green=0
        if [ "${_img_live:-0}" -ne "${_img_green:-0}" ]; then
            log_error "images 冻结守卫（fs prod）：live ${_img_live:-0} ≠ green ${_img_green:-0}——不切换，主目录保持旧版"
            return 1
        fi
        log_info "images 冻结守卫（fs prod）：green=${_img_green:-0} == live=${_img_live:-0}"
    fi

    # 内容校验门（#51）：数量对账之外的内容级兜底（#2056 判例：cp -al 绿目录
    # 旧内容硬链接占位凑数、文件数相等照样切）——按新清单抽样 sha256 核对
    # green 侧，抽中不符即拒绝切换（fail-closed，绝不带伤切换）。抽样预算依据
    # 见 _green_content_verify 注释（默认 3%，floor 32 / cap 400）。
    if ! _green_content_verify "$product" "$out_dir/.noda-manifest" "$root/$product-green" remote; then
        log_error "绿目录内容校验失败（fs prod）——不切换，主目录保持旧版"
        return 1
    fi

    # 发布前快照轮转（prev0=切换前版本）
    _fs_snapshot_prod "$product"

    # 原子 mv 双跳切换（mv2 失败自动反向回滚）
    if ! _fs_switch_prod "$product"; then
        return 1
    fi

    # pool 回补守卫（#784，2026-12-26）：cp -al 差量路径天然带池；全量 rsync
    # 兜底（--exclude=/images/）切绿后 live 无池——12-25 P1 事故形态。班内
    # 数池、不足即从 -old 锚 rename/cp 回补，仍不足红班（TG 经失败通道）
    _static_pool_replant_guard "$product" "fs" || return 1

    # 切换后哨兵确认（对账已在绿目录做过，这里只做单点兜底）
    local sentinel="${STATIC_SENTINEL#out/}"
    if [ -f "$out_dir/$sentinel" ]; then
        if ! remote_exec "test -f $root/$product/$sentinel"; then
            log_error "切换后哨兵缺失（fs）：$root/$product/$sentinel"
            return 1
        fi
    fi

    # 发布后版本断言（#408 收尾批：「发布=最新」铁律）：活目录指纹 sha 必须
    # 等于本次构建工作区 HEAD（构建段写入 out/.noda-artifact-hash，b_sha=
    # git rev-parse HEAD）。防两类历史代码发布：①workspace out/ 陈旧（构建
    # 段失败后发布段误跑——管线顺序已挡，此处兜底）；②切错目录/回滚锚误切
    # （文件数对账只验数量不验内容）。mismatch = 发布失败（蓝绿双跳可逆，
    # 旧版保持服务）；「内容未变更」跳过路径天然满足断言（tree 一致即同源）。
    local live_fp live_sha b_sha
    live_fp=$(remote_exec "cat $root/$product/.noda-artifact-hash 2>/dev/null | head -1" 30 2>/dev/null | head -1 || true)
    b_sha=$(head -1 "$out_dir/.noda-artifact-hash" 2>/dev/null | awk '{print $1}')
    live_sha=$(printf '%s' "$live_fp" | awk '{print $1}')
    if [ -z "$b_sha" ] || [ "$live_sha" != "$b_sha" ]; then
        log_error "发布后版本断言失败（fs）：live sha=${live_sha:-none} ≠ 构建 sha=${b_sha:-none}——疑似历史产物发布，立即核查（旧版仍在服务，回滚窗口 open）"
        return 1
    fi
    log_success "版本断言通过（fs）：live sha=${live_sha:0:12}… == 构建 HEAD"

    log_success "$product 静态站 fs 发布完成：$root/$product/（$objs 个文件，与源一致）"
    return 0
}

# _publish_static_to_stg_fs - stg fs 后端发布（本机 rsync，同 prod fs 结构；
# Jenkins 与 stg 静态根同机，无 ssh）。参数: $1=product
_publish_static_to_stg_fs()
{
    local product="$1"
    local min_objs="$STATIC_MIN_OBJS"
    local apps_dir="${NODA_APPS_DIR:-$PROJECT_ROOT/noda-apps}"
    local web_dir="$apps_dir/$STATIC_WEB_DIR"
    local out_dir="$web_dir/out"
    local root="$STG_STATIC_ROOT/sites"

    log_info "stg 静态后端=fs（.backend-fs 标记）：本地 rsync 蓝绿发布 → $root/$product/"
    mkdir -p "$root" || { log_error "无法创建 ${root}（fs stg）"; return 1; }

    local remote_fp=""
    if [ -f "$root/$product/.noda-artifact-hash" ]; then
        remote_fp=$(head -1 "$root/$product/.noda-artifact-hash" 2>/dev/null || true)
    fi
    if _fs_static_content_unchanged "$remote_fp" "$out_dir"; then
        log_success "$product 内容未变更，跳过镜像与快照（fs stg）：$root/$product/"
        return 0
    fi

    # images 冻结面（#742）：同 prod fs——--delete 与对账 find 必须排除 images 树
    local _img_ex=""
    _static_images_frozen "$product" && _img_ex="--exclude=/images/"
    # 绿目录填充（#708 性能批，同 prod fs 手法）：cp -al 硬链接快照 + 清单
    # 差量（rsync 不带 --inplace，temp+rename 断开共享 inode——蓝绿隔离红线）；
    # live 清单缺失（首发）回退全量 rsync。
    if [ -f "$root/$product/.noda-manifest" ] \
        && { rm -rf "$root/$product-green" && cp -al "$root/$product" "$root/$product-green"; } 2>/dev/null; then
        local _swork; _swork=$(mktemp -d /tmp/noda-fs-stg-diff.XXXXXX)
        if cp "$root/$product/.noda-manifest" "$_swork/remote.manifest" \
            && ! grep -qE '^[0-9a-f]{64}  \./.* ' "$_swork/remote.manifest" "$out_dir/.noda-manifest" 2>/dev/null; then
            awk 'NR==FNR { r[substr($2, 3)] = $1; next }
                 { p = substr($2, 3); if (!(p in r) || r[p] != $1) print p }' \
                "$_swork/remote.manifest" "$out_dir/.noda-manifest" > "$_swork/changed"
            awk 'NR==FNR { l[substr($2, 3)] = $1; next }
                 { p = substr($2, 3); if (!(p in l)) print p }' \
                "$out_dir/.noda-manifest" "$_swork/remote.manifest" > "$_swork/deleted"
            # images 冻结（#742）：差集先剔 images/ 条目再计数控删
            _static_images_filter_list "$product" "$_swork/changed"
            _static_images_filter_list "$product" "$_swork/deleted"
            local _s_ch _s_del
            _s_ch=$(wc -l < "$_swork/changed" | tr -d ' ')
            _s_del=$(wc -l < "$_swork/deleted" | tr -d ' ')
            log_info "stg 绿目录差量（fs #708）：cp -al 快照 + 传 ${_s_ch} 删 ${_s_del}（总 $(wc -l < "$out_dir/.noda-manifest" | tr -d ' ')）"
            if [ "$_s_del" -gt 0 ]; then
                split -l 500 "$_swork/deleted" "$_swork/dchunk."
                local _sdch
                for _sdch in "$_swork"/dchunk.*; do
                    [ -f "$_sdch" ] || continue
                    ( cd "$root/$product-green" && xargs -r rm -f -- ) < "$_sdch" || true
                done
            fi
            if [ "$_s_ch" -gt 0 ]; then
                # #50 并行分片传输（本机 rsync 无 ssh；同 prod fs 口径）
                _rsync_changed_parallel "$_swork/changed" "$out_dir" \
                    "$root/$product-green/" ""
            fi
            cp "$out_dir/.noda-manifest" "$out_dir/.noda-artifact-hash" "$root/$product-green/"
            rm -rf "$_swork"
        else
            rm -rf "$_swork"
            log_warn "stg 绿目录差量前置缺失——回退全量 rsync（fs stg）"
            rsync -az --delete $_img_ex "$out_dir/" "$root/$product-green/"
        fi
    else
        log_warn "stg live 目录/清单缺失（首发）——回退全量 rsync（fs stg）"
        rsync -az --delete $_img_ex "$out_dir/" "$root/$product-green/"
    fi
    if [ ! -d "$root/$product-green" ]; then
        log_error "绿目录 rsync 失败（fs stg）——主目录未动"
        return 1
    fi

    local src_objs objs attempt
    # images 冻结（#742）：计数两侧过滤 images 子树（本机 grep，同 prod fs 口径）
    src_objs=$(find "$out_dir" -type f 2>/dev/null | grep -vE '(^|/)images/' | wc -l | tr -d ' ')
    objs=0
    for attempt in 1 2 3; do
        objs=$(find "$root/$product-green" -type f 2>/dev/null | grep -vE '(^|/)images/' | wc -l | tr -d ' ')
        if [ "$objs" -eq "$src_objs" ]; then
            break
        fi
        log_warn "stg 绿目录列举 ${objs} ≠ 源 ${src_objs}——全量 rsync 收敛（第 ${attempt} 次，fs）..."
        rsync -az --delete $_img_ex "$out_dir/" "$root/$product-green/" >/dev/null 2>&1 || true
    done
    if [ "$objs" -ne "$src_objs" ] || [ "$objs" -lt "$min_objs" ]; then
        log_error "stg 绿目录对账失败（源 $src_objs ≠ 目标 ${objs}，fs）——不切换，主目录保持旧版"
        return 1
    fi

    # images 冻结守卫（#742）：切换前确认 green 的 images 树与 live 一致
    if _static_images_frozen "$product"; then
        local _img_live _img_green
        _img_live=$(find "$root/$product/images" -type f 2>/dev/null | wc -l | tr -d ' ')
        _img_green=$(find "$root/$product-green/images" -type f 2>/dev/null | wc -l | tr -d ' ')
        if [ "${_img_live:-0}" -ne "${_img_green:-0}" ]; then
            log_error "images 冻结守卫（fs stg）：live ${_img_live:-0} ≠ green ${_img_green:-0}——不切换，主目录保持旧版"
            return 1
        fi
        log_info "images 冻结守卫（fs stg）：green=${_img_green:-0} == live=${_img_live:-0}"
    fi

    # 内容校验门（#51）：同 prod fs 口径（本机哈希，shasum 兜底）——preprod
    # 同样不带伤切换，stg 拦下的形态 prod 门不重复买单
    if ! _green_content_verify "$product" "$out_dir/.noda-manifest" "$root/$product-green" local; then
        log_error "绿目录内容校验失败（fs stg）——不切换，主目录保持旧版"
        return 1
    fi

    _fs_snapshot_stg "$product"
    if ! _fs_switch_stg "$product"; then
        return 1
    fi

    local sentinel="${STATIC_SENTINEL#out/}"
    if [ -f "$out_dir/$sentinel" ] && [ ! -f "$root/$product/$sentinel" ]; then
        log_error "切换后哨兵缺失（fs stg）：$root/$product/$sentinel"
        return 1
    fi

    # 发布后版本断言（#408 收尾批，与 prod fs 同口径）：live sha == 构建 HEAD，
    # 「发布=最新」铁律 stg 侧同步生效。
    local live_fp live_sha b_sha
    b_sha=$(head -1 "$out_dir/.noda-artifact-hash" 2>/dev/null | awk '{print $1}')
    live_fp=$(head -1 "$root/$product/.noda-artifact-hash" 2>/dev/null || true)
    live_sha=$(printf '%s' "$live_fp" | awk '{print $1}')
    if [ -z "$b_sha" ] || [ "$live_sha" != "$b_sha" ]; then
        log_error "发布后版本断言失败（fs stg）：live sha=${live_sha:-none} ≠ 构建 sha=${b_sha:-none}——疑似历史产物发布，立即核查"
        return 1
    fi
    log_success "版本断言通过（fs stg）：live sha=${live_sha:0:12}… == 构建 HEAD"

    log_success "$product preprod fs 发布完成：$root/$product/（$objs 个文件，与源一致）"
    return 0
}

# _fs_rollback_mirror_stg - 回滚的 stg 侧镜像（fs 模式）：按 stg 后端探测，
# fs → 本地 rsync 同步 stg 自身的同层快照；s3 → 跳过（stg s3 桶由 s3 发布
# 路径自管，下次 stg 发布自然对齐）。失败仅告警（preprod 非关键路径，同 s3 判例）。
# 参数: $1=product $2=stg 侧快照目录名（空=无对应源，跳过）
_fs_rollback_mirror_stg()
{
    local product="$1" snap_dir="$2"
    if [ "$(stg_static_backend)" != "fs" ]; then
        log_info "stg 仍为 s3 后端，跳过 fs 回滚的 stg 镜像（下次 stg 发布自然对齐）"
        return 0
    fi
    if [ -z "$snap_dir" ] || [ ! -d "$STG_STATIC_ROOT/sites/$snap_dir" ]; then
        log_warn "stg 无同层快照（$STG_STATIC_ROOT/sites/${snap_dir:--}），跳过 stg 镜像回滚（不影响 prod）"
        return 0
    fi
    # --checksum：回滚是正确性优先操作——quick-check(size+mtime) 会跳过「同尺寸
    # 同秒 mtime 但内容不同」的文件（2026-11-02 #8 回滚演练实证），必须内容比对
    if rsync -a --delete --checksum "$STG_STATIC_ROOT/sites/$snap_dir/" "$STG_STATIC_ROOT/sites/$product/"; then
        log_info "stg 静态根已同步回滚（fs）：sites/$snap_dir/ → sites/$product/"
    else
        log_warn "stg 静态根回滚失败（不影响 prod）"
    fi
    return 0
}

# _pipeline_rollback_static_site_fs - fs 后端回滚（#8）
# 优先快照层（fs 链 0 起命名：depth d → <p>-prev$((d-1))——与 s3 链 prev/prev2
# 命名不同，勿混用 _static_snapshot_dir），rsync --delete 恢复 + 对账 + 哨兵；
# 无快照层 → 反向 mv（$p ↔ $p-old，坏版暂存 green 槽待下次发布覆盖）。
# 参数: $1=product $2=depth（1=上一版，默认；上限 MAX_STATIC_SNAPSHOTS）
_pipeline_rollback_static_site_fs()
{
    local product="$1"
    local depth="${2:-1}"
    _static_product_config "$product" || return 1
    local max_snap="${MAX_STATIC_SNAPSHOTS:-1}"
    case "$depth" in ''|*[!0-9]*) depth=1 ;; esac
    [ "$depth" -lt 1 ] && depth=1
    [ "$depth" -gt "$max_snap" ] && depth=$max_snap
    local root="$PROD_STATIC_ROOT/sites"
    local snap_dir="$product-prev$((depth - 1))"
    local sentinel="${STATIC_SENTINEL#out/}"
    local prev_objs now_objs

    if remote_exec "test -d $root/$snap_dir"; then
        prev_objs=$(remote_exec "find $root/$snap_dir -type f 2>/dev/null | wc -l" 120 2>/dev/null | tr -d '[:space:]') || prev_objs=0
        [ -z "$prev_objs" ] && prev_objs=0
    fi
    if [ "${prev_objs:-0}" -gt 0 ]; then
        log_info "回滚（fs）: $root/$snap_dir/（$prev_objs 文件）→ $root/$product/ ...（r4s 本机 rsync --delete）"
        if ! remote_exec "rsync -a --delete --checksum $root/$snap_dir/ $root/$product/"; then
            log_error "prod fs 回滚失败（$snap_dir → ${product}）"
            return 1
        fi
        now_objs=$(remote_exec "find $root/$product -type f 2>/dev/null | wc -l" 120 2>/dev/null | tr -d '[:space:]') || now_objs=0
        [ -z "$now_objs" ] && now_objs=0
        log_info "回滚后主目录文件数: ${now_objs}（快照 ${prev_objs}）"
        if [ "$now_objs" != "$prev_objs" ]; then
            log_warn "回滚后文件数与快照不一致（${now_objs} vs ${prev_objs}）——请人工核对"
        fi
        # 哨兵单点校验（快照层自身有哨兵才要求主目录有——快照为部分残缺时不误杀忠实恢复）
        if [ -n "$sentinel" ] && remote_exec "test -f $root/$snap_dir/$sentinel" 2>/dev/null && ! remote_exec "test -f $root/$product/$sentinel"; then
            log_error "回滚后哨兵缺失（fs）：$root/$product/$sentinel"
            return 1
        fi
        _fs_rollback_mirror_stg "$product" "$snap_dir"
        log_success "$product 静态站已回滚到快照层 ${snap_dir}（fs，$now_objs 文件）；下次发布会重新快照"
        return 0
    fi

    # 无可用快照层 → 反向 mv（$p ↔ $p-old）
    if remote_exec "test -d $root/$product-old"; then
        log_info "回滚（fs）：无快照层，反向 mv $product ↔ $product-old ..."
        if ! remote_exec "cd $root && rm -rf $product-green && mv $product $product-green && mv $product-old $product"; then
            log_error "反向 mv 回滚失败（fs）——立即人工检查 $root"
            return 1
        fi
        if [ -n "$sentinel" ] && ! remote_exec "test -f $root/$product/$sentinel"; then
            log_error "回滚后哨兵缺失（fs）：$root/$product/${sentinel}（$product-old 内容异常）"
            return 1
        fi
        _fs_rollback_mirror_stg "$product" ""
        log_success "$product 静态站已回滚（fs，反向 mv $product-old → ${product}）；下次发布会重新快照"
        return 0
    fi

    log_error "无回滚锚点（fs）：$root/$snap_dir 与 $root/$product-old 均不存在或为空"
    return 1
}

# ============================================
# _static_content_unchanged - 发布「未变更跳过」判定（2026-09-30 rclone 版）
# ============================================
# 桶内指纹（构建期 .noda-artifact-hash，"<git-sha> <tree-hash> <对象数>" 随
# 镜像上桶）的内容树哈希与对象数与本次构建一致 → 镜像与快照皆为无操作，调用
# 方整段跳过（tree=逐文件清单整体 sha256，内容身份的真指纹；git sha 仅展示——
# docs-only 提交内容零变化也能跳）。只认双条件：指纹缺失/字段异常一律走完整
# 路径；tree 同而对象数异=指纹疑似损坏，走完整镜像自愈
# 不一致=疑似上次发布不完整，走完整镜像自愈。FORCE_STATIC_PUBLISH=1 强制
# 完整发布（纯 env 变更同 sha 重发时用）。
# 参数: $1=endpoint $2=ak $3=sk $4=bucket_root $5=prefix $6=out目录
_static_content_unchanged()
{
    if [ "${FORCE_STATIC_PUBLISH:-0}" = "1" ]; then
        log_info "FORCE_STATIC_PUBLISH=1，跳过未变更判定，走完整发布"
        return 1
    fi
    local fp="$6/.noda-artifact-hash"
    [ -f "$fp" ] || return 1
    local remote_fp
    remote_fp=$(_rc "$1" "$2" "$3" cat "SW:$4/$5/.noda-artifact-hash" 2>/dev/null | head -1 || true)
    [ -n "$remote_fp" ] || return 1
    local r_sha r_tree r_cnt l_sha l_tree l_cnt
    read -r r_sha r_tree r_cnt <<EOF
$remote_fp
EOF
    read -r l_sha l_tree l_cnt < "$fp"
    case "$r_sha" in
        *[!0-9a-f]*|'') return 1 ;;
    esac
    if [ "$r_tree" = "$l_tree" ] && [ "$r_cnt" = "$l_cnt" ]; then
        # 主判据=内容树哈希（对逐文件清单整体 sha256——内容逐字节一致则必然相等），
        # git sha 只作展示：docs-only 提交（#575 场景，7b66ceac vs e1d4cb4 内容零变化）
        # 不再因 sha 前进而白白全量
        log_info "内容树一致：tree=${l_tree:0:12}… objects=${l_cnt}（git ${l_sha:0:12}…→${r_sha:0:12}…）→ 判定内容未变更"
        return 0
    fi
    if [ "$r_tree" = "$l_tree" ]; then
        log_warn "内容树一致但对象数不一致（桶 ${r_cnt} vs 源 ${l_cnt}）——指纹疑似损坏，走完整镜像自愈"
    fi
    return 1
}

# ============================================
# _static_snapshot_rotate_prod - 生产桶快照轮转（r4s 本机 rclone，2026-09-30）
# ============================================
# 经中继逐对象 API RTT ~200ms，双层轮转 1341 对象 ≈10 分钟；r4s 内网直连
# seaweedfs 同样的服务端拷贝 ~1 分钟。rclone 二进制一次性部署在 r4s
# /opt/noda/bin/rclone（静态 linux-arm64，alpine/socat 镜像内直接运行）；
# 不可用时回退经中继轮转（慢但正确）。
# 2026-10-01 重构为「单次容器调用」：探查+整链轮转的远端脚本一次 docker run
# 完成。三个教训固化在此：
#   1) ⚠️ 必须 --network noda-network——默认 bridge 无内嵌 DNS，seaweedfs
#      解析失败且 stderr 被吞 → lsf 恒空 → 全产品被误判「首次发布」跳过
#      快照，回滚锚点静默停更（当日实证）。同坑见 seaweedfs 部署段 aee8f6a。
#   2) r4s 上每次 docker run 固定开销 15-90s（容器创建+二进制挂载），拆
#      多次调用按次数线性放大——曾 2 次探查就吃掉发布段 ~1 分钟。
#   3) 脚本传输不能走 base64（OpenWrt BusyBox 无该 applet）——脚本自身保证
#      不含单引号，直接单引号包裹作为 sh -c 参数穿越 ash→docker 两层。
# 参数: $1=product $2=bucket_root $3=中继endpoint（回退用） $4=ak $5=sk
_static_snapshot_rotate_prod()
{
    local product="$1" bucket_root="$2" endpoint="$3" ak="$4" sk="$5"
    local max_snap="${MAX_STATIC_SNAPSHOTS:-1}"
    # env 必须以 -e 显式进容器（docker 不透传宿主 env）；桶路径带 SW: 远程前缀。
    # 脚本约定输出：NO_PREFIX=主前缀不存在（首次发布）/ ROTATE_DONE=链路完成；
    # 任一层 sync 失败仅打 WARN 行不中断（快照绝不阻塞发布）。
    local script="_bin=/usr/local/bin/rclone
_root=SW:${bucket_root}/sites
if [ -z \"\$(\"\$_bin\" lsf -R --files-only \"\$_root/${product}/\" 2>/dev/null | head -1)\" ]; then
  echo NO_PREFIX
  exit 0
fi
_i=$((max_snap - 1))
while [ \"\$_i\" -ge 1 ]; do
  if [ \"\$_i\" -le 1 ]; then _src=${product}-prev; else _src=${product}-prev\$_i; fi
  _dst=${product}-prev\$((_i + 1))
  if [ -n \"\$(\"\$_bin\" lsf -R --files-only \"\$_root/\$_src/\" 2>/dev/null | head -1)\" ]; then
    echo \"ROTATE \$_src -> \$_dst\"
    \"\$_bin\" sync \"\$_root/\$_src/\" \"\$_root/\$_dst/\" --max-duration 1500s || echo \"WARN\$_src\"
  fi
  _i=\$((_i - 1))
done
echo \"ROTATE ${product} -> ${product}-prev\"
\"\$_bin\" sync \"\$_root/${product}/\" \"\$_root/${product}-prev/\" --max-duration 1500s || echo WARN_main
echo ROTATE_DONE"
    # 单引号包裹是唯一防线：脚本混入单引号会让远端 ash 提前终止引号段
    case "$script" in
        *"'"*)
            log_warn "轮转脚本含单引号（不应发生）——回退经中继轮转"
            _static_snapshot_rotate "$endpoint" "$ak" "$sk" "$bucket_root" "$product"
            return 0
            ;;
    esac
    # 单次 ssh + 单次 docker run：探查与全部轮转在同一容器内完成。
    # 三层超时/吞吐校正（#573/#574 实证轮转 19min 且常被截断）：外层总预算
    # 600s < 单层 600s×2 层——外层先到先杀，轮转半途而废、快照过期；26k 对象
    # 服务端 Copy 在 transfers=8 下单层即逼近 600s。改：外层 1800s、单层 900s、
    # 传输 32/校验 64（服务端 CopyObject 纯元数据，不吃源站带宽）。
    # #660 再校正（2026-10-07）：snagme 涨到 50k 对象，r4s transfers=32 实测
    # ~54 obj/s，单层 926s>900s 预算——主层轮转每次到点被杀、回滚锚点持续
    # 处于部分混装状态（旧文件+部分新文件）。改：传输 64（延迟主导，加倍并发
    # 对折时长，50k≈460s）、单层 1500s、外层 2400s，给 10 万对象留余量。
    local out
    out=$(remote_exec "docker run --rm --network noda-network -v /opt/noda/bin/rclone:/usr/local/bin/rclone -e RCLONE_CONFIG_SW_TYPE=s3 -e RCLONE_CONFIG_SW_PROVIDER=Other -e RCLONE_CONFIG_SW_ENDPOINT=http://seaweedfs:8333 -e RCLONE_CONFIG_SW_ACCESS_KEY_ID=$ak -e RCLONE_CONFIG_SW_SECRET_ACCESS_KEY=$sk -e RCLONE_TRANSFERS=64 -e RCLONE_CHECKERS=128 --entrypoint /bin/sh alpine/socat -c '$script'" 2400 2>/dev/null) || out=""
    if [ -z "$out" ]; then
        log_warn "r4s 单次轮转不可用（rclone/容器异常）——回退经中继轮转"
        _static_snapshot_rotate "$endpoint" "$ak" "$sk" "$bucket_root" "$product"
        return 0
    fi
    local line saw_done="false"
    while IFS= read -r line; do
        case "$line" in
            NO_PREFIX)   log_info "首次发布（桶内无 $product 前缀），跳过快照"; saw_done="true" ;;
            ROTATE_DONE) log_success "快照轮转完成（r4s 本机单次调用）"; saw_done="true" ;;
            ROTATE\ *)   log_info "快照轮转 ${line#ROTATE } ...（r4s 本机）" ;;
            WARN*)       log_warn "快照轮转 ${line#WARN} 失败（该层快照可能过期，不影响发布）" ;;
        esac
    done <<< "$out"
    # 600s 外层超时截断等异常：轮转半途而废时至少留下明确告警（不阻塞发布）
    if [ "$saw_done" != "true" ]; then
        log_warn "快照轮转输出异常（可能被超时截断）——回滚锚点可能未更新，不影响本次发布"
    fi
}

# ============================================
# _weed_fs_mv - r4s weed filer 目录 rename（2026-10-07 蓝绿发布核心）
# ============================================
# 元数据级目录换名。spike 实证（5000 对象）：rename 5-6s、外推 50k 对象 50-60s；
# 744 次高频 GET 横跨切换窗口 404→200 直接翻转、0 次 5xx/挂起/中间态——目录级
# 原子；S3 网关实时解析新路径，CDN/nginx 零感知。输出含 "move:" 即成功。
# 路径为 /buckets/<bucket>/sites/<x> 固定格式（无空格，无需引号）。
_weed_fs_mv()
{
    local src="$1" dst="$2"
    remote_exec "docker exec seaweedfs sh -c \"echo fs.mv $src $dst | weed shell 2>&1\"" 180 2>/dev/null | grep -q "move:"
}

# ============================================
# _static_manifest_sync - 清单差量镜像（2026-09-30 rclone 化核心）
# ============================================
# 桶内清单（构建期 .noda-manifest，"<sha>  <./路径>" 每文件一行）与本地清单
# 内容级 diff：只上传变更/新增、删除已消失对象，最后上送新清单。seaweedfs
# 不回 MD5 ETag、重建产物 mtime 全新——任何基于 size/mtime 的比较（含
# rclone 原生 sync、旧 mc mirror --overwrite）都会退化成全量重传（40-60
# 分钟发版的主体），内容级 diff 是唯一可靠增量。桶内清单缺失=首次 rclone
# 发布，全量 copy 打底。清单路径含空格退回全量（shasum 行按空格分段不安全）。
# 参数: $1=endpoint $2=ak $3=sk $4=bucket_root $5=prefix $6=out目录
_static_manifest_sync()
{
    local endpoint="$1" ak="$2" sk="$3" bucket_root="$4" prefix="$5" out_dir="$6" product="${7:-}"
    local remote="SW:$bucket_root/$prefix"
    local work
    work=$(mktemp -d /tmp/noda-manifest.XXXXXX) || return 1

    local remote_ok="true"
    # 后端劣化哨兵（2026-10-04 33s manifest GET 事故）：清单 GET 是发版对 weed
    # 的首击，耗时异常先亮牌——空闲态 healthcheck 永远绿，swap 债务只在此可见
    local _t0=$(date +%s) _dt
    _rc "$endpoint" "$ak" "$sk" cat "$remote/.noda-manifest" > "$work/remote.manifest" 2>/dev/null || remote_ok="false"
    _dt=$(( $(date +%s) - _t0 ))
    [ "$_dt" -ge 5 ] && log_warn "桶内清单 GET 耗时 ${_dt}s（≥5s：weed 响应劣化——查 r4s weed swap/cgroup/compaction，本次发版将持续变慢）"
    if [ "$remote_ok" != "true" ] || [ ! -s "$work/remote.manifest" ]; then
        log_info "桶内无清单（首次 rclone 发布）→ 全量 sync 打底（收敛中止发布的孤儿对象）..."
        # images 冻结（#742）：sync 含删除语义——桶里 images 树不经发布通道删除
        local _sync_ex=""
        _static_images_frozen "$product" && _sync_ex="--exclude /images/**"
        if ! _rc "$endpoint" "$ak" "$sk" sync "$out_dir/" "$remote/" $_sync_ex; then
            rm -rf "$work"
            return 1
        fi
        _rc "$endpoint" "$ak" "$sk" copyto "$out_dir/.noda-manifest" "$remote/.noda-manifest" \
            || log_warn "清单上送失败（下次仍走全量，不影响本次发布完整性）"
        rm -rf "$work"
        return 0
    fi

    # 清单路径含空格 → shasum 行字段错位，退回全量（本仓静态导出实际不含空格）
    if grep -qE '^[0-9a-f]{64}  \./.* ' "$work/remote.manifest" "$out_dir/.noda-manifest" 2>/dev/null; then
        log_warn "清单含空格路径——退回全量 copy"
        if ! _rc "$endpoint" "$ak" "$sk" copy "$out_dir/" "$remote/"; then
            rm -rf "$work"
            return 1
        fi
        _rc "$endpoint" "$ak" "$sk" copyto "$out_dir/.noda-manifest" "$remote/.noda-manifest" || true
        rm -rf "$work"
        return 0
    fi

    # 内容级 diff：变更/新增（sha 不同或桶缺）→ changed；桶有本地无 → deleted
    awk 'NR==FNR { r[substr($2, 3)] = $1; next }
         { p = substr($2, 3); if (!(p in r) || r[p] != $1) print p }' \
        "$work/remote.manifest" "$out_dir/.noda-manifest" > "$work/changed"
    awk 'NR==FNR { l[substr($2, 3)] = $1; next }
         { p = substr($2, 3); if (!(p in l)) print p }' \
        "$out_dir/.noda-manifest" "$work/remote.manifest" > "$work/deleted"

    # images 冻结（#742）：out 清单不含 images → deleted 差集=桶里全部 16k 图，
    # 删除执行前先剔 images/ 条目（桶侧 images 树独立管理，永不经发布删除）
    _static_images_filter_list "$product" "$work/changed"
    _static_images_filter_list "$product" "$work/deleted"

    local n_ch n_del
    n_ch=$(wc -l < "$work/changed" | tr -d ' ')
    n_del=$(wc -l < "$work/deleted" | tr -d ' ')
    if [ "$n_ch" = "0" ] && [ "$n_del" = "0" ]; then
        log_info "清单 diff 为空（内容与桶一致），零传输"
        rm -rf "$work"
        return 0
    fi
    log_info "清单差量：上传 ${n_ch}、删除 ${n_del}（总对象 $(wc -l < "$out_dir/.noda-manifest" | tr -d ' ')）..."

    if [ "$n_ch" -gt 0 ]; then
        # --no-traverse：否则 rclone 仍全量列举远端 26k 对象（经中继按目录树，
        # 分钟级）——改为逐文件 HEAD，差量小时秒级。子 shell 包 env 赋值：VAR=x
        # 对【函数】调用会持久留存（#564-570 同坑），不得污染后续 _rc 默认值。
        # 传输 16→32（#660 实证：snagme 42k 差量对象 685s≈61 obj/s，单连接
        # ~600ms 延迟主导；加倍并发对折时长，r4s weed 实测扛得住，卡顿可回调）
        # 32→24（2026-10-07 内存削峰）：weed 发布期 RSS=基础 650MB+~34MB/并发流，
        # 32 流实测峰值 1.76G=限额 88%（GC 抖动区+memcg OOM 只剩 240MB 余量）。
        # 24 流→峰值 ~1.47G（74%，回到警戒线内），时长 +1-2min——4G 单机内存
        # 纪律优先于分钟级速度（r4s 内存焊死不可升级）。
        if ! ( RC_TRANSFERS=24 RC_CHECKERS=48 _rc "$endpoint" "$ak" "$sk" copy \
                "$out_dir/" "$remote/" --files-from "$work/changed" --no-traverse ); then
            rm -rf "$work"
            return 1
        fi
    fi
    if [ "$n_del" -gt 0 ]; then
        if [ "$n_del" -le 500 ]; then
            # 逐对象 DELETE：rclone delete --files-from 同样先全量列举远端——小差量
            # 逐个删反而秒级（典型删除=个位数，500 封顶防极端差量退化）
            while IFS= read -r p; do
                [ -n "$p" ] || continue
                _rc "$endpoint" "$ak" "$sk" deletefile "$remote/$p" 2>/dev/null \
                    || log_warn "删除失败（对账哨兵/下次发布兜底）: $p"
            done < "$work/deleted"
        else
            _rc "$endpoint" "$ak" "$sk" delete "$remote/" --files-from "$work/deleted" \
                || log_warn "差量删除失败（对账哨兵/下次发布兜底）"
        fi
    fi
    _rc "$endpoint" "$ak" "$sk" copyto "$out_dir/.noda-manifest" "$remote/.noda-manifest" \
        || log_warn "清单上送失败（下次仍走全量，不影响本次发布完整性）"
    rm -rf "$work"
    return 0
}

# ============================================
# 静态站多层快照（2026-09-13 打磨：单份 -prev 只能回滚一步 → N 层滚动）
# ============================================
# 深度 i 对应的桶前缀：i=1 → <product>-prev（兼容既有命名），i≥2 → <product>-prev<i>
_static_snapshot_dir()
{
    local product="$1" depth="${2:-1}"
    if [ "$depth" -le 1 ]; then
        echo "${product}-prev"
    else
        echo "${product}-prev${depth}"
    fi
}

# 发布前快照轮转（深→浅逐层外移，最浅层吃掉当前主前缀）：
#   snap(max) ← snap(max-1) ← ... ← snap(1) ← sites/<product>/
# MAX_STATIC_SNAPSHOTS 控制层数（2026-10-04 默认 2→1：轮转是发布大头（26k 对象服务端
# 拷贝/层），单层省一半时长；代价=回滚窗口一步。-prev2 残留前缀不再轮转、无害）。
# 任一层轮转失败仅告警——快照是回滚锚点，但绝不能阻塞发布本身。
# 快照前缀不在 nginx 改写映射内，公网不可达。
# 发布前快照轮转（2026-09-30 rclone 化）：层间 sync 走 seaweedfs 服务端
# CopyObject（原型实测 300 对象 0.3s——旧 mc mirror 经中继全量重传曾拖 18 分钟）。
# sync 含删除语义（= 旧 mc mirror --remove）。任一层失败仅告警，不阻塞发布。
_static_snapshot_rotate()
{
    local endpoint="$1" ak="$2" sk="$3" bucket_root="$4" product="$5"
    local max_snap="${MAX_STATIC_SNAPSHOTS:-1}"
    local i src dst
    if [ -z "$(_rc "$endpoint" "$ak" "$sk" lsf -R --files-only "SW:$bucket_root/sites/$product/" 2>/dev/null | head -1)" ]; then
        log_info "首次发布（桶内无 $product 前缀），跳过快照"
        return 0
    fi
    i=$((max_snap - 1))
    while [ "$i" -ge 1 ]; do
        src=$(_static_snapshot_dir "$product" "$i")
        dst=$(_static_snapshot_dir "$product" "$((i + 1))")
        if [ -n "$(_rc "$endpoint" "$ak" "$sk" lsf -R --files-only "SW:$bucket_root/sites/$src/" 2>/dev/null | head -1)" ]; then
            log_info "快照轮转 $src → $dst ..."
            # 子 shell 包 env：VAR=x 对【函数】调用持久留存（POSIX），防污染后续 _rc
            # 并发用 _rc 默认 16/32（2026-11-01 #1159 判例：64/128 的依据是 stg
            # Mac 本机直连实测，prod 经中继打 4GB ARM weed 会触发 memcg 直回收
            # 冻结；且 10-30 内存纪律推演 32 流=限额 88% 已否决，64=176% 更不可）
            ( _rc "$endpoint" "$ak" "$sk" sync \
                "SW:$bucket_root/sites/$src/" "SW:$bucket_root/sites/$dst/" >/dev/null 2>&1 ) || \
                log_warn "快照轮转 $src → $dst 失败（该层快照可能过期）"
        fi
        i=$((i - 1))
    done
    log_info "快照当前发布 → $bucket_root/sites/$(_static_snapshot_dir "$product" 1)/ ..."
    # 同上：16/32 默认并发（64/128 于 2026-11-01 撤销，判例见 _static_snapshot_rotate）
    ( _rc "$endpoint" "$ak" "$sk" sync \
        "SW:$bucket_root/sites/$product/" "SW:$bucket_root/sites/$(_static_snapshot_dir "$product" 1)/" >/dev/null 2>&1 ) || \
        log_warn "快照失败（不影响本次发布，仅失去回滚锚点）"
}

# ============================================
# 函数: pipeline_rollback_static_site
# ============================================
# 静态站发布回滚：把指定层的快照 mirror 回主前缀（prod+stg 双桶）。
# 用于发布失误（内容错误/产物异常）——mirror --remove 让旧内容立即消失，
# 本函数以发布时自动打的快照为回滚源，一次 mirror 即回上一/上二版本。
# 用法（noda-apps 构建机）：
#   SKIP_LOAD_SECRETS=1 DEPLOY_TARGET=r4s SSH_KEY_FILE=<key> \
#     source scripts/pipeline-stages.sh && pipeline_rollback_static_site <product> [depth]
# 参数：depth=1 回滚到上一次发布（默认）；depth=2 上两次；上限 MAX_STATIC_SNAPSHOTS。
# 注意：快照为 N 层滚动（每次发布深→浅轮转），可回滚窗口 = 层数。
# 全局锁壳（2026-09-30）：回滚同样起中继 + mirror 主前缀，与发布路径共持
# static-publish 全局互斥；实现体在 _pipeline_rollback_static_site_impl。
pipeline_rollback_static_site()
{
    if ! acquire_deploy_lock 3600 "static-publish"; then
        log_error "无法获取静态发布全局锁 [static-publish]，可能有其他静态站发布进行中"
        return 1
    fi
    local rc=0
    _pipeline_rollback_static_site_impl "$@" || rc=1
    release_deploy_lock "static-publish"
    return $rc
}

_pipeline_rollback_static_site_impl()
{
    local product="$1"
    local depth="${2:-1}"
    local max_snap="${MAX_STATIC_SNAPSHOTS:-1}"
    case "$depth" in ''|*[!0-9]*) depth=1 ;; esac
    [ "$depth" -lt 1 ] && depth=1
    [ "$depth" -gt "$max_snap" ] && depth=$max_snap
    local snap_dir
    snap_dir=$(_static_snapshot_dir "$product" "$depth")
    if [ -z "$product" ]; then
        log_error "用法: pipeline_rollback_static_site <product> [depth=1..${MAX_STATIC_SNAPSHOTS:-2}]"
        return 1
    fi

    # #8 双后端：prod .backend-fs 标记存在 → fs 回滚路径（prev 链/反向 mv）；
    # 缺失/探测失败 → 下方既有 s3 路径（回退锚，一字不动）
    local backend
    backend=$(prod_static_backend)
    if [ "$backend" = "fs" ]; then
        _pipeline_rollback_static_site_fs "$product" "$depth" || return 1
        return 0
    fi

    local relay_name="tmp-s3-relay-${product}"
    local relay_port
    case "$product" in
        class)   relay_port="9333" ;;
        www)     relay_port="9334" ;;
        admin)   relay_port="9335" ;;
        nearby)  relay_port="9337" ;;
        auth)    relay_port="9338" ;;
        comment) relay_port="9339" ;;
        *)       relay_port="9341" ;;
    esac
    local endpoint="http://192.168.100.1:${relay_port}"
    _rollback_cleanup()
    {
        remote_exec "docker rm -f $relay_name >/dev/null 2>&1 || true" || true
    }

    if ! remote_exec "docker rm -f $relay_name >/dev/null 2>&1 || true; docker run -d --name $relay_name --network $NETWORK_NAME -p 192.168.100.1:${relay_port}:8333 alpine/socat tcp-listen:8333,fork,reuseaddr tcp:seaweedfs:8333"; then
        log_error "S3 中继启动失败"
        return 1
    fi

    local s3a s3s
    s3a=$(remote_exec "grep -E '^S3_ACCESS_KEY=' /etc/noda/jobs.env | head -1 | cut -d= -f2-" 2>/dev/null | tr -d '\r"')
    s3s=$(remote_exec "grep -E '^S3_SECRET_KEY=' /etc/noda/jobs.env | head -1 | cut -d= -f2-" 2>/dev/null | tr -d '\r"')
    if [ -z "$s3a" ] || [ -z "$s3s" ]; then
        log_error "S3 凭据读取失败（/etc/noda/jobs.env）"
        _rollback_cleanup
        return 1
    fi

    local prev_objs
    prev_objs=$(_rc "$endpoint" "$s3a" "$s3s" lsf -R --files-only "SW:noda-static/sites/${snap_dir}/" 2>/dev/null | wc -l | tr -d ' ')
    if [ "${prev_objs:-0}" -eq 0 ]; then
        log_error "回滚快照为空：sites/${snap_dir}/ 不存在或无对象（该层快照尚未产生/无此深度历史）"
        _rollback_cleanup
        return 1
    fi

    log_info "回滚: sites/${snap_dir}/（$prev_objs 对象）→ sites/$product/ ...（rclone sync，服务端拷贝含删除）"
    # 回滚源必须用按深度计算的 ${snap_dir}（prod/stg 两桶同源）——
    # 旧写法 prod 侧硬编码 ${product}-prev，ROLLBACK_DEPTH=2 时静默回错层
    if ! _rc "$endpoint" "$s3a" "$s3s" sync "SW:noda-static/sites/${snap_dir}/" "SW:noda-static/sites/$product/"; then
        log_error "prod 桶回滚失败"
        _rollback_cleanup
        return 1
    fi

    # stg 桶同步回滚（失败仅告警——preprod 非关键路径）
    local stg_json="$PROJECT_ROOT/config/seaweedfs/s3.json"
    if [ -f "$stg_json" ]; then
        local stg_a stg_s
        stg_a=$(python3 -c "import json;d=json.load(open('$stg_json'));print(d['identities'][0]['credentials'][0]['accessKey'])" 2>/dev/null)
        stg_s=$(python3 -c "import json;d=json.load(open('$stg_json'));print(d['identities'][0]['credentials'][0]['secretKey'])" 2>/dev/null)
        if [ -n "$stg_a" ] && [ -n "$stg_s" ]; then
            _rc "http://127.0.0.1:8333" "$stg_a" "$stg_s" sync \
                "SW:noda-static-stg/sites/${snap_dir}/" \
                "SW:noda-static-stg/sites/$product/" \
                && log_info "stg 桶已同步回滚" || log_warn "stg 桶回滚失败（不影响 prod）"
        fi
    fi

    # 对象数校验须在拆中继之前
    local now_objs
    now_objs=$(_rc "$endpoint" "$s3a" "$s3s" lsf -R --files-only "SW:noda-static/sites/$product/" 2>/dev/null | wc -l | tr -d ' ')
    _rollback_cleanup
    log_info "回滚后主前缀对象数: ${now_objs}（快照 ${prev_objs}）"
    if [ "$now_objs" != "$prev_objs" ]; then
        log_warn "回滚后对象数与快照不一致（${now_objs} vs ${prev_objs}）——请人工核对"
    fi
    log_success "$product 静态站已回滚到第 ${depth} 层快照（$now_objs 对象）；确认恢复后下次发布会重新快照"
    return 0
}

# ============================================
# 函数: pipeline_deploy_seaweedfs
# ============================================
# ensure_stg_s3_json - stg 挂载配置自愈（2026-09-13）
# ============================================
# config/seaweedfs/s3.json 被 gitignore（凭据不入库），但 docker-compose.preprod-local.yml
# 的 seaweedfs 服务 bind-mount 它——Jenkins workspace 每次构建被 CleanBeforeCheckout
# 清空后，Docker 会在 bind 源自动建**空目录**，seaweedfs-stg 的 S3 组件启动即 fatal，
# 无限重启（2026-09-13 实证：/etc/seaweedfs/s3.json is a directory，重启一上午）。
# 自愈：workspace 缺文件（或是目录）时，从本机持久检出恢复；两边都没有仅告警
# （只有 seaweedfs 容器 recreate 时才真正需要，不阻塞 apps 发布）。
ensure_stg_s3_json()
{
    local target="$PROJECT_ROOT/config/seaweedfs/s3.json"
    local fallback="${STG_S3JSON_FALLBACK:-$HOME/Project/noda-infra/config/seaweedfs/s3.json}"

    if [ -f "$target" ]; then
        return 0
    fi

    if [ -d "$target" ]; then
        # Docker 把 bind 源自动建成目录了——先移除才能放真文件
        rmdir "$target" 2>/dev/null || { log_warn "无法移除目录化的 $target"; return 0; }
    fi

    if [ -f "$fallback" ]; then
        mkdir -p "$(dirname "$target")"
        cp "$fallback" "$target" && chmod 600 "$target"
        log_info "已从持久检出恢复 s3.json 到 $target (防 CleanBeforeCheckout 清除致 stg 崩溃）"
    else
        log_warn "s3.json 缺失且无持久检出兜底 ($fallback) --seaweedfs-stg 下次 recreate 将崩溃，请部署 SERVICE=seaweedfs 渲染"
    fi
    return 0
}

# pipeline_deploy_seaweedfs - SeaweedFS 对象存储部署（Phase 1, 2026-09-12）
# ① Doppler 注入 S3_ACCESS_KEY/S3_SECRET_KEY/S3_BUCKET → 渲染 s3.json（600，不落 git）
# ② compose up（r4s 远程 / 本地 preprod-local）+ 健康等待
# ③ mc 初始化桶 + 匿名只读（幂等，--network 内一次性 mc 容器）
# 返回: 0=成功，1=失败
pipeline_deploy_seaweedfs()
{
    if [ -z "${S3_ACCESS_KEY:-}" ] || [ -z "${S3_SECRET_KEY:-}" ] || [ -z "${S3_BUCKET:-}" ]; then
        log_error "S3_ACCESS_KEY/S3_SECRET_KEY/S3_BUCKET 未注入（应经 doppler run 提供，DOPPLER_CONFIG 必须与环境匹配）"
        return 1
    fi

    # ① 渲染 s3.json（600 权限临时文件）
    local s3json
    s3json=$(mktemp /tmp/seaweedfs-s3.XXXXXX.json)
    chmod 600 "$s3json"
    sed -e "s|__S3_ACCESS_KEY__|${S3_ACCESS_KEY}|g" \
        -e "s|__S3_SECRET_KEY__|${S3_SECRET_KEY}|g" \
        -e "s|__S3_BUCKET__|${S3_BUCKET}|g" \
        config/seaweedfs/s3.template.json > "$s3json"

    if [ "$DEPLOY_TARGET" = "r4s" ]; then
        log_info "SeaweedFS 部署（r4s 远程）"
        # 数据盘数据目录
        remote_exec "mkdir -p /mnt/mmc1-4/Noda/Data/seaweedfs"
        # s3.json → 远端仓库配置路径（gitignored；经 stdin 传输，密钥不进 Jenkins 日志）
        remote_exec "mkdir -p /opt/noda/noda-infra/config/seaweedfs"
        cat "$s3json" | remote_exec "cat > /opt/noda/noda-infra/config/seaweedfs/s3.json && chmod 600 /opt/noda/noda-infra/config/seaweedfs/s3.json" || { rm -f "$s3json"; return 1; }

        remote_compose "up -d --no-deps seaweedfs" \
            "-f docker/docker-compose.yml -f docker/docker-compose.prod.yml -f docker/docker-compose.r4s.yml"

        log_info "等待 SeaweedFS 健康（r4s）..."
        local _elapsed=0 _health
        while [ "$_elapsed" -lt 60 ]; do
            _health=$(remote_exec "docker inspect --format='{{.State.Health.Status}}' seaweedfs 2>/dev/null || echo unknown")
            [ "$_health" = "healthy" ] && break
            sleep 2
            _elapsed=$((_elapsed + 2))
        done
        if [ "$_elapsed" -ge 60 ]; then
            log_error "SeaweedFS 未在 60s 内健康（r4s）"
            remote_exec "docker logs seaweedfs --tail 20 2>/dev/null || true"
            rm -f "$s3json"
            return 1
        fi
        log_info "SeaweedFS 健康（等待 ${_elapsed} 秒）"
    else
        log_info "SeaweedFS 部署（本地 preprod-local）"
        # 自愈优先（workspace 文件可能被 CleanBeforeCheckout 清成目录），
        # 随后 Doppler 渲染版覆盖写入挂载路径
        ensure_stg_s3_json
        cp "$s3json" config/seaweedfs/s3.json
        docker compose -f docker/docker-compose.preprod-local.yml up -d --no-deps seaweedfs
        local _elapsed=0 _health
        while [ "$_elapsed" -lt 60 ]; do
            _health=$(docker inspect --format='{{.State.Health.Status}}' seaweedfs-stg 2>/dev/null || echo unknown)
            [ "$_health" = "healthy" ] && break
            sleep 2
            _elapsed=$((_elapsed + 2))
        done
        if [ "$_elapsed" -ge 60 ]; then
            log_error "SeaweedFS 未在 60s 内健康（本地）"
            docker logs seaweedfs-stg --tail 20 2>/dev/null || true
            rm -f "$s3json"
            return 1
        fi
        log_info "SeaweedFS 健康（等待 ${_elapsed} 秒）"
    fi
    rm -f "$s3json"

    # ③ rclone 初始化桶（幂等；2026-09-30 mc 归档停维护迁移）。
    # 匿名读由本部署渲染的 s3.json anonymous identity（Read:<bucket>）授予——
    # 旧 mc anonymous set download 依赖 ACL header，SeaweedFS 未实现
    # （NotImplemented），该调用从来只是 best-effort，迁移后直接移除。
    # 成功判据用 lsd 可列举（mkdir 对已存在桶的退出码因后端而异）。
    log_info "初始化 S3 桶 ${S3_BUCKET}（rclone mkdir，幂等）..."
    if [ "$DEPLOY_TARGET" = "r4s" ]; then
        # r4s 本机 rclone（内网直连 seaweedfs 免中继；二进制一次性部署于
        # /opt/noda/bin/rclone，静态 linux-arm64）。env 须显式 -e 进容器。
        local rrc="docker run --rm --network $NETWORK_NAME -v /opt/noda/bin/rclone:/usr/local/bin/rclone -e RCLONE_CONFIG_SW_TYPE=s3 -e RCLONE_CONFIG_SW_PROVIDER=Other -e RCLONE_CONFIG_SW_ENDPOINT=http://seaweedfs:8333 -e RCLONE_CONFIG_SW_ACCESS_KEY_ID=$S3_ACCESS_KEY -e RCLONE_CONFIG_SW_SECRET_ACCESS_KEY=$S3_SECRET_KEY --entrypoint /usr/local/bin/rclone alpine/socat"
        remote_exec "$rrc mkdir SW:$S3_BUCKET" >/dev/null 2>&1 \
            || log_info "mkdir 非零（可能桶已存在），以可列举验证..."
        if remote_exec "$rrc lsf SW:$S3_BUCKET" >/dev/null 2>&1; then
            log_info "桶可访问：$S3_BUCKET"
        else
            log_error "S3 桶初始化失败（${S3_BUCKET}，r4s rclone 不可列举；若 /opt/noda/bin/rclone 缺失请先部署静态二进制）"
            return 1
        fi
    else
        if RCLONE_CONFIG_SW_TYPE=s3 RCLONE_CONFIG_SW_PROVIDER=Other \
            RCLONE_CONFIG_SW_ENDPOINT=http://127.0.0.1:8333 \
            RCLONE_CONFIG_SW_ACCESS_KEY_ID="$S3_ACCESS_KEY" \
            RCLONE_CONFIG_SW_SECRET_ACCESS_KEY="$S3_SECRET_KEY" \
            rclone mkdir "SW:$S3_BUCKET"; then
            log_info "桶已创建/确认：$S3_BUCKET"
        else
            log_info "mkdir 非零（可能桶已存在），以可列举验证..."
        fi
        if RCLONE_CONFIG_SW_TYPE=s3 RCLONE_CONFIG_SW_PROVIDER=Other \
            RCLONE_CONFIG_SW_ENDPOINT=http://127.0.0.1:8333 \
            RCLONE_CONFIG_SW_ACCESS_KEY_ID="$S3_ACCESS_KEY" \
            RCLONE_CONFIG_SW_SECRET_ACCESS_KEY="$S3_SECRET_KEY" \
            rclone lsf "SW:$S3_BUCKET" >/dev/null 2>&1; then
            :
        else
            log_error "S3 桶初始化失败（${S3_BUCKET}，本地 rclone 不可列举）"
            return 1
        fi
    fi

    log_success "SeaweedFS 部署完成（桶 ${S3_BUCKET} 匿名只读已配置）"
}


# ============================================
# 函数: pipeline_deploy_noda_ops
# ============================================
# noda-ops docker compose recreate（使用 build 模式）
# noda-ops 功能：数据库备份 + Cloudflare Tunnel + Doppler 密钥备份
# （python 爬虫链路已退役，抓取由 noda-api 内置 cron 接管）
# 返回: 0=成功，1=失败
pipeline_deploy_noda_ops()
{
    if [ "$DEPLOY_TARGET" = "r4s" ]; then
        # r4s 远程部署模式
        log_info "noda-ops 重建部署（r4s 远程）"

        # 在 Mac 上构建 noda-ops 镜像（保持现有逻辑）
        log_info "构建 noda-ops 镜像（Mac 本地）..."
        # --no-cache：脚本文件变更必须进镜像（历史爬虫时代即如此，保守保留）
        docker build --no-cache -t noda-ops:latest -f deploy/Dockerfile.noda-ops .

        # 传输镜像到 r4s（先传再删旧容器，避免传失败导致服务中断）
        log_info "传输 noda-ops 镜像到 r4s..."
        if ! transfer_image "noda-ops:latest" "noda-ops:latest"; then
            log_error "noda-ops 镜像传输失败，旧容器保留"
            return 1
        fi

        # 从 Doppler Cloud 拉取密钥（在 Mac 上，per D-22）
        # 使用 --no-file > file 获取明文格式（直接写入文件是加密格式）
        local secrets_file
        secrets_file=$(mktemp /tmp/noda-ops-secrets.XXXXXX.env)
        doppler secrets download --project noda --config prd --format env --no-file > "$secrets_file"
        log_info "已从 Doppler 拉取密钥: $(grep -c '=' "$secrets_file") 个变量"

        # 传输密钥文件到 r4s
        log_info "传输密钥文件到 r4s..."
        cat "$secrets_file" | remote_exec "cat > /tmp/noda-ops-secrets.env"
        rm -f "$secrets_file"

        # 清理可能存在的旧容器（手动创建或僵尸容器）
        log_info "清理旧 noda-ops 容器..."
        remote_exec "docker rm -f noda-ops 2>/dev/null || true"

        # 在 r4s 上启动容器
        if ! remote_exec "cd /opt/noda/noda-infra && docker compose --env-file /tmp/noda-ops-secrets.env \
            -f docker/docker-compose.yml -f docker/docker-compose.prod.yml -f docker/docker-compose.r4s.yml \
            up -d --force-recreate --no-deps noda-ops"; then
            log_error "noda-ops 容器启动失败"
            return 1
        fi

        log_success "noda-ops 重建完成（r4s）"
    else
        # 本地模式：保持现有逻辑
        log_info "noda-ops 重建部署（docker compose recreate）"

        # 从 Doppler Cloud 拉取密钥（B2、PostgreSQL、Cloudflare 等）
        # 使用 --no-file > file 获取明文格式（直接写入文件是加密格式）
        local secrets_file
        secrets_file=$(mktemp /tmp/noda-ops-secrets.XXXXXX.env)
        doppler secrets download --project noda --config prd --format env --no-file > "$secrets_file"
        log_info "已从 Doppler 拉取密钥: $(grep -c '=' "$secrets_file") 个变量"

        # noda-ops 使用 build 模式，需要 --build
        docker compose --env-file "$secrets_file" \
            -f docker/docker-compose.yml -f docker/docker-compose.prod.yml \
            up -d --build --force-recreate --no-deps noda-ops

        rm -f "$secrets_file"
        log_success "noda-ops 重建完成"
    fi
}


# ============================================
# 函数: pipeline_deploy_postgres
# ============================================
# Postgres compose restart（需要备份+人工确认已完成）
# 无需保存镜像（不更换镜像）
# 返回: 0=成功，1=失败
pipeline_deploy_postgres()
{
    # up -d --force-recreate 而非 restart：healthcheck 配置变更（interval/retries/start_period）
    # 只有重建容器才生效，restart 会沿用旧容器已固化的检查配置
    if [ "$DEPLOY_TARGET" = "r4s" ]; then
        # r4s 远程部署模式
        log_info "PostgreSQL 重建部署（r4s 远程 docker compose up -d --force-recreate）"

        remote_compose "up -d --force-recreate postgres" \
            "-f docker/docker-compose.yml -f docker/docker-compose.prod.yml -f docker/docker-compose.r4s.yml"

        log_success "PostgreSQL 重建完成（r4s）"
    else
        # 本地模式：保持现有逻辑
        log_info "PostgreSQL 重建部署（docker compose up -d --force-recreate）"

        docker compose -f docker/docker-compose.yml -f docker/docker-compose.prod.yml \
            up -d --force-recreate postgres

        log_success "PostgreSQL 重建完成"
    fi
}


# ============================================
# 函数: pipeline_infra_health_check
# ============================================
# 服务专属健康检查
# 参数: $1 = SERVICE
# 返回: 0=健康，1=不健康
pipeline_infra_health_check()
{
    local service="$1"

    if [ "$DEPLOY_TARGET" = "r4s" ]; then
        # r4s 远程健康检查模式
        case "$service" in
            nginx)
                # nginx -t 验证配置 + wait_container_healthy（远程；容器名动态解析）
                remote_docker_exec "$(_resolve_nginx_container_remote)" "nginx -t"
                wait_container_healthy "$(_resolve_nginx_container_remote)" 30 true true
                ;;
            noda-ops)
                # 容器健康检查（备份 + Cloudflare Tunnel）
                wait_container_healthy "noda-ops" 60 true true
                ;;
            postgres)
                # pg_isready 验证数据库可连接 + wait_container_healthy（远程）
                remote_docker_exec "noda-infra-postgres-prod" "pg_isready -h localhost -p 5432"
                wait_container_healthy "noda-infra-postgres-prod" 90 true true
                ;;
            seaweedfs)
                # healthcheck 探测 master API（9333/cluster/status，容器内）
                wait_container_healthy "seaweedfs" 60 true true
                ;;
            *)
                log_error "未知服务: $service"
                return 1
                ;;
        esac
    else
        # 本地模式：保持现有逻辑
        case "$service" in
            nginx)
                # nginx -t 验证配置 + wait_container_healthy（容器名动态解析）
                docker exec "$(_resolve_nginx_container)" nginx -t
                wait_container_healthy "$(_resolve_nginx_container)" 30
                ;;
            noda-ops)
                # 容器健康检查（备份 + Cloudflare Tunnel）
                wait_container_healthy "noda-ops" 60
                ;;
            postgres)
                # pg_isready 验证数据库可连接 + wait_container_healthy
                docker exec noda-infra-postgres-prod pg_isready -h localhost -p 5432
                wait_container_healthy "noda-infra-postgres-prod" 90
                ;;
            seaweedfs)
                wait_container_healthy "seaweedfs-stg" 60
                ;;
            *)
                log_error "未知服务: $service"
                return 1
                ;;
        esac
    fi
}


# ============================================
# 函数: pipeline_infra_verify
# ============================================
# 部署后验证（公共基础设施服务）
# 参数: $1 = SERVICE (nginx/seaweedfs/noda-ops/postgres)
# 返回: 0=验证通过，1=验证失败
pipeline_infra_verify()
{
    local service="$1"

    if [ "$DEPLOY_TARGET" = "r4s" ]; then
        case "$service" in
            nginx)
                # Host 头必带：1ef8aaf 起 :81 default_server catch-all 444，
                # 无 Host 探针直接被断连（infra #10 build#94 Verify 失败实证；
                # 与 healthcheck 同款加固）
                remote_docker_exec "$NGINX_CONTAINER" "wget --quiet --tries=1 --spider --header='Host: cdn.noda.co.nz' http://127.0.0.1:81/cdn-health 2>/dev/null"
                # GeoIP 哨兵（2026-09-16）：nearby /geo.json 依赖镜像内置 geoip2
                # 模块 + DBIP 数据 + conf 三件套，任一在发布中丢失该端点即 404——
                # 上面的 spider 探的是 class 块测不出，此处强制校验（失败 = 本次发布失败）
                # 2026-10-10 apex 接管：geo.json 改由 apex 块伺服（nearby 子域全站 301，
                # 探旧 host 会追着重定向直到 too many redirections——#39 实证）
                remote_docker_exec "$NGINX_CONTAINER" "wget -qO /dev/null --header 'Host: noda.co.nz' http://127.0.0.1:81/geo.json"
                log_success "Nginx E2E 验证通过（r4s，含 GeoIP /geo.json 哨兵）"
                ;;
            noda-ops)
                local running
                running=$(remote_exec "docker ps --filter name=noda-ops --filter status=running --format '{{.Names}}'")
                if [ -z "$running" ]; then
                    log_error "noda-ops 容器未运行（r4s）"
                    return 1
                fi
                log_success "noda-ops 验证通过（r4s）: 容器运行中（备份 + Cloudflare Tunnel）"
                ;;
            postgres)
                remote_exec "docker exec noda-infra-postgres-prod pg_isready -h localhost -p 5432"
                log_success "PostgreSQL 验证通过（r4s）"
                ;;
            seaweedfs)
                # E2E：同网络内对桶根发 GET（匿名只读 → 200 ListBucket）
                remote_docker_exec "$NGINX_CONTAINER" "wget --quiet --tries=1 --spider http://seaweedfs:8333/noda-static/"
                log_success "SeaweedFS E2E 验证通过（r4s）"
                ;;
            *)
                log_error "未知服务: $service"
                return 1
                ;;
        esac
    else
        case "$service" in
            nginx)
                # Host 头必带（同 r4s 分支：1ef8aaf :81 catch-all 444 会杀无 Host 探针）
                docker exec "$NGINX_CONTAINER" wget --quiet --tries=1 --spider --header 'Host: cdn.noda.co.nz' http://127.0.0.1:81/cdn-health 2>/dev/null
                # GeoIP 哨兵（同 r4s 分支）：/geo.json 三件套（模块/数据/conf）回归检查
                docker exec "$NGINX_CONTAINER" wget -qO /dev/null --header 'Host: noda.co.nz' http://127.0.0.1:81/geo.json
                log_success "Nginx E2E 验证通过（含 GeoIP /geo.json 哨兵）"
                ;;
            noda-ops)
                local running
                running=$(docker ps --filter name=noda-ops --filter status=running --format '{{.Names}}')
                if [ -z "$running" ]; then
                    log_error "noda-ops 容器未运行"
                    return 1
                fi
                log_success "noda-ops 验证通过: 容器运行中（备份 + Cloudflare Tunnel）"
                ;;
            postgres)
                docker exec noda-infra-postgres-prod pg_isready -h localhost -p 5432
                log_success "PostgreSQL 验证通过"
                ;;
            seaweedfs)
                docker exec "$NGINX_CONTAINER" wget --quiet --tries=1 --spider http://seaweedfs:8333/noda-static-stg/
                log_success "SeaweedFS E2E 验证通过"
                ;;
            *)
                log_error "未知服务: $service"
                return 1
                ;;
        esac
    fi
}

# ============================================
# 函数: pipeline_verify_product
# ============================================
# 产品维度 E2E 验证（noda-apps Pipeline Verify 阶段）
# 纯公网链路（Cloudflare → 边缘反代 → 桶静态壳 / Go API），与部署目标无关：
# LAYER=static 验证「桶页面 + API 直达」，LAYER=api/all 验证所选产品的 API 链路
# 参数: $1 = PRODUCT (class/www/admin/nearby/auth/comment)
# 返回: 0=全部探针 200，1=任一失败
pipeline_verify_product()
{
    local product="$1"
    local retries="${E2E_MAX_RETRIES:-10}"
    local interval="${E2E_INTERVAL:-3}"
    local checks=""

    case "$product" in
        class)
            # 2026-09-17 P4 退役后 prod nginx 对 class /api/* 刻意 410（REST 面下线，
            # 前端全量走 /graphql BFF）——/api/health 探针已失效；API 链路改探
            # /sitemap.xml（nginx 反代 classapi :3001 动态生成，覆盖 API+DB 链，
            # 同 nearby 口径）
            checks="https://class.noda.co.nz/en|class 静态壳
https://class.noda.co.nz/sitemap.xml|class sitemap（反代 Go API）"
            ;;
        www)
            # www.noda.co.nz 301 → noda.co.nz（规范域）；直接探规范域。
            # P4 退役后 /api/* 410，API 链改下方 POST /graphql 冒烟
            # 2026-10-11：/zh/ 已 301 收敛到无斜杠 canonical（9a805b6），探 /zh。
            # 本行未随 9a805b6 同批更新，#812 www 发版 E2E 误红实证。
            checks="https://noda.co.nz/|www 首页
https://noda.co.nz/zh|www 中文页"
            ;;
        admin)
            # 2026-09-19 P4 探针跟进：/api/admin/health 已 410，API 链改 POST /graphql
            checks="https://admin.noda.co.nz/login|admin 登录页"
            ;;
        nearby)
            checks="https://noda.co.nz/|nearby 静态壳（apex）
https://noda.co.nz/sitemap.xml|nearby sitemap（反代 Go，apex）"
            ;;
        auth)
            # 2026-09-19 P4 探针跟进：/api/health 已 410，API 链改 POST /graphql
            checks="https://auth.noda.co.nz/login|auth 登录页"
            ;;
        comment)
            # comment 站无同源 /graphql（service-key 管理端架构），REST 探针随 P4
            # 退役移除；保留管理端页面探针
            checks="https://comments.noda.co.nz/admin|comment 占位页"
            ;;
        *)
            log_error "未知产品: ${product}（可选 class/www/admin/nearby/auth/comment）"
            return 1
            ;;
    esac

    local entry url label code i all_ok="true"
    while IFS= read -r entry; do
        [ -z "$entry" ] && continue
        url="${entry%%|*}"
        label="${entry#*|}"
        code="000"
        # sitemap 反代 Go 动态渲染（3.3 万 URL，20MB 级），10s 窗口恒超时假阴性
        # （2026-10-16 #850/#851 发版实证）——该类 URL 放宽到 40s
        local mt=10
        case "$url" in *sitemap.xml*) mt=40 ;; esac
        for i in $(seq 1 "$retries"); do
            code=$(curl -sk -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time "$mt" "$url" 2>/dev/null || echo "000")
            if [ "$code" = "200" ]; then
                break
            fi
            log_info "等待 $label → 200 ... (${i}/${retries}, HTTP ${code})"
            sleep "$interval"
        done
        if [ "$code" = "200" ]; then
            log_success "$label → 200 ($url)"
        else
            log_error "E2E 验证失败: $label ($url) 最后状态 HTTP ${code}"
            all_ok="false"
        fi
    done <<EOF
$checks
EOF

    # API 链专用探针：P4 退役后公开域无 GET 型 REST 路由（全量 410），改用
    # POST /graphql 冒烟查询（各产品一个廉价公开查询，覆盖 nginx→BFF→gRPC→
    # app 链）。comment 站无同源 /graphql（service-key 管理端架构），不参与。
    local gq_query=""
    local gq_host="https://${product}.noda.co.nz/graphql"
    case "$product" in
        admin)  gq_query='{ me { id } }' ;;
        www)    gq_query='{ nearbyFeed(limit: 1) { items { id } } }'; gq_host="https://noda.co.nz/graphql" ;;
        # 2026-10-26：featuredCourses 随 class 下线删除后改 nearbyFeed 最简形态
        # （零内嵌引号，维持旧 -d 拼装；limit 必填性实测无需 city/types）
        auth)   gq_query='{ me { id } }' ;;
    esac
    if [ -n "$gq_query" ]; then
        local gq_code="000"
        local gq_body
        gq_body=$(mktemp /tmp/noda-gq-verify.XXXXXX)
        for i in $(seq 1 "$retries"); do
            local gq_payload
            gq_payload=$(jq -cn --arg q "$gq_query" '{query: $q}')
            gq_code=$(curl -sk -o "$gq_body" -w '%{http_code}' --connect-timeout 5 --max-time 10 \
                -H 'content-type: application/json' \
                -d "$gq_payload" \
                "$gq_host" 2>/dev/null || echo "000")
            # 2026-10-03 升级：HTTP 200 且响应体无 errors 才算过——
            # 2026-10-02 snagme G8 事故实证 (nil,nil) 形故障会 200+errors，
            # 且容器 crash-loop 的 20-35s 存活窗内只看状态码可侥幸通过
            if [ "$gq_code" = "200" ] && ! grep -q '"errors"' "$gq_body" 2>/dev/null; then
                break
            fi
            log_info "等待 $product api 链（POST /graphql）→ 200 无 errors ... (${i}/${retries}, HTTP ${gq_code})"
            sleep "$interval"
        done
        if [ "$gq_code" = "200" ] && ! grep -q '"errors"' "$gq_body" 2>/dev/null; then
            log_success "$product api 链（POST /graphql）→ 200 无 errors ($gq_host)"
        else
            log_error "E2E 验证失败: $product api 链 (POST /graphql $gq_host) 最后状态 HTTP ${gq_code} body=$(head -c 200 "$gq_body" 2>/dev/null)"
            all_ok="false"
        fi
        rm -f "$gq_body"
    fi

    # nearby pool/ 活性探测（#784，2026-12-26）：发版班自己把池打丢而不自知的
    # 事故面封口——12-25 P1 里静态班蓝绿 mv 后池缺失 33 分钟无任何班内信号
    # （三连败的 scene-asset 测试红被误诊为「CI 环境性失败」）。缺失即红 →
    # 班 FAILURE → 触发侧 tg-notify.sh 走既有 TG 通道告警，无需新增通知面。
    if [ "$product" = "nearby" ]; then
        if ! pipeline_probe_nearby_pool; then
            log_error "E2E 验证失败: nearby pool/ 活性探测（#784）"
            all_ok="false"
        fi
    fi

    if [ "$all_ok" != "true" ]; then
        return 1
    fi
    log_success "产品 $product E2E 验证全部通过"
}

# ============================================
# pipeline_probe_nearby_pool - nearby pool/ 发版后活性探测（#784，2026-12-26）
# ============================================
# 与 cards/default-news.webp 等入口清单同口径：公网链路 curl 实测 200。对池
# 枚举清单做确定性抽样（步长取整，floor 12 / cap 20）+ 三类资产锚点各一
# （美食插画 / 场景卡 / og 分享图）。探测地址带 cache-busting 参数直打源站
# （裸 URL 受边缘 7 天缓存影响会假红/假绿；?cb= 新键必回源；#784 nginx 404
# no-store 后新键负缓存也不会驻留）。全部 200 才过（源站纯静态文件服务，
# 刚发布的树缺文件=事故信号，不设容忍阈值）；每 URL 至多 3 试，防瞬态。
# 返回: 0=抽样全 200；1=任一非 200（含清单<100=池残树，直接判失败）
pipeline_probe_nearby_pool()
{
    local pool_list sample
    pool_list=$(_nearby_pool_file_list)
    local total
    total=$(printf '%s\n' "$pool_list" | grep -c . 2>/dev/null || true)
    if [ "${total:-0}" -lt 100 ]; then
        log_error "pool 活性探测：清单仅 ${total:-0} 文件（<100，池残树/缺失）——发版面异常，缺失即红（#784）"
        return 1
    fi
    # 确定性抽样：步长 = max(1, total/cap)，从首元素起等距取；floor 12 由
    # total≥100 保证（100/20=5 步长 → 20 个样本）
    local step=$(( total / 20 ))
    [ "$step" -lt 1 ] && step=1
    sample=$(printf '%s\n' "$pool_list" | awk -v s="$step" 'NR % s == 1' | head -20)
    # 三类资产锚点（族代表；缺失任一类即漏检一个事故面）
    sample="${sample}
food-scene-restaurant-2.svg
scene-culture-auckland.svg
og/scene-culture-auckland.png"
    local cb url code try_i all_ok="true" probe_n=0
    cb="$(date +%s)-${BUILD_NUMBER:-manual}"
    while IFS= read -r f; do
        [ -z "$f" ] && continue
        probe_n=$((probe_n + 1))
        url="https://cdn.noda.co.nz/sites/nearby/images/nearby/pool/${f}?cb=${cb}"
        code="000"
        for try_i in 1 2 3; do
            code=$(curl -sk -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 20 "$url" 2>/dev/null || echo "000")
            [ "$code" = "200" ] && break
            sleep 2
        done
        if [ "$code" = "200" ]; then
            log_success "pool 活性 [${probe_n}] 200: ${f}"
        else
            log_error "pool 活性失败（#784）: ${f} 最后 HTTP ${code}（源站 ${url}）"
            all_ok="false"
        fi
    done <<EOF
$sample
EOF
    if [ "$all_ok" != "true" ]; then
        return 1
    fi
    log_success "pool 活性探测通过（#784）：${probe_n} 个抽样全 200（含 3 类资产锚点）"
    return 0
}

# ============================================
# 函数: pipeline_infra_cleanup
# ============================================
# 部署后清理（备份文件保留）
# 参数: $1 = SERVICE
# 返回: 0=成功
pipeline_infra_cleanup()
{
    local service="$1"

    # 创建备份目录索引（用于审计）
    ls -la "${BACKUP_HOST_DIR:-$PROJECT_ROOT/docker/volumes/backup}/infra-pipeline/${service}/" 2>/dev/null || true

    case "$service" in
        nginx)
            log_info "$service 无需额外清理（dangling 清理由通用 wrapper 处理）"
            ;;
        noda-ops)
            cleanup_by_date_threshold "noda-ops"
            ;;
        postgres)
            log_info "PostgreSQL 无需额外清理"
            ;;
        seaweedfs)
            log_info "SeaweedFS 无需额外清理"
            ;;
        *)
            log_info "未知服务: ${service}，跳过清理"
            ;;
    esac

    # === 基础设施部署后全面清理（per D-03）===
    cleanup_after_infra_deploy "$service" "${WORKSPACE:-$PWD}"
}

# ============================================
# 函数: pipeline_infra_failure_cleanup
# ============================================
# 部署失败清理（捕获日志）
# 参数: $1 = SERVICE
# 返回: 0=清理完成
pipeline_infra_failure_cleanup()
{
    local service="$1"

    # 捕获目标服务容器日志
    local container_name
    case "$service" in
        nginx)
            container_name="$(_resolve_nginx_container)"
            ;;
        noda-ops)
            container_name="noda-ops"
            ;;
        postgres)
            container_name="noda-infra-postgres-prod"
            ;;
        seaweedfs)
            container_name="seaweedfs"
            ;;
        *)
            container_name="$service"
            ;;
    esac

    docker logs "$container_name" --tail 50 >deploy-failure-infra.log 2>&1 || true
    docker logs "$NGINX_CONTAINER" --tail 50 >deploy-failure-nginx.log 2>&1 || true

    log_info "失败日志已保存"
}

# ============================================
# Pre-prod Pipeline 函数
# ============================================
# 用于 Jenkinsfile.apps 统一 Pipeline 的 pre-prod 阶段
# 三容器拆分（2026-09）→ S5 双容器（2026-09-12 frontend 退役）：
#   preprod-noda-api（Go 七 listener）/ preprod-noda-static（nginx，Mac 本地顶替 preprod-nginx）
# 旧单容器名 noda-apps-preprod 保留为 legacy 清理引用
# 数据库: noda_preprod（独立）
# Keycloak: preprod 独立实例（同 realm）
# ============================================

PREPROD_API_CONTAINER="preprod-noda-api"
PREPROD_FRONTEND_CONTAINER="preprod-noda-frontend"
PREPROD_STATIC_CONTAINER="preprod-noda-static"
PREPROD_CONTAINER="preprod-noda-apps"  # legacy 单容器（清理用）

# _preprod_infra_running - 本地 preprod 基础设施容器（postgres/seaweedfs/static）是否齐全且运行中
# preprod-nginx 已删除——static 容器顶替其反代角色；preprod-keycloak 已随 S5 退役
_preprod_infra_running()
{
    local cname
    # 2026-09-26（#282 实证）：只检真基础设施。preprod-noda-static 是应用层
    # 容器——它缺失（如被误清）时应走快路径 + static 兜底恢复，而非误判
    # "基础设施缺失"触发整栈重建（该路径先 rm postgres、down --remove-orphans
    # 清场，若 up 失败即全栈蒸发）。
    # 2026-11-02（#8 退役收口）：seaweedfs-stg 退出基础设施集——stg 静态已
    # fs-only，它停在位不再触发整栈拉起（否则每次部署都会把已退役的 weed
    # 重新拉起）。s3 回退时 git revert 本函数恢复原判定。
    # shellcheck disable=SC2043  # 单元素集合系退役收敛所致，保留循环形态
    for cname in preprod-postgres; do
        if [ "$(docker inspect -f '{{.State.Running}}' "$cname" 2>/dev/null)" != "true" ]; then
            return 1
        fi
    done
    return 0
}

# _resolve_static_tag - 解析可用的 noda-static 镜像 tag（结果写 _RESOLVED_STATIC_TAG）
# 优先本地最新 tag；缺失则从 Mac registry 逐 tag 拉回 retag（2026-09-26 #281/#282：
# 构建机镜像被清空后，compose 回退拉不存在的 noda-static:latest 静默失败）。
# 返回: 0=解析成功；1=本地与 registry 均无（调用方应响亮失败，勿静默跳过）
_resolve_static_tag()
{
    _RESOLVED_STATIC_TAG=""
    local tag reg_tag
    tag=$(docker images noda-static --format '{{.Tag}}' | grep -v '<none>' | head -1)
    if [ -n "$tag" ]; then
        _RESOLVED_STATIC_TAG="$tag"
        return 0
    fi
    for reg_tag in $(curl -s --max-time 10 http://localhost:5001/v2/noda-static/tags/list 2>/dev/null |
            jq -r '.tags[]?' 2>/dev/null | grep -v '^null$'); do
        if docker pull "localhost:5001/noda-static:${reg_tag}" >/dev/null 2>&1; then
            docker tag "localhost:5001/noda-static:${reg_tag}" "noda-static:${reg_tag}" >/dev/null 2>&1
            _RESOLVED_STATIC_TAG="$reg_tag"
            log_info "本地无 noda-static 镜像，已从 registry 拉回: ${reg_tag}"
            return 0
        fi
    done
    return 1
}

# _preprod_cleanup_legacy - 清理 legacy 单容器时代的 preprod 容器（容器名冲突防护）
# 参数: $1 = mode(remote|local)
# 2026-09-26（#281 实证）：api/static 只在本轮要重建它时才清理——LAYER=api 时
# 无条件 rm static 又不重建，兜底块若拉不到镜像（本地/registry 均无 noda-static）
# preprod 静态边缘永久缺失，健康检查（static→api 链）必超时。
# legacy 三件套（preprod-noda-apps / preprod-nginx / preprod-noda-frontend）恒清。
_preprod_cleanup_legacy()
{
    local mode="$1"
    local cname
    # seaweedfs-stg（#8 退役，2026-11-02）：stg 发布已 fs-only，每次部署顺手
    # 回收残留 weed 容器（手动复活/回退锚遗留）；seaweedfs-data 数据卷不受
    # docker rm 影响（保留至 2026-12-02 删除窗口）。r4s 侧无同名容器（prod
    # 实例名为 seaweedfs），remote 模式为无害空操作。
    local rm_list="$PREPROD_CONTAINER preprod-nginx $PREPROD_FRONTEND_CONTAINER seaweedfs-stg"
    if _layer_want_api; then
        rm_list="$rm_list $PREPROD_API_CONTAINER"
    fi
    if _layer_want_web; then
        rm_list="$rm_list $PREPROD_STATIC_CONTAINER"
    fi
    for cname in $rm_list; do
        if [ "$mode" = "remote" ]; then
            remote_exec "docker rm -f $cname >/dev/null 2>&1 || true"
        else
            docker rm -f "$cname" >/dev/null 2>&1 || true
        fi
    done
}

# pipeline_deploy_preprod_inner - preprod 部署主体（锁由外层包装持有）
# 参数: $1 = GIT_SHA
pipeline_deploy_preprod_inner()
{
    local git_sha="$1"
    local api_image="noda-api:${git_sha}"
    local static_image="noda-static:${git_sha}"

    disk_snapshot "Pre-prod 部署前"

    log_info "部署 Pre-prod 环境（S5 双容器: api + static）..."

    if [ "$DEPLOY_TARGET" = "r4s" ]; then
        # r4s 远程部署模式（休眠路径：noda-apps Pipeline 的 preprod 走 DEPLOY_TARGET=local）
        # ⚠️ 先传镜像再动旧容器（如果传失败，旧容器保留服务不断）；按 LAYER 裁剪
        log_info "r4s 远程部署模式：传输镜像到 r4s（LAYER=${LAYER_FILTER:-all}）..."
        local img
        local transfer_list=()
        if _layer_want_api; then transfer_list+=("$api_image"); fi
        if _layer_want_web; then transfer_list+=("$static_image"); fi
        for img in "${transfer_list[@]}"; do
            if ! transfer_image "$img" "$img"; then
                log_error "Pre-prod 镜像传输失败: ${img}，旧容器保留"
                return 1
            fi
        done

        # 清理旧 preprod 容器（远程；含 legacy 单容器与 preprod-nginx）
        _preprod_cleanup_legacy remote

        # 准备 preprod 专用 env 文件（api，本地生成，传输到 r4s）
        local tmp_api_env=""
        if _layer_want_api; then
            tmp_api_env=$(prepare_preprod_api_env_file) || return 1
            log_info "传输 env 文件到 r4s..."
            cat "$tmp_api_env" | remote_exec "cat > /tmp/preprod-api.env && chmod 600 /tmp/preprod-api.env"
            rm -f "$tmp_api_env"
        fi

        # 启动 preprod 容器（远程）：仅重建本层容器，未触达层保持原容器不动
        if _layer_want_web; then
        log_info "启动 preprod 容器（r4s）: $PREPROD_STATIC_CONTAINER ($static_image)"
        remote_exec "docker run -d \
            --name $PREPROD_STATIC_CONTAINER \
            --network $NETWORK_NAME \
            --network-alias $PREPROD_STATIC_CONTAINER \
            --restart unless-stopped \
            --stop-timeout 30 \
            --security-opt no-new-privileges \
            --cap-drop ALL \
            --cap-add NET_BIND_SERVICE \
            --cap-add CHOWN \
            --cap-add SETGID \
            --cap-add SETUID \
            --read-only \
            --tmpfs /var/cache/nginx \
            --tmpfs /var/run \
            --tmpfs /tmp \
            --memory 128m \
            --memory-reservation 32m \
            --cpus 0.25 \
            --log-driver json-file \
            --log-opt max-size=10m \
            --log-opt max-file=3 \
            --label com.docker.compose.project=preprod \
            --label com.docker.compose.service=preprod-noda-static \
            --label noda.service-group=apps \
            --label noda.environment=preprod \
            --health-cmd \"wget --quiet --tries=1 --spider http://127.0.0.1:80/health || exit 1\" \
            --health-interval 5s \
            --health-timeout 5s \
            --health-retries 3 \
            --health-start-period 10s \
            $static_image"
        fi

        # 更新 preprod upstream 配置（远程）
        local upstream_content
        upstream_content=$(_preprod_upstream_content)

        log_info "更新 preprod upstream 配置（r4s）..."
        echo "$upstream_content" | remote_exec "mkdir -p /opt/noda/noda-infra/config/nginx/snippets && cat > /opt/noda/noda-infra/config/nginx/snippets/upstream-preprod.conf"

        # reload nginx（远程）
        reload_nginx

        # 发布后统一清理：Mac+r4s 镜像保留、registry retention+GC（失败不回滚部署）
        pipeline_post_publish_cleanup

        log_success "Pre-prod 部署完成（r4s）: $PREPROD_API_CONTAINER + $PREPROD_STATIC_CONTAINER"
    else
        # 本地模式（Mac）：用 docker-compose.preprod-local.yml
        # 包含 postgres + keycloak + 应用三容器（static 顶替原 preprod-nginx），独立于 prod 基础设施
        local compose_file="$PROJECT_ROOT/docker/docker-compose.preprod-local.yml"

        # 自愈：CleanBeforeCheckout 会清掉 gitignored 的 s3.json（seaweedfs-stg
        # bind-mount 源）——缺失则从持久检出恢复，防容器下次 recreate 崩溃
        ensure_stg_s3_json

        log_info "部署本地 preprod (docker compose): $api_image / $static_image"

        # 密钥源头隔离（环境隔离规则）：顶层 load_secrets 加载 prd（live key），
        # preprod 禁用任何 prod key——此处从 Doppler prd_pre 覆盖 STRIPE_/ANTHROPIC_ 前缀。
        # 子 shell 内覆盖，不污染父进程（prod 阶段 envsubst 仍取 prd 导出值）。
        # ANTHROPIC 当前 prd_pre 与 prd 同值（共用违规待开发 key 建好后替换 prd_pre 值）
        # COMMENT_SERVICE_KEY：评论服务间凭据按环境隔离（2026-09 auth/comment 迁移）
        local _preprod_key_override
        local _preprod_doppler_args=""
        # prd_pre 用专用 token（Jenkins 主 token 只授权 prd，读 prd_pre 返回空导出）
        if [ -n "${DOPPLER_TOKEN_PREPROD:-}" ]; then
            _preprod_doppler_args="--token ${DOPPLER_TOKEN_PREPROD}"
        fi
        _preprod_key_override=$(doppler secrets download ${_preprod_doppler_args} --project noda --config prd_pre --no-file --format=env 2>/dev/null | grep -E '^(STRIPE_|ANTHROPIC_|COMMENT_SERVICE_KEY|GOOGLE_OAUTH_|GOOGLE_MAPS_EMBED_KEY|WECHAT_OAUTH_|FACEBOOK_OAUTH_|APPLE_OAUTH_|X_OAUTH_|TOKEN_SECRET|RENEWAL_TOKEN_SECRET|AUTH_STATE_SECRET|EMAIL_SERVICE_API_KEY|EVENTFINDA_)' || true)
        if [ -z "$_preprod_key_override" ]; then
            log_warn "prd_pre 密钥导出为空，preprod 将无 Stripe/Anthropic 凭据"
        fi

        if _preprod_infra_running; then
            # 快路径：postgres/keycloak 保持运行，只重建应用三容器。
            # 省掉整栈 down/up（keycloak 冷启动 30s+ + postgres healthcheck）。
            # static 用 resolver 127.0.0.11 动态解析容器名，容器重建换 IP 自动生效。
            # 先清理 legacy 单容器与 preprod-nginx（80/443 被其占用会导致
            # preprod-noda-static 绑定失败；旧单容器也不再被新 upstream 引用）。
            log_info "清理 legacy preprod 容器（preprod-noda-apps / preprod-nginx）..."
            _preprod_cleanup_legacy local
            log_info "基础设施容器运行中，按 LAYER 重建应用容器..."
            (
                if [ -n "$_preprod_key_override" ]; then
                    eval "export ${_preprod_key_override//$'\n'/ }"
                fi
                local svc_list=""
                local img_envs=""
                if _layer_want_api; then
                    svc_list="$svc_list preprod-noda-api"
                    img_envs="$img_envs NORA_API_IMAGE=$api_image"
                fi
                if _layer_want_web; then
                    svc_list="$svc_list preprod-noda-static"
                    img_envs="$img_envs NORA_STATIC_IMAGE=$static_image"
                fi
                # 只重建本层服务：未触达层不动（镜像标签不存在时 compose 会尝试拉取而失败）
                eval "COMPOSE_PROJECT_NAME=preprod $img_envs docker compose -f $compose_file up -d --no-deps --force-recreate $svc_list"
                # 兼顾 api 重建的依赖级联历史行为：兜底确保 static 在位（幂等）。
                # LAYER=api 时本次未构建 static 镜像——用本地/registry 最新
                # noda-static tag（2026-09-13 起构建不打 latest，不传 env 会踩
                # 模板 fallback 失败）；均无则响亮失败（#281 教训：静默跳过 =
                # 静态边缘永久缺失，健康检查报不明超时）
                if ! _layer_want_web; then
                    if ! _resolve_static_tag; then
                        log_error "本地与 registry 均无 noda-static 镜像，无法确保 preprod 静态边缘在位——先跑一次 LAYER=all/static 构建"
                        exit 1
                    fi
                    img_envs="$img_envs NORA_STATIC_IMAGE=noda-static:${_RESOLVED_STATIC_TAG}"
                fi
                eval "COMPOSE_PROJECT_NAME=preprod $img_envs docker compose -f $compose_file up -d --no-deps preprod-noda-static"
            )
            # 子 shell 的 exit 不中断父进程（sh 步骤无 set -e）——显式校验 static 在位，
            # 缺失立即失败，别拖到健康检查才报一个超时（#281 教训）
            if ! docker inspect -f '{{.State.Running}}' "$PREPROD_STATIC_CONTAINER" 2>/dev/null | grep -q true; then
                log_error "preprod-noda-static 未在运行——静态边缘缺失（${PREPROD_STATIC_CONTAINER}）"
                return 1
            fi
        else
            # 兜底路径：基础设施容器缺失（首次部署/被手动清理），整栈拉起
            log_info "基础设施容器缺失，整栈启动本地 preprod..."
            # 先停止并清理旧的 preprod 容器（避免容器名冲突）
            # 注意：旧容器可能由不同 project name 创建，compose down 无法清理
            # 因此先按固定容器名 docker rm -f，再 compose down 清理孤儿
            # （含 legacy 单容器 preprod-noda-apps 与已删除的 preprod-nginx）
            log_info "清理旧的 preprod 容器..."
            for cname in preprod-postgres preprod-keycloak; do
                docker rm -f "$cname" 2>/dev/null || true
            done
            _preprod_cleanup_legacy local
            COMPOSE_PROJECT_NAME=preprod \
            docker compose -f "$compose_file" down --remove-orphans 2>/dev/null || true

            (
                if [ -n "$_preprod_key_override" ]; then
                    eval "export ${_preprod_key_override//$'\n'/ }"
                fi
                local img_envs=""
                if _layer_want_api; then img_envs="$img_envs NORA_API_IMAGE=$api_image"; fi
                if _layer_want_web; then
                    img_envs="$img_envs NORA_STATIC_IMAGE=$static_image"
                elif _resolve_static_tag; then
                    # 整栈 up 必建 static——LAYER=api 时无本轮 static 镜像，
                    # 用本地/registry tag 兜底（#282 教训：缺 env 回退拉不存在的
                    # noda-static:latest，up 整体失败，清场后全栈蒸发）
                    img_envs="$img_envs NORA_STATIC_IMAGE=noda-static:${_RESOLVED_STATIC_TAG}"
                else
                    log_error "本地与 registry 均无 noda-static 镜像——整栈启动必需 static，先跑一次 LAYER=all/static 构建"
                    exit 1
                fi
                eval "COMPOSE_PROJECT_NAME=preprod $img_envs docker compose -f $compose_file up -d --force-recreate"
            )
            # 子 shell 的 exit 不中断父进程（sh 步骤无 set -e）——整栈 up 后显式校验
            # 核心容器在运行，缺失立即失败（#282 教训：清场后 up 失败=全栈蒸发）
            for _cname in preprod-postgres seaweedfs-stg "$PREPROD_API_CONTAINER" "$PREPROD_STATIC_CONTAINER"; do
                if ! docker inspect -f '{{.State.Running}}' "$_cname" 2>/dev/null | grep -q true; then
                    log_error "整栈启动后 ${_cname} 未在运行——up 失败（镜像缺失/拉取被拒？）"
                    return 1
                fi
            done

            # 确保 keycloak 数据库存在（init SQL 可能无法 CREATE DATABASE）
            docker exec preprod-postgres psql -U postgres -c "CREATE DATABASE keycloak" 2>/dev/null || true

            # 等待容器就绪
            log_info "等待容器启动..."
            sleep 10
        fi

        # 发布后统一清理（本地模式：Mac 镜像保留 + registry；失败不回滚部署）
        pipeline_post_publish_cleanup

        log_success "Pre-prod 部署完成（本地 Mac）: $api_image / $static_image"
        log_info "  class:     https://class-preprod.noda.co.nz/"
    fi
}

# _preprod_upstream_content - 生成 preprod upstream snippet 内容
# ⚠️ $preprod_{class,liuyao,auth_app,admin,comments}_upstream 五个应用变量为 legacy 保留：
# prod nginx default.conf 的 *-preprod 块仍引用（缺定义会致 nginx 启动失败），
# 但 S5 起 preprod 页面由桶伺服，这些变量在活跃路径上已无消费（r4s-preprod 模式休眠）。
_preprod_upstream_content()
{
    cat <<UPEOF
# noda 三容器 preprod upstream 变量 — 在 pre-prod server block 中 include
# 使用 resolver 127.0.0.11 动态解析 DNS，容器重建后自动刷新 IP
# 由 pipeline_deploy_preprod() / update_preprod_upstream() 更新
# 三容器拆分（2026-09）：preprod-noda-frontend（Next.js）/ preprod-noda-api（Go API）
set \$preprod_class_upstream ${PREPROD_FRONTEND_CONTAINER}:3000;
set \$preprod_auth_app_upstream ${PREPROD_FRONTEND_CONTAINER}:3004;
set \$preprod_admin_upstream ${PREPROD_FRONTEND_CONTAINER}:3006;
set \$preprod_comments_upstream ${PREPROD_FRONTEND_CONTAINER}:3012;
set \$preprod_class_api_upstream ${PREPROD_API_CONTAINER}:3001;
set \$preprod_admin_api_upstream ${PREPROD_API_CONTAINER}:3011;
UPEOF
}

# prepare_preprod_api_env_file - 生成 preprod api env 文件（env-noda-api-preprod.env）
# 返回: 临时 env 文件路径（通过 echo 输出）
prepare_preprod_api_env_file()
{
    local tmp_file="/tmp/noda-api-preprod.env.$$"
    _prepare_env_file \
        "$PROJECT_ROOT/docker/env-noda-api-preprod.env" \
        "$tmp_file" \
        '${NODA_DISABLED_JOBS} ${POSTGRES_USER} ${POSTGRES_PASSWORD} ${RESEND_API_KEY} ${RENEWAL_TOKEN_SECRET} ${ANTHROPIC_AUTH_TOKEN} ${ANTHROPIC_BASE_URL} ${ANTHROPIC_API_KEY} ${ANTHROPIC_MODEL} ${ANTHROPIC_MAX_TOKENS} ${ANTHROPIC_FALLBACK_AUTH_TOKEN} ${ANTHROPIC_FALLBACK_BASE_URL} ${ANTHROPIC_FALLBACK_API_KEY} ${ANTHROPIC_FALLBACK_MODEL} ${TOKEN_SECRET} ${EMAIL_SERVICE_API_KEY} ${STRIPE_SECRET_KEY} ${STRIPE_WEBHOOK_SECRET} ${STRIPE_PRICE_DEEP_READ} ${EVENTFINDA_API_HOST} ${EVENTFINDA_API_USERNAME} ${EVENTFINDA_API_PASSWORD} ${WECHAT_OAUTH_CLIENT_ID} ${WECHAT_OAUTH_CLIENT_SECRET} ${FACEBOOK_OAUTH_CLIENT_ID} ${FACEBOOK_OAUTH_CLIENT_SECRET} ${APPLE_OAUTH_CLIENT_ID} ${X_OAUTH_CLIENT_ID} ${X_OAUTH_CLIENT_SECRET} ${NEARBY_PUSH_VAPID_PUBLIC_KEY} ${NEARBY_PUSH_VAPID_PRIVATE_KEY} ${GSC_SA_KEY_JSON} ${GOOGLE_MAPS_EMBED_KEY}' \
        || return 1
    echo "$tmp_file"
}

# update_preprod_upstream - 更新 preprod nginx upstream 配置（本地宿主机 snippets）
update_preprod_upstream()
{
    local upstream_content
    upstream_content=$(_preprod_upstream_content)

    local snippets_dir
    snippets_dir=$(get_host_snippets_dir)
    local host_conf="$snippets_dir/upstream-preprod.conf"

    local tmp_file="${host_conf}.tmp.$$"
    echo "$upstream_content" >"$tmp_file"
    mv "$tmp_file" "$host_conf"

    log_info "preprod upstream 已更新: $host_conf"
}

# pipeline_health_check_preprod - preprod 三容器健康检查
pipeline_health_check_preprod()
{
    log_info "Pre-prod 健康检查..."

    if [ "$DEPLOY_TARGET" = "r4s" ]; then
        # r4s 远程健康检查模式：依次等待三容器 healthy
        log_info "Pre-prod 健康检查（r4s 远程）..."
        local health_timeout="$((HEALTH_CHECK_MAX_RETRIES * HEALTH_CHECK_INTERVAL))"
        wait_container_healthy "$PREPROD_API_CONTAINER" "$health_timeout" true true || return 1
        wait_container_healthy "$PREPROD_STATIC_CONTAINER" "$health_timeout" true true || return 1
        log_success "Pre-prod 健康检查通过（r4s 双容器）"
        return 0
    else
        # 本地模式（Mac）：容器无宿主端口映射，经 static 反代依次探测链路
        #（2026-10-10 T11 手术配套：liuyao 探针摘除——新镜像无 liuyao 监听必超时；
        #  2026-10-25 class 整站 410 下线（noda-apps #46）配套：探针迁 nearby-preprod
        #  ——class-preprod 块已整块 410，原 /api/health 与 /en 探测必超时）：
        #   1. nearby /sitemap.xml — static → api 链（preprod-noda-api:3014，sitemap 走 api）
        #   2. nearby /            — static → 桶静态站链（SeaweedFS stg 桶伺服）
        log_info "Pre-prod 健康检查（本地 Mac, via static 反代）..."
        local retries="${HEALTH_CHECK_MAX_RETRIES:-30}"
        local interval="${HEALTH_CHECK_INTERVAL:-4}"
        local url label url_ok="false"
        for check in \
            "https://nearby-preprod.noda.co.nz/sitemap.xml|nearby static→api 链" \
            "https://nearby-preprod.noda.co.nz/|nearby static→桶静态站链"; do
            url="${check%%|*}"
            label="${check##*|}"
            url_ok="false"
            local i code
            for i in $(seq 1 "$retries"); do
                code=$(curl -sk -o /dev/null -w "%{http_code}" --max-time 10 "$url" 2>/dev/null || echo "000")
                if [ "$code" = "200" ]; then
                    log_success "Pre-prod $label → 200 ($url)"
                    url_ok="true"
                    break
                fi
                log_info "等待 preprod 就绪（${label}）... (${i}/${retries}, HTTP ${code})"
                sleep "$interval"
            done
            if [ "$url_ok" != "true" ]; then
                log_error "Pre-prod 健康检查超时 ($label: $url)"
                return 1
            fi
        done
        log_success "Pre-prod 健康检查全部通过（本地 Mac 三链路）"
        return 0
    fi
}

# ============================================
# 函数: pipeline_release_lock
# ============================================
# 释放部署锁（供 Jenkins post 块调用）
# 返回: 0=释放成功
pipeline_release_lock()
{
    # 无条件释放：preprod 本地部署（DEPLOY_TARGET=local）同样在 preflight 获取了
    # r4s 部署锁——按 TARGET 过滤曾导致 normal 模式每次发版泄漏锁，
    # 后续构建无限等待（2026-09-13 build 335 实证）
    #
    # 并行化（2026-09-13）：锁按资源维度命名，且并行构建可能同时持有不同锁——
    # 只释放「本构建」登记在 NODA_LOCK_REGISTRY 的锁（mkdir 锁无属主语义，
    # 盲放全局锁名会拆掉别的并行构建正持有的锁）。构建硬杀后 30 分钟由
    # acquire 的陈旧锁自愈兜底。
    if [ -n "${NODA_LOCK_REGISTRY:-}" ] && [ -f "$NODA_LOCK_REGISTRY" ]; then
        # 先读全再循环——release 内部会重写 registry 文件，流式读会错乱
        local lk
        for lk in $(cat "$NODA_LOCK_REGISTRY" 2>/dev/null); do
            [ -n "$lk" ] && release_deploy_lock "$lk"
        done
        rm -f "$NODA_LOCK_REGISTRY"
    fi
    log_info "部署锁已释放（本构建登记的全部锁）"
}

# ============================================
# 并行化包装（2026-09-13）：锁只在实际操作共享容器时持有——
#   preprod 部署持 apps-preprod（preprod-noda-api/static 容器）
#   prod 部署持 apps-prod（noda-api-prod/static 容器 + upstream 切流）
# 构建A 的 preprod 验证窗口内，构建B 可直接执行 prod 部署。
# 锁获取成功即登记到 NODA_LOCK_REGISTRY（按构建隔离），post always 兜底
# 只释放本构建持有的锁；部署函数内所有 return 路径由包装统一 release。
NODA_LOCK_REGISTRY="${NODA_LOCK_REGISTRY:-${WORKSPACE:-/tmp}/.noda-locks-${BUILD_NUMBER:-$$}}"

# _gate_lock_name - 队列门禁锁名（2026-12-17 按层拆分）
# 背景：build-<product> 单锁被 static/api 两层共用——static 班整程 20-30min
# 持锁，api 班 900s 等锁窗口数学上必死（当日 nearby 3 班锁超时全部落在 static
# 构建窗口实证）。拆分后 api/static 各持 build-<product>-<layer>；真实变更点
# 本就由下游资源锁序列化（static: static-publish→publish-<product>；api:
# apps-preprod/apps-prod；deploy_prod 内 apps-prod→static-publish 嵌套取锁
# 顺序全局一致），门禁锁只管「同产品同层不叠班」，拆分不引入新锁环。
# LAYER=all 与不传层（infra 管线 SERVICE 班）保留产品级 build-<product> 旧名
# ——5 产品 LAYER=all 班与 infra 班行为零变化。
# 参数:
#   $1: svc - 产品/服务标识
#   $2: layer - api / static / all（缺省 all=产品级锁，向后兼容）
# 输出: 锁名（stdout）；未知层级 log_error + return 1
_gate_lock_name()
{
    local svc="$1" layer="${2:-all}"
    case "$layer" in
        api)    printf 'build-%s-api' "$svc" ;;
        static) printf 'build-%s-static' "$svc" ;;
        all|"") printf 'build-%s' "$svc" ;;
        *)
            log_error "队列门禁未知层级: ${layer}（合法: api/static/all）"
            return 1
            ;;
    esac
}

# ============================================
# Newest-wins 同层超越守卫（2026-12-18 业主拍板；#1970/#1971 判例）
# ============================================
# 语义：同产品层重叠（同层互斥，api↔static 允许并行，all 与任意层重叠——与
# 触发端 1.5 防堆班同口径）的班次，**编号大者胜**：
#   • 本班（编号小）发现更新同层班 live 或已 SUCCESS → 主动让位（rc=2 →
#     Jenkinsfile 标 ABORTED；交付由更新班承载）
#   • 本班（编号大）发现更旧同层班 live（审批窗滞留/在途）→ 经 Jenkins API
#     stop 旧班（旧班 post always 自行释放锁与登记，幂等安全）
#   • 已进入 Deploy Prod 执行段的旧班绝不 REST 中止（.deploying 标记保护）——
#     中断执行中部署可能留半成品；新班随后部署覆盖，终态仍是最新
#   • 语境（2026-12-19 业主定「只发布一版最新代码」）：全语境 strict——同层更
#     新班 live 即让位/被停，旧代码不再先发一版（2026-12-18 lenient 语境「仅
#     更新班已 SUCCESS 才让位」随当日审批窗撤销失去依据，Jenkinsfile 不再导出；
#     NODA_SUPERSEDE_MODE 保留为通用机制，默认 strict）
# 状态目录（本机 Mac 全槽位共享，构建仅落本机 agent）：
#   $HOME/.jenkins/noda-apps-state/<PRODUCT>/<BUILD>.<layer>.live|.deploying|.done
#   .done 内容=终态结果（仅 SUCCESS 参与「已交付超越」判定）
# live 判定：Jenkins API building=true（匿名读，同 _lock_owner_dead 口径）；
#   API 不可达回退 mtime<8h（覆盖 6h 审批窗 + Build/Test 余量）；API 判死即剔
#   除殭尸标记（硬杀班自愈）。48h 以上标记扫描时顺手清扫。
# 环境依赖：BUILD_NUMBER / PRODUCT / LAYER（Jenkins params 自动注入为 env）；
#   REST 中止凭据由 _supersede_resolve_auth 解析（可选注入 NODA_JENKINS_ADMIN_
#   TOKEN，或回退主机路径 scripts/jenkins/config/jenkins-admin.env）——缺失时
#   降级为跳过主动中止、仅保留让位路径。无产品/层上下文的其他调用方零影响。
_supersede_state_dir()
{
    printf '%s/.jenkins/noda-apps-state/%s' "${HOME}" "$1"
}

# 层重叠判定：同层 / 任一方为 all（与触发端防堆班同口径）
_supersede_layer_overlap()
{
    local a="$1" b="$2"
    [ "$a" = "$b" ] || [ "$a" = "all" ] || [ "$b" = "all" ]
}

# Jenkins API 探活单班：0=building / 1=已结束 / 2=不可达或响应异常
_supersede_build_live()
{
    local n="$1" st
    st=$(curl -sf --connect-timeout 3 --max-time 8 \
        "http://localhost:8080/job/noda-apps/${n}/api/json?tree=building" 2>/dev/null |
        grep -o '"building":[a-z]*' | head -n 1 || true)
    if [ "$st" = '"building":true' ]; then return 0; fi
    if [ "$st" = '"building":false' ]; then return 1; fi
    return 2
}

# live 标记活性复核：API 判活=0；判死顺手剔殭尸标记返回 1；
# API 不可达回退 mtime<8h（返回值即活性）
_supersede_marker_active()
{
    local f="$1" n
    n=$(basename "$f" | cut -d. -f1)
    _supersede_build_live "$n"
    case $? in
        0) return 0 ;;
        1) rm -f "$f" 2>/dev/null || true; return 1 ;;
        *) [ -n "$(find "$f" -mmin -480 2>/dev/null)" ] ;;
    esac
}

# 让位动作：写哨兵文件（供 Jenkinsfile catch 读取班号并标 ABORTED）
_supersede_yield()
{
    local sup="$1" basis="$2"
    local flag="/tmp/noda-superseded-${BUILD_NUMBER:-0}.flag"
    printf '%s' "$sup" > "$flag" 2>/dev/null || true
    log_warn "⛔ newest-wins：本班 #${BUILD_NUMBER:-?} 已被同层更新班次 #${sup} 超越（${basis}），主动让位中止——交付由 #${sup} 承载"
}

# REST 认证解析（供 _supersede_abort_older）：
#   ① NODA_JENKINS_ADMIN_TOKEN（可选注入，API token 免 crumb，最省事）
#   ② 回退：主机路径读 scripts/jenkins/config/jenkins-admin.env（与本仓库
#     trigger-and-approve.sh / BACKUP_HOST_DIR 的主机路径模式同款；gitignored
#     + 600 权限）——密码 basic-auth 的 POST 必须带 crumb+session cookie（同一
#     curl jar），与触发脚本三坑判例一致
# 输出：设全局 _SUP_AUTH/_SUP_CRUMB/_SUP_COOKIE 供单次调用；无凭据时置空
# （调用方据此降级跳过主动中止）
_supersede_resolve_auth()
{
    _SUP_AUTH=""; _SUP_CRUMB=""; _SUP_COOKIE=()
    if [ -n "${NODA_JENKINS_ADMIN_TOKEN:-}" ]; then
        _SUP_AUTH="admin:${NODA_JENKINS_ADMIN_TOKEN}"
        return 0
    fi
    local env_file="${SUPERSEDE_ADMIN_ENV:-${HOME}/Project/noda-infra/scripts/jenkins/config/jenkins-admin.env}"
    [ -r "$env_file" ] || return 1
    # shellcheck disable=SC1090
    . "$env_file"
    if [ -z "${JENKINS_ADMIN_USER:-}" ] || [ -z "${JENKINS_ADMIN_PASSWORD:-}" ]; then
        return 1
    fi
    local jar crumb_json
    jar=$(mktemp /tmp/noda-supersede.XXXXXX) && mv "$jar" "${jar}.jar" && jar="${jar}.jar"
    crumb_json=$(curl -sf --connect-timeout 3 --max-time 8 -c "$jar" \
        -u "${JENKINS_ADMIN_USER}:${JENKINS_ADMIN_PASSWORD}" \
        'http://localhost:8080/crumbIssuer/api/json' 2>/dev/null || true)
    if [ -z "$crumb_json" ]; then
        rm -f "$jar"
        return 1
    fi
    local crumb_field crumb_val
    crumb_field=$(printf '%s' "$crumb_json" | python3 -c 'import sys,json;print(json.load(sys.stdin)["crumbRequestField"])' 2>/dev/null || true)
    crumb_val=$(printf '%s' "$crumb_json" | python3 -c 'import sys,json;print(json.load(sys.stdin)["crumb"])' 2>/dev/null || true)
    if [ -z "$crumb_field" ] || [ -z "$crumb_val" ]; then
        rm -f "$jar"
        return 1
    fi
    _SUP_AUTH="${JENKINS_ADMIN_USER}:${JENKINS_ADMIN_PASSWORD}"
    _SUP_CRUMB="-H ${crumb_field}:${crumb_val}"
    _SUP_COOKIE=(-b "$jar")
    # jar 留给本次 POST 用，POST 后由调用方经 _SUP_COOKIE 引用；注册一次性清理
    _SUP_JAR="$jar"
    return 0
}

# 主动中止更旧同层班（一次性标记防 5s 轮询重复 POST；.deploying 保护；
# 凭据缺失降级跳过；失败回滚一次性标记下轮重试）
_supersede_abort_older()
{
    local older="$1" dir f dmark code
    dir=$(_supersede_state_dir "${PRODUCT:-}")
    f="$dir/${older}.${LAYER}.aborted-by-${BUILD_NUMBER:-0}"
    if [ -e "$f" ]; then return 0; fi
    : > "$f" 2>/dev/null || true
    dmark="$dir/${older}.${LAYER}.deploying"
    if [ -e "$dmark" ] && [ -n "$(find "$dmark" -mmin -60 2>/dev/null)" ]; then
        log_info "newest-wins：旧班 #${older} 已进入 Deploy Prod 执行段（.deploying 新鲜），不中止——执行中部署不可断；其让位只发生在等锁窗口（strict 钩子自查），或完成后由本班覆盖"
        return 0
    fi
    if ! _supersede_resolve_auth; then
        log_warn "newest-wins：旧班 #${older} 同层在途，但无可用凭据（token 未注入且 ${SUPERSEDE_ADMIN_ENV:-$HOME/Project/noda-infra/scripts/jenkins/config/jenkins-admin.env} 不可读），跳过主动中止"
        return 0
    fi
    code=$(curl -s -o /dev/null -w '%{http_code}' -m 10 \
        "${_SUP_COOKIE[@]}" -u "$_SUP_AUTH" ${_SUP_CRUMB:+$_SUP_CRUMB} -X POST \
        "http://localhost:8080/job/noda-apps/${older}/stop" 2>/dev/null || echo 000)
    [ -n "${_SUP_JAR:-}" ] && rm -f "$_SUP_JAR"
    if [ "$code" = "302" ] || [ "$code" = "200" ] || [ "$code" = "409" ]; then
        log_warn "✂️ newest-wins：已向旧班 #${older} 发送 stop（HTTP ${code}）——同层旧班让位，交付由本班 #${BUILD_NUMBER} 承载（旧班 post 自行释放锁）"
    else
        log_warn "newest-wins：旧班 #${older} stop 返回 HTTP ${code}（凭据失效/已结束?）——不阻塞本班继续"
        rm -f "$f" 2>/dev/null || true
    fi
    return 0
}

# 注册本班 live 标记（Queue Gate 入口调用；静默幂等）
pipeline_supersede_register()
{
    local product="${PRODUCT:-}" layer="${LAYER:-}" dir
    [ -n "$product" ] && [ -n "$layer" ] || return 0
    dir=$(_supersede_state_dir "$product")
    mkdir -p "$dir" 2>/dev/null || return 0
    : > "${dir}/${BUILD_NUMBER}.${layer}.live" 2>/dev/null || true
}

# 标记本班进入 Deploy Prod 实际执行段（资源门禁后、动手前调用）：此后更新班
# 不会对我 REST 中止——保护执行中部署免留半成品；等锁窗口不在此保护内
#（strict 钩子每 5s 自查让位，让位只发生在等锁窗口，绝不断在执行中）
pipeline_supersede_mark_deploying()
{
    local product="${PRODUCT:-}" layer="${LAYER:-}" dir
    [ -n "$product" ] && [ -n "$layer" ] || return 0
    dir=$(_supersede_state_dir "$product")
    mkdir -p "$dir" 2>/dev/null || return 0
    : > "${dir}/${BUILD_NUMBER}.${layer}.deploying" 2>/dev/null || true
}

# 核心扫描（acquire_deploy_lock 等待钩子 + 各入口显式调用）：
# 返回 0=无超越；2=本班应让位（哨兵文件已写）；更旧班在途时按语境主动中止
pipeline_supersede_scan()
{
    local product="${PRODUCT:-}" layer="${LAYER:-}"
    local mode="${NODA_SUPERSEDE_MODE:-strict}"
    if [ -z "$product" ] || [ -z "$layer" ]; then
        return 0
    fi
    local dir my stem n flayer f
    local newest_live=0 newest_success=0 older_live=""
    dir=$(_supersede_state_dir "$product")
    [ -d "$dir" ] || return 0
    my="${BUILD_NUMBER:-0}"
    # 48h 陈旧标记清扫（殭尸 live 由活性复核剔除，这里兜底 done/aborted-by）
    find "$dir" -type f -mmin +2880 -delete 2>/dev/null || true
    for f in "$dir"/*.live "$dir"/*.done; do
        [ -e "$f" ] || continue
        stem=$(basename "$f")
        n=${stem%%.*}
        flayer=$(printf '%s' "$stem" | cut -d. -f2)
        _supersede_layer_overlap "$layer" "$flayer" || continue
        [ "$n" = "$my" ] && continue
        case "${stem##*.}" in
            live)
                _supersede_marker_active "$f" || continue
                if [ "$n" -gt "$my" ]; then
                    newest_live=$n
                elif [ "$mode" = "strict" ] && [ -z "$older_live" ]; then
                    older_live=$n
                fi
                ;;
            done)
                if [ "$(head -n1 "$f" 2>/dev/null)" = "SUCCESS" ] && [ "$n" -gt "$my" ]; then
                    newest_success=$n
                fi
                ;;
        esac
    done
    # ① 已被成功交付超越：任何语境都让位（再部署只会回退覆盖最新交付）
    if [ "$newest_success" -gt 0 ]; then
        _supersede_yield "$newest_success" "已 SUCCESS 交付"
        return 2
    fi
    # ② strict 语境：更新班 live 即让位（含排队刚出队者）
    if [ "$newest_live" -gt 0 ] && [ "$mode" = "strict" ]; then
        _supersede_yield "$newest_live" "live"
        return 2
    fi
    # ③ strict 语境：更旧班 live（审批窗滞留/在途）→ 主动中止旧班
    if [ -n "$older_live" ] && [ "$mode" = "strict" ]; then
        _supersede_abort_older "$older_live"
    fi
    return 0
}

# 收尾（post always 调用，无 Doppler 依赖）：done 标记落终态 + 清本班
# live/deploying/让位哨兵；殭尸标记由活性复核与 48h 清扫兜底
pipeline_supersede_finalize()
{
    local product="${PRODUCT:-}" layer="${LAYER:-}" dir stem
    [ -n "$product" ] && [ -n "$layer" ] || return 0
    dir=$(_supersede_state_dir "$product")
    if [ -d "$dir" ]; then
        for stem in "${BUILD_NUMBER}.${layer}.live" "${BUILD_NUMBER}.${layer}.deploying"; do
            rm -f "${dir}/${stem}" 2>/dev/null || true
        done
        printf '%s' "${SUPERSEDE_RESULT:-UNKNOWN}" \
            > "${dir}/${BUILD_NUMBER}.${layer}.done" 2>/dev/null || true
    fi
    rm -f "/tmp/noda-superseded-${BUILD_NUMBER:-0}.flag" 2>/dev/null || true
}

# pipeline_queue_gate - 同产品同层队列门禁（Jenkinsfile 首阶段调用，2026-09-13；
# 2026-12-17 锁名按层拆分，见 _gate_lock_name）
# 语义：同一产品同一层的多条 Pipeline 不允许同时构建——后触发者在门禁处等待
# （不做 checkout/测试/传输等任何实际工作），先到者完成后自动接棒；
# 等待超过 GATE_WAIT_SECONDS（默认 900s）则明确失败并释放 executor。
# 锁登记 NODA_LOCK_REGISTRY，post always 兜底释放；normal 模式在 Human
# Approval 前主动释放（避免审批挂起阻塞同层后续发布），Deploy Prod
# /Rebuild 前经本函数重新获取。
pipeline_queue_gate()
{
    local svc="$1"
    local layer="${2:-all}"
    if [ -z "$svc" ]; then
        log_error "队列门禁缺少服务标识"
        return 1
    fi
    local lock_name
    lock_name=$(_gate_lock_name "$svc" "$layer") || return 1
    NODA_LOCK_NAME="$lock_name"
    export NODA_LOCK_NAME
    # 幂等：本构建已在 Gate 持有同名锁（registry 登记）则直接通过——
    # Deploy Prod 重取是「审批窗口释放后」的路径，fast/static 无审批路径
    # 锁仍在手，重取会 mkdir 撞自己（mkdir 锁无属主语义，#6 自锁 15min 实证）
    if [ -f "${NODA_LOCK_REGISTRY:-}" ] && grep -Fxq "$lock_name" "$NODA_LOCK_REGISTRY" 2>/dev/null; then
        log_info "队列门禁 [$svc/$layer]：本构建已持有锁，跳过重取"
        return 0
    fi
    log_info "队列门禁 [$svc/$layer]：同产品同层互斥——同层发布进行中时本构建在此等待（最长 ${GATE_WAIT_SECONDS:-900}s）..."
    local gate_rc=0
    acquire_deploy_lock "${GATE_WAIT_SECONDS:-900}" "$lock_name" || gate_rc=$?
    if [ "$gate_rc" -eq 2 ]; then
        # newest-wins 让位（等待钩子发现被同层更新班超越）——非故障，语义分流
        log_warn "队列门禁 [$svc/$layer]：本班被同层更新班次超越，让位中止（newest-wins）"
        return 2
    fi
    if [ "$gate_rc" -ne 0 ]; then
        log_error "同产品同层 $svc/$layer 的发布等待超时（${GATE_WAIT_SECONDS:-900}s 未获得锁）——本构建终止，请稍后重试"
        return 1
    fi
    log_success "队列门禁通过 [$svc/$layer]"
}

# pipeline_release_build_lock - 审批前主动释放队列门禁锁（Deploy 前重取）
# 锁名按层拆分后与 pipeline_queue_gate 同规则计算（$2 缺省 all 向后兼容）
pipeline_release_build_lock()
{
    local svc="$1"
    local layer="${2:-all}"
    local lock_name
    lock_name=$(_gate_lock_name "$svc" "$layer") || return 1
    release_deploy_lock "$lock_name"
    log_info "队列门禁锁已释放 [$lock_name]（审批窗口不再阻塞同产品同层后续发布）"
}

# pipeline_release_static_publish_lock - 审批前主动释放静态全局锁（Deploy 前重取）
# 背景：stg 发布经 pipeline_publish_static_site 取 static-publish，post always 才
# 释放——静态班的整个 Human Approval 窗口（最长 6h）都占着全局静态锁，其他产品
# 静态发布全被堵（batch #9 实证挂起子班占锁 30min 过期）；更糟的是同产品 api 班
# （fast 持 build-${product}）等 static-publish、本班审批后 Deploy Prod 重取
# build-${product}，构成 ABBA 死锁（#751/#752 实证：互等 900s 超时连杀两班）。
# 审批前释放 + Deploy 前经包装层重取后，static 与 api 两流取锁顺序恢复全局一致
# （build-$product → static-publish），死锁环不复存在。
pipeline_release_static_publish_lock()
{
    release_deploy_lock "static-publish"
    log_info "静态全局锁已释放（审批窗口不再阻塞其他静态发布，Deploy 前重取）"
}

# daemon_write_probe - Docker daemon 写路径探针（#42，2026-12-16/17 判例）
# 背景：Docker Desktop 的 containerd meta.db 一度只读拒写——docker info（只读
# 探活）仍通过，容器 create/rm 全断；班次 Build/Test/门禁/archiveArtifacts 全
# 走完才死，浪费 ~40min。preflight 的 docker info 只证明「活着」，本探针在昂
# 贵构建开始前用一次性容器（docker create + docker rm，不启动）证明「可写」。
# 镜像取本机已有镜像（候选逐个 image inspect，用 DAEMON_PROBE_IMAGES 覆盖候选
# 列表）；候选全缺失时 fail-open 跳过——门禁自身的故障不该拦住发版（对齐
# pipeline_host_disk_gate 口径）。create 失败按报错形态分类给出指引并快速失败：
# 只读/存储锁死 → 「Docker Desktop daemon 只读/需重启」；daemon 不可达 → 检查
# Docker Desktop；其余 → 疑似临时故障（原始报错全文透传供诊断）。
# create 成功即写路径已验证；随后 rm 失败仅 log_warn 不阻断（遗留一次性容器由
# 收尾 container prune 链兜底）。
daemon_write_probe()
{
    local probe_img="" img
    # shellcheck disable=SC2086  # 候选列表本就按空白分词
    for img in ${DAEMON_PROBE_IMAGES:-postgres:17.9 justincormack/nsenter1:latest busybox}; do
        if docker image inspect "$img" >/dev/null 2>&1; then
            probe_img="$img"
            break
        fi
    done
    if [ -z "$probe_img" ]; then
        log_warn "daemon 写路径探针：候选镜像都不在本机（${DAEMON_PROBE_IMAGES:-postgres:17.9 justincormack/nsenter1:latest busybox}），跳过探针（fail-open）；可用 DAEMON_PROBE_IMAGES 指定本机已有镜像"
        return 0
    fi
    local probe_name="daemon-write-probe-${BUILD_NUMBER:-0}-$$"
    local create_err
    if ! create_err=$(docker create --name "$probe_name" --label "noda.daemon-probe=1" "$probe_img" 2>&1); then
        case "$create_err" in
            *[Rr]ead-only*|*[Rr]eadonly*|*"database is locked"*)
                log_error "Docker daemon 写路径不可用（只读/存储锁死形态）：Docker Desktop daemon 只读/需重启 Docker Desktop 后重发（#42 判例：meta.db 拒写时容器 create/rm 全断，硬跑只浪费班次）。原始报错: ${create_err}"
                ;;
            *"Cannot connect to the Docker daemon"*|*"Is the docker daemon running"*|*"daemon is not running"*)
                log_error "Docker daemon 不可达（写路径探针 create 失败）：确认 Docker Desktop 在运行后重发。原始报错: ${create_err}"
                ;;
            *)
                log_error "daemon 写路径探针失败（非只读形态，疑似临时故障）：可重发一次，仍失败再人工排查。原始报错: ${create_err}"
                ;;
        esac
        return 1
    fi
    if ! docker rm -f "$probe_name" >/dev/null 2>&1; then
        log_warn "daemon 写路径探针：create 已通过（写路径可用）但 rm 失败；遗留一次性容器 ${probe_name} 由收尾 container prune 兜底"
    fi
    log_success "daemon 写路径探针通过（create+rm 验证 ${probe_img}）"
    return 0
}

# pipeline_host_disk_gate - 宿主盘余量门禁（noda-infra#32，2026-12-13 #1786 判例）
# 背景：静态班次的构建峰值必须同时容纳 .next 与 out/——导出期间两份并存，措施 C
# （导出后回收 .next/server）管不到这一段。nearby 实测：.next 14G；out/ 在导出途中
# 先涨到约 14G，构建收尾时才缩回约 5G；swap 另涨 3-4G。一个 nearby/static 班次在
# 构建期间实际消耗约 33G（#1788：36G 起步，最低跌到 3G）。
# #1786 以 30G 起步，导出末尾 ENOSPC：可用归零、班次卡死、盘上其它服务一起遭殃。
# 行为：写任何产物之前判定，余量不足立即失败并说明原因。不等待——盘面不会自愈，
# 等下去只是白占执行器。阈值可用环境变量覆盖；读不到余量时放行（门禁自身的故障
# 不该拦住发版）。
# 判据：#1785 以 37G 起步成功；#1786 以 30G 起步差约 2G 失败；#1788 以 36G 起步成功
# 但最低只剩 3G（低于守卫 8G 的告急线）。36G 只够「刚好不崩」——一个泳道同时装
# 依赖（约 3G）就会重演 #1786，所以 nearby 静态取 40G（实测消耗 33G + 7G 余量）。
# 首次真实触发：#1787 以 31G 被拦，12 秒内失败并释放锁（2026-12-13 20:15）。
# 其余情形（别的产品的静态班、api 班）没有实测数据：api 构建产物落在 Docker 的
# 固定磁盘文件里，对宿主可用空间占用很小。只设一个略高于守卫告急线（8G）的保底
# 值 12G，不凭猜测拦发版；有实测数据后再分别收紧。
pipeline_host_disk_gate()   # $1=产品 $2=层（缺省取 LAYER，再缺省 all）
{
    local product="$1" layer="${2:-${LAYER:-all}}" need avail
    if [ "$product" = "nearby" ] && [ "$layer" != "api" ]; then
        need="${HOST_DISK_MIN_FREE_GB_STATIC:-40}"
    else
        need="${HOST_DISK_MIN_FREE_GB_DEFAULT:-12}"
    fi
    avail=$(df -g /System/Volumes/Data 2>/dev/null | awk 'NR==2{print $4}')
    case "$avail" in
        ''|*[!0-9]*)
            log_warn "宿主盘门禁：读不到可用空间（df 输出异常），放行"
            return 0
            ;;
    esac
    if [ "$avail" -lt "$need" ]; then
        log_error "宿主盘余量不足：可用 ${avail}G < 本次构建所需的 ${need}G（${product}/${layer}）"
        log_error "nearby 静态班次构建期间实际消耗约 33G（.next 14G 与导出途中的 out/ 并存，swap 另涨 3-4G）；余量不够硬跑只会把盘写满（#1786 判例）。"
        log_error "处理：重启 Mac 回收 swap（通常能拿回 20G 以上），或清理后重发；阈值可用环境变量 HOST_DISK_MIN_FREE_GB_STATIC 覆盖。"
        return 1
    fi
    log_success "宿主盘门禁通过（可用 ${avail}G ≥ ${need}G，${product}/${layer}）"
}

# pipeline_resource_gate - 发版前置资源门禁（2026-10-07）
# 背景：#661 实证单机资源枯竭时管线照跑=建容器停滞 191s+轮转 4-6 倍波动；且
# 6h 审批窗口内资源状态漂移（Build 时健康 ≠ Deploy 时健康）。锁解决「管线互抢」，
# 本门禁解决「机器本身枯竭时照跑」。检查 r4s 单机瓶颈五项：weed 健康、weed 内存
# <85%（GC 贴线抖动判据，180e84e 实测 93.8% 时 5 倍劣化）、MemAvailable ≥
# RESOURCE_GATE_MIN_FREE_MB（默认 500MB）、1min 负载 <8（6 核机轮转+上传峰值 7.8）、
# 无残留 tmp-s3-relay 中继（上一班发布未清场）。weed 两条仅在 s3 后端生效
# （#8 退役：fs 后端时 weed 已停机，健康/内存不再构成阻断）。swap 仅告警不阻断（慢性债由
# swap-debt-guard 周清，阻断会让守卫窗口期所有发版失效）。探针为 r4s 宿主机脚本
# pipeline-resource-probe.sh（存档 deploy/），fail-open：探针缺失/不可达仅告警
# 放行（对齐 pipeline_check_freshness 的 ls-remote fail-open 语义）——门禁阻断
# 依赖探针存活，探针自身故障不该瘫痪发版。
# 行为：不满足 30s 轮询，RESOURCE_GATE_WAIT_SECONDS（默认 900s，与队列门禁同级）
# 内自愈即放行；超时构建失败（fast 失败省掉无谓构建与传输）。
pipeline_resource_gate()
{
    local wait_total="${RESOURCE_GATE_WAIT_SECONDS:-900}"
    local min_free_mb="${RESOURCE_GATE_MIN_FREE_MB:-500}"
    local elapsed=0 reason first="true"
    while [ "$elapsed" -lt "$wait_total" ]; do
        reason=$(_resource_gate_check "$min_free_mb")
        if [ -z "$reason" ]; then
            if [ "$elapsed" -gt 0 ]; then
                log_success "资源门禁通过（等待 ${elapsed}s 后资源自愈）"
            else
                log_success "资源门禁通过（r4s：可用内存/weed（s3 后端时）/负载/中继清理 全部就绪）"
            fi
            return 0
        fi
        if [ "$first" = "true" ]; then
            log_info "资源门禁：${reason}——每 30s 复查（最长等待 ${wait_total}s，超时本班不跑）..."
            first="false"
        fi
        sleep 30
        elapsed=$((elapsed + 30))
    done
    log_error "资源门禁超时（${wait_total}s）：${reason}——本班发布不跑。稍后重发，或人工排查：ssh r4s 后 free -m / docker stats seaweedfs / docker ps | grep tmp-s3-relay"
    return 1
}

_resource_gate_check()
{
    local min_free_mb="$1" out reason=""
    out=$(remote_exec "/mnt/mmc1-4/System/Scripts/pipeline-resource-probe.sh" 60 2>/dev/null) || out=""
    if [ -z "$out" ]; then
        # 本函数经命令替换调用（reason=$(...)），log 必须走 stderr——stdout 会被
        # 捕获进 reason 污染判定（healthy 场景被 swap 告警文本误判失败的实证）
        log_warn "资源探针不可达/缺失（r4s:/mnt/mmc1-4/System/Scripts/pipeline-resource-probe.sh）——fail-open 放行" >&2
        return 0
    fi
    local mem_avail_mb weed_memperc weed_health relays load1 swapfree_pct
    mem_avail_mb=$(echo "$out" | sed -n 's/^mem_avail_mb=//p')
    weed_memperc=$(echo "$out" | sed -n 's/^weed_memperc=//p')
    weed_health=$(echo "$out" | sed -n 's/^weed_health=//p')
    relays=$(echo "$out" | sed -n 's/^relays=//p')
    load1=$(echo "$out" | sed -n 's/^load1=//p')
    swapfree_pct=$(echo "$out" | sed -n 's/^swapfree_pct=//p')
    # #8 退役（2026-11-02）：prod 静态后端=fs 时 weed 不在发布链上（已停机），
    # 其健康/内存条件跳过——stop 后 unhealthy 不再构成阻断；s3 回退
    # （删除 .backend-fs 标记）时恢复原判定。每轮复查多一次 ssh 探测，可忽略。
    local skip_weed="false"
    [ "$(prod_static_backend)" = "fs" ] && skip_weed="true"
    if [ "$skip_weed" = "true" ]; then
        weed_health="healthy"   # fs 模式：置位绕过下方两条 weed 判定
        weed_memperc=""
    fi
    if [ "${weed_health:-unknown}" != "healthy" ]; then
        reason="seaweedfs 健康状态=${weed_health:-unknown}（非 healthy，发布必失败/极慢）"
    elif echo "$weed_memperc" | grep -q '^[0-9.]*$' && awk -v v="$weed_memperc" 'BEGIN{exit !(v>=85)}'; then
        reason="seaweedfs 内存 ${weed_memperc}%（≥85% GC 贴线抖动区——多半有上一班重 IO 在跑）"
    elif echo "$mem_avail_mb" | grep -q '^[0-9]*$' && [ "$mem_avail_mb" -lt "$min_free_mb" ]; then
        reason="可用内存 ${mem_avail_mb}MB < ${min_free_mb}MB"
    elif echo "$relays" | grep -q '^[0-9]*$' && [ "${relays:-0}" -gt 0 ]; then
        reason="存在 ${relays} 个 tmp-s3-relay 残留中继（上一班发布未清场）"
    elif echo "$load1" | grep -q '^[0-9]*$' && [ "${load1:-0}" -ge 8 ]; then
        reason="1min 负载 ${load1} ≥ 8（6 核机，其他重活在跑）"
    fi
    # swap 慢性债：仅告警（swap-debt-guard 周清负责），不构成阻断理由；走 stderr
    # 防命令替换捕获污染 reason
    if echo "$swapfree_pct" | grep -q '^[0-9]*$' && [ "${swapfree_pct:-100}" -lt 10 ]; then
        log_warn "swap 债未清（SwapFree ${swapfree_pct}% <10%）——性能将劣化；swap-debt-guard 周日 05:30 自动清偿或人工 restart immich_server" >&2
    fi
    printf '%s' "$reason"
}

pipeline_deploy_preprod()
{
    if ! acquire_deploy_lock 3600 apps-preprod; then
        log_error "preprod 部署锁获取失败（apps-preprod），中止"
        return 1
    fi
    local rc=0
    pipeline_deploy_preprod_inner "$@" || rc=1
    release_deploy_lock apps-preprod
    return $rc
}

# pipeline_check_freshness - 回退守卫：本班构建提交落后 origin/main 时拒绝部署。
# 并行发版的真实事故形态（2026-10-03 #517/#518 撞车等四起）：apps-prod 锁保证
# 「容器切换」串行，但不保证「后切的一班构建于更旧的 main」——各班 checkout
# 时机不同，后写者会用旧镜像覆盖新版本。部署前 ls-remote 核对，HEAD 前移即
# 放弃本班（线上保持新版本，重新触发即得最新构建）。ls-remote 失败跳过核对
# （fail-open 可观测）；凭据由 Jenkinsfile Deploy Prod 注入 GIT_SSH_COMMAND。
pipeline_check_freshness()
{
    local git_sha="$1"
    local repo_dir="${WORKSPACE:-}/noda-apps"
    local head_sha
    head_sha=$(git -C "$repo_dir" ls-remote origin -h refs/heads/main 2>/dev/null | awk '{print $1}')
    if [ -z "$head_sha" ]; then
        log_warn "新鲜度核对跳过：无法读取 origin/main HEAD（git ls-remote 失败）"
        return 0
    fi
    if [ "$git_sha" != "${head_sha:0:${#git_sha}}" ]; then
        log_error "新鲜度门禁拦截：本班构建 ${git_sha:0:7}，origin/main 已前移至 ${head_sha:0:7}——继续部署=旧镜像覆盖新版本（回退）。本班放弃部署（线上不受影响），直接重新触发发版即可拿到新 HEAD（无需其他操作）。"
        return 1
    fi
    log_info "新鲜度核对通过：本班 ${git_sha:0:7} == origin/main HEAD"
    return 0
}

pipeline_deploy_prod()
{
    if ! acquire_deploy_lock 3600 apps-prod; then
        log_error "prod 部署锁获取失败（apps-prod），中止"
        return 1
    fi
    # 跨层互斥（2026-10-07 #661 诊断）：纯 API 班次加持 static-publish——静态与
    # API 两线并行时 r4s 单机资源互抢（weed/docker daemon/swap），实证 191s 建容器
    # 停滞 + 轮转吞吐 4-6 倍波动。仅 LAYER=api 取：LAYER=all 的内层静态段自取自放，
    # 此处再取会嵌套双重释放（release_deploy_lock 是无条件 rm，会拆他人锁）。
    # 锁序全局一致 apps-prod → static-publish，无死锁环；等待对 stage 可见。
    local _xl="false"
    if [ "${LAYER_FILTER:-}" = "api" ]; then
        if acquire_deploy_lock 3600 static-publish; then
            _xl="true"
        else
            log_error "static-publish 锁等待超时（3600s）——有静态发布长时间进行中，本班 API 部署中止"
            release_deploy_lock apps-prod
            return 1
        fi
    fi
    local rc=0
    if ! pipeline_check_freshness "$1"; then
        release_deploy_lock apps-prod
        if [ "$_xl" = "true" ]; then release_deploy_lock static-publish; fi
        return 1
    fi
    pipeline_deploy_prod_inner "$@" || rc=1
    release_deploy_lock apps-prod
    if [ "$_xl" = "true" ]; then release_deploy_lock static-publish; fi
    return $rc
}

# ============================================
# Source guard — 仅允许 source 加载，禁止直接执行
# ============================================
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "pipeline-stages.sh 是函数库，不支持直接执行"
    echo "请通过 Jenkinsfile 调用"
    exit 1
fi
