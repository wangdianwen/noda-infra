#!/bin/bash
# ============================================
# 综合清理共享库
# ============================================
# 提供 Docker / Node.js / Jenkins 部署后清理函数
# 依赖：log.sh
# 安全：所有函数均为幂等操作，失败不传播
# ============================================

# Source Guard
if [[ -n "${_NODA_CLEANUP_LOADED:-}" ]]; then
    return 0
fi
_NODA_CLEANUP_LOADED=1

# ============================================
# 保留策略（可通过环境变量覆盖）
# ============================================
BUILD_CACHE_RETENTION_HOURS="${BUILD_CACHE_RETENTION_HOURS:-all}"
CONTAINER_RETENTION_HOURS="${CONTAINER_RETENTION_HOURS:-24}"
BACKUP_RETENTION_DAYS="${BACKUP_RETENTION_DAYS:-30}"
# Mac 磁盘水位告警阈值（G）；低于此值在构建日志大声告警
DISK_WATERMARK_GB="${DISK_WATERMARK_GB:-30}"

# -------------------------------------------
# Docker Build Cache 清理 (DOCK-01)
# -------------------------------------------
# 参数:
#   $1: 保留小时数，或 all=全清（默认 BUILD_CACHE_RETENTION_HOURS，即 all）
# 返回：无（清理超过保留期的 build cache）
# 2026-10-06 起 default=all：Mac 盘 228G 曾被 Docker.raw 无限增长逼满
# （buildx prune 按 24h 保留，构建频繁时缓存净增不减），除非显式设回小时数
cleanup_docker_build_cache()
{
    local retention_hours="${1:-$BUILD_CACHE_RETENTION_HOURS}"

    # 检查 Docker 是否可用
    if ! command -v docker >/dev/null 2>&1; then
        log_info "Docker 不可用，跳过 build cache 清理"
        return 0
    fi

    local before_size
    before_size=$(docker buildx du 2>/dev/null | tail -1 | awk '{print $3 $4}' || echo "unknown")

    if [ "${retention_hours}" = "all" ]; then
        log_info "清理 Docker build cache（全清模式，当前 ${before_size}）..."
        docker buildx prune -af 2>/dev/null || true
    else
        log_info "清理 Docker build cache（保留 ${retention_hours} 小时内，当前 ${before_size}）..."
        docker buildx prune -f --filter "until=${retention_hours}h" 2>/dev/null || true
    fi

    log_success "Docker build cache 清理完成"
}

# -------------------------------------------
# 主机侧 Docker 磁盘回收（2026-10-06 规范：每次发布后必跑）
# -------------------------------------------
# buildx/image prune 只清 daemon 记账；Mac 上 Docker.raw 是稀疏文件，
# 不 fstrim 虚拟机内 /var/lib/docker 宿主机空间不会回来（实测 prune 后
# 仍占 29G，fstrim 后 22G）。
# 并发安全：mkdir 原子锁串行化 + 检测到活跃 docker build 则本轮跳过
# （管线允许并发构建，不能打断他人 Build stage）。
# 跳过开关：SKIP_DOCKER_HOST_HYGIENE=1
docker_host_hygiene()
{
    command -v docker >/dev/null 2>&1 || return 0
    if ! docker info >/dev/null 2>&1; then
        log_info "Docker daemon 不可用，跳过主机磁盘回收"
        return 0
    fi

    local lockdir="/tmp/noda-docker-hygiene.lock"
    if ! mkdir "$lockdir" 2>/dev/null; then
        # 锁超过 30 分钟视为上次异常残留，抢断
        if [ -n "$(find "$lockdir" -maxdepth 0 -mmin +30 2>/dev/null)" ]; then
            rm -rf "$lockdir"
            mkdir "$lockdir" 2>/dev/null || { log_warn "docker_host_hygiene: 抢锁失败，本轮跳过"; return 0; }
        else
            log_info "另一清理正在进行（锁被占），本轮跳过主机磁盘回收"
            return 0
        fi
    fi

    # 有并发构建在跑就绝不动缓存/镜像（防止打断其 docker build）
    if pgrep -f "docker build" >/dev/null 2>&1 || pgrep -f "docker.*buildx" >/dev/null 2>&1; then
        log_warn "检测到进行中的 docker build，本轮跳过缓存清理（保护并发构建）"
        rm -rf "$lockdir"
        return 0
    fi

    echo "🧹 Docker build cache 全清..."
    docker builder prune -af >/dev/null 2>&1 || true

    echo "🧹 fstrim 回收宿主机空间（Docker.raw 稀疏收缩）..."
    docker run --rm --privileged --pid=host justincormack/nsenter1 /sbin/fstrim -v /var/lib/docker >/dev/null 2>&1 \
        || log_warn "fstrim 未成功（nsenter1 镜像拉取失败?），宿主机空间本轮未回收"

    echo "🧹 清理未使用镜像（运行中容器的镜像不受影响；宽限期保护在途镜像）..."
    # #39 兄弟路径收口（2026-12-15 #1827/#1828 双 FAILURE 判例）：A 构建失败
    # 触发本清理时，B 构建刚 buildx --load 的镜像尚未被任何容器引用——
    # 无年龄保护的 prune -af 会把在途镜像杀掉，B 的 preprod compose up 阶段
    # 本地无镜像、远端 pull access denied 即败（镜像 tag=commit，不存在远端）。
    # 与 image-cleanup.sh 的 IMAGE_RETENTION_GRACE_MIN 同源：30 分钟内创建的
    # 镜像一律保留（build→compose 拉取全程 ≤25 分钟），期外照常回收。
    docker image prune -af --filter "until=${IMAGE_RETENTION_GRACE_MIN:-30}m" >/dev/null 2>&1 || true

    rm -rf "$lockdir"

    local avail_gb
    avail_gb=$(df -g /System/Volumes/Data 2>/dev/null | awk 'NR==2{print $4}')
    if [ -n "$avail_gb" ] && [ "$avail_gb" -lt "$DISK_WATERMARK_GB" ]; then
        log_warn "⚠️ Mac 磁盘仅剩 ${avail_gb}G（水位 ${DISK_WATERMARK_GB}G）——需人工清理（node_modules/worktree/Caches，勿动 Docker 卷）"
    else
        log_info "Mac 磁盘剩余 ${avail_gb:-?}G"
    fi
}

# -------------------------------------------
# Dangling Images 清理
# -------------------------------------------
# 参数：无
# 返回：无（清理无标签的 dangling images）
cleanup_dangling_images()
{
    # 检查 Docker 是否可用
    if ! command -v docker >/dev/null 2>&1; then
        log_info "Docker 不可用，跳过 dangling images 清理"
        return 0
    fi

    log_info "检查 dangling images..."

    local count
    count=$(docker images -f "dangling=true" -q 2>/dev/null | grep -c . || true)

    if [ "$count" -gt 0 ]; then
        docker image prune -f 2>/dev/null || true
        log_success "Dangling images 清理完成: ${count} 个"
    else
        log_info "无需清理 dangling images"
    fi
}

# -------------------------------------------
# 已停止容器清理 (DOCK-02)
# -------------------------------------------
# 参数:
#   $1: 保留小时数（默认 CONTAINER_RETENTION_HOURS，即 24）
# 返回：无（清理超过保留期的已停止容器）
cleanup_stopped_containers()
{
    local retention_hours="${1:-$CONTAINER_RETENTION_HOURS}"

    # 检查 Docker 是否可用
    if ! command -v docker >/dev/null 2>&1; then
        log_info "Docker 不可用，跳过已停止容器清理"
        return 0
    fi

    log_info "清理超过 ${retention_hours} 小时的已停止容器..."

    # label!= 排除镜像 pin 容器（issue #41，2026-12-15）：buildx_load_verified 用
    # 停泊容器 img-pin-* 钉住镜像引用防 Docker Desktop GC 清除；若被本 prune 误删
    # （pin 活过 24h 时命中 until 过滤），镜像重新失去引用，防线失效。until 年龄
    # 过滤本已不覆盖短命 pin，标签排除是显式双保险（与 docker_host_hygiene 共存
    # 性核实项，见 pipeline-stages.sh 镜像 pin 防线注释）。
    docker container prune -f --filter "until=${retention_hours}h" --filter "label!=noda.img-pin=1" 2>/dev/null || true

    log_success "已停止容器清理完成"
}

# -------------------------------------------
# 未使用网络清理
# -------------------------------------------
# 参数：无
# 返回：无（清理未使用的匿名/自定义网络）
# 安全：不删除 external 网络（noda-network 安全）
cleanup_unused_networks()
{
    log_info "清理未使用的 Docker 网络..."

    docker network prune -f 2>/dev/null || true

    log_success "未使用网络清理完成"
}

# -------------------------------------------
# 匿名卷清理 (DOCK-03)
# -------------------------------------------
# 参数：无
# 返回：无（只清理匿名卷，保护命名卷如 postgres_data）
# 安全红线：绝对不加 --all 标志
cleanup_anonymous_volumes()
{
    log_info "清理匿名卷（安全：不删除命名卷，如 postgres_data）..."

    # 注意：不加 --all，只清理匿名卷
    # postgres_data 是命名卷，不会被删除
    docker volume prune -f 2>/dev/null || true

    log_success "匿名卷清理完成"
}

# -------------------------------------------
# node_modules 清理 (CACHE-01)
# -------------------------------------------
# 参数:
#   $1: workspace 路径（必须提供，为空则跳过）
# 返回：无（删除 $workspace/noda-apps/node_modules）
cleanup_node_modules()
{
    local workspace="$1"

    if [ -z "$workspace" ]; then
        return 0
    fi

    local target="$workspace/noda-apps/node_modules"
    if [ -d "$target" ]; then
        local size
        size=$(du -sh "$target" 2>/dev/null | awk '{print $1}' || echo "unknown")
        log_info "清理 node_modules (${size})..."
        rm -rf "$target"
        log_success "node_modules 清理完成"
    else
        log_info "无 node_modules 需要清理"
    fi
}

# -------------------------------------------
# 构建产物清理（2026-10-27）
# -------------------------------------------
# 参数:
#   $1: workspace 路径（为空则跳过）
# 返回：无（删除 $workspace/noda-apps 内 out/.next/.turbo/.swc/dist 及 playwright 残留）
# 背景：4 槽位 workspace 轮换但构建产物从不清理，各产品的静态导出与编译
# 缓存逐班累积（dev 实测 nearby 单产品即 out 2.0G + .next 1.7G），两天即可
# 堆满 ~56G（4×14G）撑爆 Mac 数据盘。与 SKIP_NODE_MODULES_CLEANUP=1
# （node_modules 常驻换安装速度，2026-10-01 决策）正交：本函数只删构建期
# 可再生产物，不动 node_modules 与源码；产物在 post 阶段前已上传桶/镜像。
cleanup_build_outputs()
{
    local workspace="$1"

    if [ -z "$workspace" ]; then
        return 0
    fi

    local apps_dir="$workspace/noda-apps"
    if [ ! -d "$apps_dir" ]; then
        log_info "无 noda-apps 检出，跳过构建产物清理"
        return 0
    fi

    local before after
    before=$(du -sh "$apps_dir" 2>/dev/null | awk '{print $1}')
    find "$apps_dir" -type d \( -name out -o -name .next -o -name .turbo -o -name .swc -o -name dist \) -prune -exec rm -rf {} + 2>/dev/null || true
    find "$apps_dir" -type d \( -name test-results -o -name playwright-report \
        -o -name gui-test-screenshots \) -prune -exec rm -rf {} + 2>/dev/null || true
    after=$(du -sh "$apps_dir" 2>/dev/null | awk '{print $1}')
    log_success "构建产物清理完成 (${before:-?} → ${after:-?})"
}

# -------------------------------------------
# Jenkins 临时文件清理 (FILE-02)
# -------------------------------------------
# 参数:
#   $1: workspace 路径（默认 $WORKSPACE）
# 返回：无（删除 deploy-failure-*.log 和 *.tmp 文件）
cleanup_jenkins_temp_files()
{
    local workspace="${1:-$WORKSPACE}"

    if [ -z "$workspace" ]; then
        return 0
    fi

    log_info "清理临时文件..."

    rm -f "$workspace/deploy-failure-container.log" 2>/dev/null || true
    rm -f "$workspace/deploy-failure-nginx.log" 2>/dev/null || true
    rm -f "$workspace/deploy-failure-infra.log" 2>/dev/null || true
    find "$workspace" -name "*.tmp" -type f -delete 2>/dev/null || true

    # 构建级 Doppler 密钥缓存（secrets.sh load_secrets 写入，600 权限）：
    # 构建正常走到这里即删；被 ABORT 的构建由下次写入时的 >1h 孤儿清扫兜底
    if [ -n "${JOB_NAME:-}" ] && [ -n "${BUILD_NUMBER:-}" ]; then
        rm -f "${TMPDIR:-/tmp}/noda-secrets-${JOB_NAME//\//_}-${BUILD_NUMBER}"-*.env 2>/dev/null || true
    fi

    # Jenkins 轮换工作区的孤儿副本（@tmp / @2）：并发构建撞同一槽位时产生，
    # 实测单个可到 3.2G。只清 48h 未动的（活跃/近期构建绝不受影响）。
    if [ -n "${JOB_NAME:-}" ] && [ -d "${HOME}/.jenkins/${JOB_NAME}" ]; then
        find "${HOME}/.jenkins/${JOB_NAME}" -maxdepth 1 -type d \( -name '*@tmp' -o -name '*@2' \) -mtime +1 -exec rm -rf {} + 2>/dev/null || true
    fi

    log_info "临时文件清理完成"
}

# -------------------------------------------
# infra-pipeline 旧备份清理 (FILE-01)
# -------------------------------------------
# 参数:
#   $1: 服务名（必须提供）
#   $2: 保留天数（默认 BACKUP_RETENTION_DAYS，即 30）
# 返回：无（删除超过保留期的 .sql.gz 备份文件）
cleanup_old_infra_backups()
{
    local service="$1"
    local retention_days="${2:-$BACKUP_RETENTION_DAYS}"
    local backup_dir="${BACKUP_HOST_DIR:-$PROJECT_ROOT/docker/volumes/backup}/infra-pipeline/${service}"

    if [ ! -d "$backup_dir" ]; then
        return 0
    fi

    log_info "清理 ${service} 旧备份（保留 ${retention_days} 天）..."

    local deleted=0
    deleted=$(find "$backup_dir" -name "*.sql.gz" -type f -mtime +"${retention_days}" -delete -print 2>/dev/null | wc -l | tr -d ' ')

    log_success "备份清理完成: ${service}，删除 ${deleted} 个超过 ${retention_days} 天的备份"
}

# -------------------------------------------
# 磁盘快照 (DOCK-04)
# -------------------------------------------
# 参数:
#   $1: 标签（如 "部署前" / "清理后"）
# 返回：无（输出磁盘用量到日志）
disk_snapshot()
{
    local label="${1:-快照}"

    echo ""
    echo "=== 磁盘快照: ${label} ==="
    echo "宿主机: $(df -h / | awk 'NR==2{print $5 " 已用 (" $3 "/" $2 ")"}')"

    # Docker 磁盘概览（静默失败：Docker daemon 可能不可用）
    docker system df 2>/dev/null | head -5 || echo "Docker: 不可用"

    echo ""
}

# -------------------------------------------
# 应用 Pipeline 专用 wrapper
# -------------------------------------------
# cleanup_after_deploy() - 应用部署后全面清理
# 参数:
#   $1: workspace 路径（默认 $WORKSPACE）
# 环境变量跳过控制:
#   SKIP_BUILD_CACHE_CLEANUP     - 跳过 build cache 清理
#   SKIP_DOCKER_HOST_HYGIENE     - 跳过主机侧磁盘回收（fstrim/未用镜像/水位告警）
#   SKIP_CONTAINER_CLEANUP       - 跳过容器清理
#   SKIP_NETWORK_CLEANUP         - 跳过网络清理
#   SKIP_VOLUME_CLEANUP          - 跳过卷清理
#   SKIP_NODE_MODULES_CLEANUP    - 跳过 node_modules 清理
#   SKIP_TEMP_FILES_CLEANUP      - 跳过临时文件清理
#   SKIP_BUILD_OUTPUTS_CLEANUP   - 跳过构建产物清理（out/.next/.turbo/.swc/dist）
cleanup_after_deploy()
{
    local workspace="${1:-$WORKSPACE}"

    log_info "=== 开始部署后清理 ==="

    if [[ -z "${SKIP_BUILD_CACHE_CLEANUP:-}" ]]; then
        cleanup_docker_build_cache "$BUILD_CACHE_RETENTION_HOURS"
        # 主机侧回收：prune 不缩 Docker.raw，必须 fstrim（2026-10-06 规范）
        if [[ -z "${SKIP_DOCKER_HOST_HYGIENE:-}" ]]; then
            docker_host_hygiene
        fi
    fi

    if [[ -z "${SKIP_CONTAINER_CLEANUP:-}" ]]; then
        cleanup_stopped_containers "$CONTAINER_RETENTION_HOURS"
    fi

    if [[ -z "${SKIP_NETWORK_CLEANUP:-}" ]]; then
        cleanup_unused_networks
    fi

    if [[ -z "${SKIP_VOLUME_CLEANUP:-}" ]]; then
        cleanup_anonymous_volumes
    fi

    if [[ -z "${SKIP_NODE_MODULES_CLEANUP:-}" ]]; then
        cleanup_node_modules "$workspace"
    fi

    if [[ -z "${SKIP_TEMP_FILES_CLEANUP:-}" ]]; then
        cleanup_jenkins_temp_files "$workspace"
    fi

    if [[ -z "${SKIP_BUILD_OUTPUTS_CLEANUP:-}" ]]; then
        cleanup_build_outputs "$workspace"
    fi

    # 磁盘快照不可跳过
    disk_snapshot "清理后"

    log_success "=== 部署后清理完成 ==="
}

# -------------------------------------------
# 基础设施 Pipeline 专用 wrapper
# -------------------------------------------
# cleanup_after_infra_deploy() - 基础设施部署后清理
# 参数:
#   $1: 服务名（必须提供）
#   $2: workspace 路径（默认 $WORKSPACE）
cleanup_after_infra_deploy()
{
    local service="$1"
    local workspace="${2:-$WORKSPACE}"

    log_info "=== 开始基础设施部署后清理 (${service}) ==="

    # Build cache 清理：仅 noda-ops 使用 docker build
    if [ "$service" = "noda-ops" ]; then
        cleanup_docker_build_cache "$BUILD_CACHE_RETENTION_HOURS"
    fi

    # 旧备份清理
    cleanup_old_infra_backups "$service" "$BACKUP_RETENTION_DAYS"

    # Dangling images 补充清理
    cleanup_dangling_images

    # 已停止容器清理
    cleanup_stopped_containers "$CONTAINER_RETENTION_HOURS"

    # 未使用网络清理
    cleanup_unused_networks

    # 匿名卷清理
    cleanup_anonymous_volumes

    # 临时文件清理
    cleanup_jenkins_temp_files "$workspace"

    # 磁盘快照不可跳过
    disk_snapshot "清理后"

    log_success "=== 基础设施部署后清理完成 (${service}) ==="
}

# -------------------------------------------
# Jenkins Workspace 清理 (JENK-02)
# -------------------------------------------
# 参数:
#   $1: Jenkins workspace 根路径（默认 /var/lib/jenkins/workspace）
# 返回：无（清理 @tmp 残留目录，释放磁盘空间）
cleanup_jenkins_workspace()
{
    local workspace_root="${1:-/var/lib/jenkins/workspace}"

    if [ ! -d "$workspace_root" ]; then
        log_info "Jenkins workspace 目录不存在: $workspace_root"
        return 0
    fi

    log_info "检查 Jenkins workspace: $workspace_root"

    local cleaned=0
    for dir in "$workspace_root"/*/; do
        [ -d "$dir" ] || continue
        local dirname
        dirname=$(basename "$dir")
        # 清理策略: 删除 @tmp 目录（Jenkins SCM checkout 临时目录残留）
        if [[ "$dirname" == *@tmp ]]; then
            local size
            size=$(du -sh "$dir" 2>/dev/null | awk '{print $1}' || echo "unknown")
            log_info "清理 @tmp 目录: $dirname ($size)"
            rm -rf "$dir" || true
            cleaned=$((cleaned + 1))
        fi
    done

    log_success "Jenkins workspace 清理完成: ${cleaned} 个临时目录已清理"
}

# -------------------------------------------
# pnpm Store 定期清理 (CACHE-02)
# -------------------------------------------
# 参数:
#   $1: 强制模式（"force" 忽略 7 天间隔检查，per D-06）
# 返回：无（移除未引用的 pnpm 包）
# 间隔：7 天（可通过 FORCE 参数强制执行）
cleanup_pnpm_store()
{
    local force_mode="${1:-}"
    local marker_file="${HOME}/.cache/noda-cleanup/pnpm-prune-marker"

    # 间隔检查：非强制模式下，距上次 prune 不足 7 天则跳过
    if [ "$force_mode" != "force" ]; then
        if [ -f "$marker_file" ]; then
            local last_epoch
            last_epoch=$(stat -f '%m' "$marker_file" 2>/dev/null || stat -c '%Y' "$marker_file" 2>/dev/null || echo "0")
            local now_epoch
            now_epoch=$(date +%s)
            local age_days=$(( (now_epoch - last_epoch) / 86400 ))
            if [ "$age_days" -lt 7 ]; then
                log_info "pnpm store prune 跳过（距上次仅 ${age_days} 天，需 >= 7 天）"
                return 0
            fi
        fi
    fi

    log_info "pnpm store prune（清理未引用包）..."

    local store_path
    store_path=$(pnpm store path 2>/dev/null || echo "unknown")
    if [ "$store_path" != "unknown" ]; then
        local before_size
        before_size=$(du -sh "$store_path" 2>/dev/null | awk '{print $1}' || echo "unknown")
        log_info "pnpm store 当前大小: ${before_size}"
    fi

    pnpm store prune 2>/dev/null || true

    # 更新标记文件时间戳
    mkdir -p "$(dirname "$marker_file")" 2>/dev/null || true
    touch "$marker_file" 2>/dev/null || true

    log_success "pnpm store prune 完成"
}

# -------------------------------------------
# npm Cache 定期清理 (CACHE-03)
# -------------------------------------------
# 参数：无
# 返回：无（清理 npm 缓存目录）
cleanup_npm_cache()
{
    log_info "npm cache clean --force..."

    local cache_path
    cache_path=$(npm config get cache 2>/dev/null || echo "unknown")
    if [ "$cache_path" != "unknown" ]; then
        local before_size
        before_size=$(du -sh "$cache_path" 2>/dev/null | awk '{print $1}' || echo "unknown")
        log_info "npm cache 当前大小: ${before_size}"
    fi

    npm cache clean --force 2>/dev/null || true

    log_success "npm cache 清理完成"
}

# -------------------------------------------
# Registry 定期维护 (CACHE-04)
# -------------------------------------------
# 保留策略（每仓库最新 2 版 + retired 仓库清空）+ blob GC（DELETE 只标记，
# 空间由 GC 回收；GC 需 registry 容器内执行）
# ⚠️ GC 前提：registry 镜像必须是 v3——v2 的 garbage-collect 不跟踪 OCI
# index→子 manifest 引用链，--delete-untagged 会把 buildx 推送的平台 manifest
# 判为孤儿删除，存量 tag 全部损坏（2026-09-13 实证并升级 registry:3）。
# 现已接入每次发布（pipeline_post_publish_cleanup），周 cron 兜底由各 pipeline post 阶段承担。
registry_maintenance()
{
    # image-cleanup.sh 提供 registry_retention（source guard 幂等）
    # shellcheck disable=SC1091
    source "$(dirname "${BASH_SOURCE[0]}")/image-cleanup.sh"
    registry_retention || true

    if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx noda-registry; then
        # GC 与 registry push 并发不安全（可能误删上传中的 blob）——registry-gc
        # 名锁串行多次 GC；GC vs push 的竞态窗口极小（GC 秒级），撞上时
        # transfer_image 失败可重试（transfer-first 模式不伤线上容器）。
        # 无 R4S_HOST（独立跑 registry 维护）时裸跑，与历史行为一致。
        local _gc_locked=0
        if [ -n "${R4S_HOST:-}" ]; then
            acquire_deploy_lock 300 "registry-gc" && _gc_locked=1 || true
        fi
        log_info "registry garbage-collect..."
        # v3 配置在 /etc/distribution/，v2 在 /etc/docker/registry/——双路径兼容
        docker exec noda-registry registry garbage-collect --delete-untagged \
            /etc/distribution/config.yml >/dev/null 2>&1 ||
        docker exec noda-registry registry garbage-collect --delete-untagged \
            /etc/docker/registry/config.yml >/dev/null 2>&1 || true
        [ "$_gc_locked" = "1" ] && release_deploy_lock "registry-gc" || true
        log_success "registry GC 完成"
    else
        log_info "noda-registry 容器不在运行，跳过 GC"
    fi
}

# -------------------------------------------
# 定期维护清理 wrapper
# -------------------------------------------
# 参数:
#   $1: 强制模式（"force" 忽略间隔限制，per D-06）
# 返回：无（编排 Jenkins workspace + pnpm store + npm cache + registry 清理）
cleanup_periodic_maintenance()
{
    local force_mode="${1:-}"

    log_info "=== 开始定期维护清理 ==="

    cleanup_jenkins_workspace

    registry_maintenance

    if [ "$force_mode" = "force" ]; then
        cleanup_pnpm_store "force"
    else
        cleanup_pnpm_store
    fi

    cleanup_npm_cache

    # 主机杂项缓存（2026-11-01 磁盘治理新增：这些项 10-25/10-27/11-01 三次
    # 人工清理中反复重生，纳入周维护兜底）
    cleanup_host_misc

    # 磁盘快照不可跳过
    disk_snapshot "定期清理后"

    log_success "=== 定期维护清理完成 ==="
}

# -------------------------------------------
# testpg-fixture 残留容器清理 (DOCK-05, 2026-11-02)
# -------------------------------------------
# noda-apps Go 测试的一次性 postgres 夹具容器（testpg-fixture-*，各带匿名数据
# 卷 ~60-90MB）。正常路径已由 testpg 包引用计数在测试结束即删（rm -f -v 连带
# 卷）；这里兜底回收进程被硬杀（kill -9 / go test 超时 panic）的残留。
# 年龄线 30 分钟（TESTPG_STALE_SECS 可覆盖）与包内 reclaimStaleFixtures 对齐：
# 防止误杀并行包测试进程正在用的活容器（2026-10-06 实证同跑一绿一红随机翻转）。
cleanup_testpg_fixtures()
{
    command -v docker >/dev/null 2>&1 || return 0
    docker info >/dev/null 2>&1 || return 0

    local cutoff=$(( $(date +%s) - ${TESTPG_STALE_SECS:-1800} ))
    local removed=0 cid started epoch
    for cid in $(docker ps -aq --filter "name=testpg-fixture" 2>/dev/null); do
        started=$(docker inspect -f '{{.State.StartedAt}}' "$cid" 2>/dev/null) || continue
        # StartedAt 形如 2026-11-02T09:35:08.123456789Z（UTC）；BSD/GNU date 双兼容
        epoch=$(date -j -u -f '%Y-%m-%dT%H:%M:%S' "${started%%.*}" '+%s' 2>/dev/null) \
            || epoch=$(date -u -d "${started%%.*}" '+%s' 2>/dev/null) \
            || continue
        if [ "$epoch" -lt "$cutoff" ]; then
            # -v 连带匿名数据卷，否则卷永久 dangling（真实泄漏源）
            docker rm -f -v "$cid" >/dev/null 2>&1 && removed=$((removed + 1))
        fi
    done
    if [ "$removed" -gt 0 ]; then
        log_success "testpg 残留夹具容器清理: ${removed} 个"
    else
        log_info "无 testpg 残留夹具容器"
    fi
}

# -------------------------------------------
# cleanup_host_misc - 主机杂项缓存清理（周维护 + disk-guard 之外的最后兜底）
# -------------------------------------------
# 只清可再生缓存类；红线同 scripts/maintenance/disk-guard.sh 头注
# （gocache/gomodcache 卷、ms-playwright、huggingface、Chrome/微信缓存等勿动）。
cleanup_host_misc()
{
    log_info "--- 主机杂项缓存清理 ---"

    # testpg 夹具容器残留（2026-11-02：正常路径由 testpg 包引用计数即删，
    # 这里只兜底硬杀残留；30 分钟线防误杀并行活容器）
    cleanup_testpg_fixtures

    # Docker Desktop 更新残留（每次升级重生 ~2.1G，2026-10-27/11-01 两次清过）
    rm -rf "$HOME/Library/Application Support/com.docker.install/in_progress" 2>/dev/null || true

    # 桌面端更新器 / pip / node-gyp 缓存
    rm -rf "$HOME/Library/Caches/@zcodedesktop-updater" 2>/dev/null || true
    rm -rf "$HOME/Library/Caches/pip" 2>/dev/null || true
    rm -rf "$HOME/Library/Caches/node-gyp" 2>/dev/null || true

    # noda 构建上下文缓存（再生项，多次清理实践）
    rm -rf "$HOME/.cache/noda-buildcache" 2>/dev/null || true

    # zcode 旧日志（>2 天）与旧会话 artifacts（>7 天）
    find "$HOME/.zcode/cli/log" -type f -name '*.jsonl' -mtime +2 -delete 2>/dev/null || true
    find "$HOME/.zcode/cli/artifacts" -maxdepth 1 -type d -mtime +7 \
        -not -path "$HOME/.zcode/cli/artifacts" -exec rm -rf {} + 2>/dev/null || true
}

# 别名函数（向后兼容）
cleanup_dangling() {
    cleanup_dangling_images
}
