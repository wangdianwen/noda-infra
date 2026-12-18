#!/bin/bash
# ============================================
# SSH 远程操作封装库
# ============================================
# 功能：封装 SSH 远程命令执行、镜像传输、Docker Compose 操作
# 用途：支持 Jenkins 在 Mac 上通过 SSH 部署到 r4s
# 依赖：scripts/lib/log.sh
# ============================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

source "$PROJECT_ROOT/scripts/lib/log.sh"

# ============================================
# 全局变量（由 setup_remote 初始化）
# ============================================
SSH_KEY_FILE="${SSH_KEY_FILE:-}"  # SSH 密钥文件路径
R4S_HOST="${R4S_HOST:-}"          # r4s 主机地址（user@host 格式）

# ============================================
# 函数: setup_remote
# ============================================
# 初始化 SSH 连接参数
# 参数:
#   $1: SSH_KEY_FILE - SSH 密钥文件路径
#   $2: R4S_HOST - r4s 主机地址（user@host 格式）
# 导出: SSH_KEY_FILE, R4S_HOST
setup_remote()
{
    SSH_KEY_FILE="$1"
    R4S_HOST="$2"

    if [ -z "$SSH_KEY_FILE" ]; then
        log_error "SSH_KEY_FILE 未设置"
        return 1
    fi

    if [ -z "$R4S_HOST" ]; then
        log_error "R4S_HOST 未设置"
        return 1
    fi

    if [ ! -f "$SSH_KEY_FILE" ]; then
        log_error "SSH 密钥文件不存在: $SSH_KEY_FILE"
        return 1
    fi

    export SSH_KEY_FILE R4S_HOST
    log_info "SSH 远程模式已初始化: $R4S_HOST"
}

# ============================================
# 函数: remote_exec
# ============================================
# 封装 SSH 远程命令执行
# 参数:
#   $1: cmd - 要执行的命令
#   $2: timeout - 连接超时秒数（默认 30）
# 返回: 命令的退出码
# 输出: 直接显示在 Jenkins console（不捕获，per D-22）
#
# 参数 $2 在旧版仅作为 ConnectTimeout；现在同时作为命令执行超时
# （r4s 上用 timeout 命令包裹，避免 docker load 等长时间操作挂住）
remote_exec()
{
    local cmd="$1"
    local timeout="${2:-30}"

    if [ -z "$R4S_HOST" ]; then
        log_error "R4S_HOST 未初始化，请先调用 setup_remote"
        return 1
    fi

    if [ -z "$SSH_KEY_FILE" ]; then
        log_error "SSH_KEY_FILE 未初始化，请先调用 setup_remote"
        return 1
    fi

    # SSH 连接参数（per D-05）
    # ConnectTimeout: SSH 连接超时
    # ServerAliveInterval/CountMax: 保活检测，连续 6 次（60s）无响应则断开
    # 超时方案：用 perl 的 alarm 信号包裹 SSH 调用
    #   - Mac 没有 GNU timeout（需要 brew install coreutils）
    #   - r4s BusyBox 也没有 timeout
    #   - perl 是 Mac 和 Linux 都自带的，用它实现超时是唯一可移植方案
    local exec_timeout=$(( timeout * 20 ))
    [ "$exec_timeout" -lt 120 ] && exec_timeout=120

    perl -e '
        alarm shift @ARGV;
        exec @ARGV or die "exec failed: $!";
    ' -- "$exec_timeout" \
    ssh -i "$SSH_KEY_FILE" \
        -o ConnectTimeout="$timeout" \
        -o StrictHostKeyChecking=no \
        -o ServerAliveInterval=10 \
        -o ServerAliveCountMax=6 \
        "$R4S_HOST" \
        "$cmd"
}

# ============================================
# 函数: remote_put_file
# ============================================
# 传输单个文件到 r4s（scp，连接参数与 remote_exec 一致）。
# 用于小体积配置数据文件（如 zh 长尾 301 map 数据），镜像/大文件仍走
# transfer_image（registry 增量）。
#
# 参数:
#   $1: local_path - 本地文件（须存在）
#   $2: remote_path - r4s 目标绝对路径（父目录须已存在）
# 返回: 0=成功，1=失败
remote_put_file()
{
    local local_path="$1"
    local remote_path="$2"

    if [ -z "$R4S_HOST" ]; then
        log_error "R4S_HOST 未初始化，请先调用 setup_remote"
        return 1
    fi
    if [ -z "$SSH_KEY_FILE" ]; then
        log_error "SSH_KEY_FILE 未初始化，请先调用 setup_remote"
        return 1
    fi
    if [ ! -f "$local_path" ]; then
        log_error "本地文件不存在: $local_path"
        return 1
    fi

    scp -i "$SSH_KEY_FILE" \
        -o ConnectTimeout=30 \
        -o StrictHostKeyChecking=no \
        -o ServerAliveInterval=10 \
        -o ServerAliveCountMax=6 \
        "$local_path" "$R4S_HOST:$remote_path"
}

# ============================================
# 函数: transfer_image
# ============================================
# 通过 Docker Registry 增量传输镜像到 r4s
#
# 原理：Mac 上起 Registry 容器（端口 5001），通过 SSH reverse tunnel
# 让 r4s 的 localhost:5001 → Mac 的 registry。
# docker pull 是流式按层拉取——如果 node_modules 层没变，r4s 已有缓存，
# 只拉变化的几 MB。内存峰值远低于 docker load（不需要解压整个 tar）。
#
# 流程：
#   1. 确保 SSH tunnel 建立（r4s localhost:5001 → Mac registry）
#   2. Mac 上 docker tag + push 到 localhost:5001
#   3. r4s 上 docker pull localhost:5001/... + docker tag
#
# 参数:
#   $1: local_image - 本地镜像名（如 noda-apps:abc123）
#   $2: remote_image - 远程镜像名（传输后打 tag）
# 返回: 0=成功，1=失败
transfer_image()
{
    local local_image="$1"
    local remote_image="$2"
    local registry="localhost:5001"

    if [ -z "$R4S_HOST" ]; then
        log_error "R4S_HOST 未初始化，请先调用 setup_remote"
        return 1
    fi

    if [ -z "$SSH_KEY_FILE" ]; then
        log_error "SSH_KEY_FILE 未初始化，请先调用 setup_remote"
        return 1
    fi

    local ssh_opts="-i $SSH_KEY_FILE -o StrictHostKeyChecking=no -o ServerAliveInterval=10"
    local registry_image="${registry}/${local_image}"

    log_info "传输镜像（Registry 增量）: $local_image -> $R4S_HOST:$remote_image"

    # Step 0: 确保 Mac registry 容器在运行
    # registry:3 起（2026-09-13）：v2 的 garbage-collect 不跟踪 OCI index→子 manifest
    # 引用链，--delete-untagged 会把 buildx 推送的平台 manifest 当孤儿删掉，
    # tag 全部变成「index 在但 children 404」的坏数据（2026-09-13 实证）。
    # v3 修复了 index 引用跟踪，GC 才能与 retention（keep 2）共存。
    if ! docker ps --format '{{.Names}}' | grep -q noda-registry; then
        log_info "启动 Mac Registry..."
        docker run -d -p 5001:5000 --name noda-registry --restart unless-stopped \
            -e REGISTRY_STORAGE_DELETE_ENABLED=true \
            -v registry-data:/var/lib/registry registry:3 >/dev/null 2>&1
        sleep 2
    fi

    # Step 1: 确保 SSH reverse tunnel 建立（r4s:5001 → Mac:5001）
    if ! ssh $ssh_opts "$R4S_HOST" 'curl -sf http://localhost:5001/v2/ >/dev/null 2>&1'; then
        log_info "建立 SSH tunnel (r4s:5001 → Mac:5001)..."
        ssh -fnN -R 5001:localhost:5001 "$R4S_HOST" $ssh_opts 2>/dev/null
        sleep 2
        if ! ssh $ssh_opts "$R4S_HOST" 'curl -sf http://localhost:5001/v2/ >/dev/null 2>&1'; then
            log_error "SSH tunnel 建立失败"
            return 1
        fi
    fi
    log_info "Registry tunnel就绪"

    # Step 2: Mac 上 tag + push（增量推送——变化的层才上传）
    log_info "Push 到 Registry..."
    if ! docker tag "$local_image" "$registry_image" 2>/dev/null; then
        log_error "docker tag 失败: $local_image → $registry_image"
        return 1
    fi
    if ! docker push "$registry_image" 2>/dev/null; then
        log_error "docker push 失败: $registry_image"
        return 1
    fi
    docker rmi "$registry_image" >/dev/null 2>&1  # 清理本地 tag

    # Step 3: r4s 上 pull（增量拉取——已有层的跳过）
    log_info "r4s 端 pull（增量）..."
    if ! ssh $ssh_opts "$R4S_HOST" "docker pull $registry_image"; then
        log_error "docker pull 失败（r4s 端）"
        return 1
    fi

    # Step 4: r4s 上打正确的 tag（失败必须中止——否则后面 docker run 才失败，
    # 旧容器已被停掉，白白多出一段停机+回滚窗口）
    if ! ssh $ssh_opts "$R4S_HOST" "docker tag $registry_image $remote_image"; then
        log_error "r4s 端 docker tag 失败: $registry_image → $remote_image"
        return 1
    fi
    ssh $ssh_opts "$R4S_HOST" "docker rmi $registry_image >/dev/null 2>&1 || true"

    log_success "镜像传输完成: $remote_image"
    return 0
}

# ============================================
# 函数: remote_compose
# ============================================
# SSH 远程执行 docker compose
# 参数:
#   $1: cmd - compose 子命令（如 up, down, ps, logs）
#   $2: compose_files - compose 文件列表（如 "-f docker-compose.yml -f docker-compose.prod.yml"）
#   $3: env_prefix - 可选 "VAR=val" 前缀（如 NODA_STATIC_IMAGE=noda-static:<commit>，
#       供 compose 模板 ${NODA_*_IMAGE} 插值——apps 只发 commit tag，r4s 上无 latest）
# 返回: compose 命令的退出码
remote_compose()
{
    local cmd="$1"
    local compose_files="${2:-}"
    local env_prefix="${3:-}"

    if [ -z "$R4S_HOST" ]; then
        log_error "R4S_HOST 未初始化，请先调用 setup_remote"
        return 1
    fi

    log_info "远程执行: docker compose $compose_files $cmd"

    # 在 r4s 上执行：cd /opt/noda/noda-infra && docker compose $cmd
    remote_exec "cd /opt/noda/noda-infra && ${env_prefix} docker compose $compose_files $cmd"
}

# ============================================
# 函数: remote_docker_exec
# ============================================
# SSH 远程 docker exec
# 参数:
#   $1: container - 容器名
#   $2: cmd - 要在容器内执行的命令
# 返回: docker exec 命令的退出码
remote_docker_exec()
{
    local container="$1"
    local cmd="$2"
    local timeout="${3:-30}"   # #47：慢命令（pg_dumpall 备份等）传大值；exec_timeout=timeout×20，默认 30→600s 在同盘并发重 I/O 下不够（2026-12-19 判例）

    if [ -z "$R4S_HOST" ]; then
        log_error "R4S_HOST 未初始化，请先调用 setup_remote"
        return 1
    fi

    # 嵌套 SSH：ssh root@$R4S_HOST "docker exec $container $cmd"（per D-12）
    remote_exec "docker exec $container $cmd" "$timeout"
}

# ============================================
# 函数: acquire_deploy_lock
# ============================================
# 获取部署锁（mkdir 原子操作，兼容 BusyBox）
# 参数:
#   $1: max_wait - 最大等待秒数（默认 60）
#   $2: lock_name - 锁名（默认 deploy）。2026-09-13 并行化：项目/服务已分离，
#       锁按共享资源维度命名，不同维度发布互不阻塞——
#       noda-apps（prod/preprod API 容器互斥）/ publish-<product>（桶前缀互斥）
#       / infra-core（nginx/postgres/seaweedfs 等）/ registry-gc（GC vs GC）
# 返回: 0=获取成功，1=获取失败
acquire_deploy_lock()
{
    local max_wait="${1:-60}"
    local lock_name="${2:-${NODA_LOCK_NAME:-deploy}}"
    local lock_file="/tmp/noda-deploy-${lock_name}.lock"

    if [ -z "$R4S_HOST" ]; then
        log_error "R4S_HOST 未初始化，请先调用 setup_remote"
        return 1
    fi

    log_info "尝试获取部署锁 [$lock_name]（最多等待 ${max_wait} 秒）..."

    # mkdir 是原子操作，兼容 BusyBox（r4s/iStoreOS）。
    # 属主语义（2026-09-13 #6/#7 实证）：mkdir 锁本身无属主——同构建跨阶段重取
    # 会撞自己（#6 自锁 15min）；构建被中止瞬间在途的 mkdir 落在 post 释放之后
    # 会"复活"锁（#7 门禁空等 15min）。锁内写 BUILD_URL 作为属主，获取方据此：
    #   (a) 属主=本构建 → 幂等通过（跨阶段重取）
    #   (b) 属主构建已结束 → 立即抢破（复活锁/泄漏，一个轮询周期内自愈）
    #   (c) 属主在跑 → 正常等待（真正的互斥）
    # 30 分钟陈旧自愈保留为 Jenkins API 不可达时的最后兜底。
    local elapsed=0 owner owner_url="${BUILD_URL:-}"
    local hb_wait="${NODA_LOCK_HEARTBEAT_SEC:-30}"
    local hook_rc=0
    while [ $elapsed -lt $max_wait ]; do
        if remote_exec "mkdir $lock_file 2>/dev/null || exit 1; echo '${owner_url:-noda-local}' > $lock_file/owner 2>/dev/null; true"; then
            log_success "部署锁获取成功 [$lock_name]"
            # 按构建登记持有的锁（registry 文件由调用方经 NODA_LOCK_REGISTRY 指定），
            # 供 post always 的 pipeline_release_lock 只释放本构建持有的锁——
            # 并行构建互不误删（全局释放会拆别的构建的锁）
            [ -n "${NODA_LOCK_REGISTRY:-}" ] && echo "$lock_name" >>"$NODA_LOCK_REGISTRY"
            return 0
        fi
        # 属主读取失败（owner 文件不存在）不得让本函数在 set -e + pipefail 语境
        # 下意外终止——Jenkins sh 默认 -xe 无 pipefail 不受影响，但脚本调用方与
        # 测试普遍 set -euo pipefail（2026-12-15 测试实证：静默 rc=1 死亡）。
        # || true 在管道首段就地兜底，pipefail 永远看不到非零，空值语义不变
        owner=$( { remote_exec "cat $lock_file/owner 2>/dev/null" || true; } | tail -n 1 )
        if [ -n "$owner_url" ] && [ "$owner" = "$owner_url" ]; then
            log_info "部署锁 [$lock_name] 属主是本构建（重取幂等通过）"
            [ -n "${NODA_LOCK_REGISTRY:-}" ] && echo "$lock_name" >>"$NODA_LOCK_REGISTRY"
            return 0
        fi
        if [ -n "$owner" ] && [ "$owner" != "$owner_url" ] && _lock_owner_dead "$owner"; then
            log_warn "部署锁 [$lock_name] 属主构建已结束（中止泄漏/复活锁），强制抢占"
            remote_exec "rm -rf $lock_file 2>/dev/null || true"
            continue
        fi
        # 无属主孤儿（#8 实证）：旧代码在途裸 mkdir 复活出的锁无 owner 文件，
        # 属主判定失效只能干等 30min stale。复合获取命令下 owner 在 mkdir 后
        # 毫秒级落地——无主超 3 分钟即孤儿，立即抢破（3min 宽限防误抢新锁）
        if [ -z "$owner" ] && remote_exec "test -d $lock_file && test \$(find $lock_file -mmin +3 2>/dev/null | grep -c .) -gt 0 2>/dev/null"; then
            log_warn "部署锁 [$lock_name] 无属主且滞留超 3 分钟（裸 mkdir 孤儿锁），强制抢占"
            remote_exec "rm -rf $lock_file 2>/dev/null || true"
            continue
        fi
        if remote_exec "test -d $lock_file && test \$(find $lock_file -mmin +30 2>/dev/null | grep -c .) -gt 0 2>/dev/null"; then
            log_warn "部署锁 [$lock_name] 已滞留超 30 分钟（疑似硬杀泄漏），强制抢占"
            remote_exec "rm -rf $lock_file 2>/dev/null || true"
        fi
        # 等待可见性心跳（2026-12-15）：正常互斥等待路径原本全程静默 sleep 5，
        # 排队中的班在 console 零输出、列表页却显示绿色 Building，被误读成锁失效
        # （当日 3 班并排实证）。每 30s 一条——在等什么/已等多久/持有者是谁；
        # elapsed=0 首拍即打，锁空闲立即获取的路径完全不经过这里，零噪音。
        # 模式移植自 batch-release.sh 的 beat 三件套（用户硬要求：等待必须可见）
        if [ "${hb_wait}" -gt 0 ] && [ $((elapsed % hb_wait)) -eq 0 ]; then
            log_info "⏳ 部署锁 [$lock_name] 等待中 | 已等 ${elapsed}s/上限 ${max_wait}s | 持有者 ${owner:-未知}"
        fi
        # 超越守卫钩子（2026-12-18 #1970/#1971 判例，业主拍板 newest-wins）：
        # 等锁期间每轮调用 NODA_LOCK_WAIT_HOOK（noda-apps 管线注入的函数名），
        # 发现本班已被同层更新班次超越即返回 2 → 本构建主动让位。返回 2 与
        # 超时 1 区分，pipeline_queue_gate 按语义分流。钩子未设置/未定义时
        # 零影响（本函数被 infra/rollback/batch 等共用，均不注入钩子）。
        if [ -n "${NODA_LOCK_WAIT_HOOK:-}" ] && type "$NODA_LOCK_WAIT_HOOK" >/dev/null 2>&1; then
            hook_rc=0
            "$NODA_LOCK_WAIT_HOOK" || hook_rc=$?
            if [ "$hook_rc" -eq 2 ]; then
                log_warn "部署锁 [$lock_name] 等待中止：本构建已被同层更新班次超越（newest-wins 让位）"
                return 2
            fi
        fi
        sleep 5
        elapsed=$((elapsed + 5))
    done

    log_error "无法获取部署锁 [$lock_name]，可能有其他部署进行中"
    return 1
}

# ============================================
# 函数: _lock_owner_dead
# ============================================
# 判断锁属主构建是否已结束（属主为 BUILD_URL，Jenkins 注入到 agent=本机，
# API 可达）。API 不可达/无 Jenkins 上下文时返回 1（当作活着，交给 30min
# 陈旧自愈兜底）——绝不因检查失败而误抢活构建的锁。
# 参数:
#   $1: 属主 BUILD_URL（如 http://localhost:8080/job/noda-infra/6/）
# 返回: 0=属主已结束，1=活着或无法判定
_lock_owner_dead()
{
    [ -n "${BUILD_URL:-}" ] || return 1
    local st
    st=$(curl -sf --connect-timeout 5 --max-time 10 "$1/api/json" 2>/dev/null |
        grep -o '"building":[a-z]*' | head -n 1)
    [ "$st" = '"building":false' ]
}

# ============================================
# 函数: release_deploy_lock
# ============================================
# 释放部署锁（rm -rf，兼容 BusyBox）
# 参数:
#   $1: lock_name - 与 acquire 相同的锁名（默认跟随 NODA_LOCK_NAME）
# 返回: 0=释放成功
release_deploy_lock()
{
    local lock_name="${1:-${NODA_LOCK_NAME:-deploy}}"
    local lock_file="/tmp/noda-deploy-${lock_name}.lock"

    if [ -z "$R4S_HOST" ]; then
        log_error "R4S_HOST 未初始化，请先调用 setup_remote"
        return 1
    fi

    log_info "释放部署锁 [$lock_name]..."

    # rm -rf 而非 rmdir：锁目录内有 owner 文件（属主语义，2026-09-13），
    # rmdir 遇非空目录会静默失败导致锁泄漏
    remote_exec "rm -rf $lock_file 2>/dev/null || true"

    # 从本构建的持有登记中移除（若启用 registry）
    if [ -n "${NODA_LOCK_REGISTRY:-}" ] && [ -f "$NODA_LOCK_REGISTRY" ]; then
        grep -Fvx "$lock_name" "$NODA_LOCK_REGISTRY" >"$NODA_LOCK_REGISTRY.tmp" 2>/dev/null ||
            : >"$NODA_LOCK_REGISTRY.tmp"
        mv "$NODA_LOCK_REGISTRY.tmp" "$NODA_LOCK_REGISTRY" 2>/dev/null || true
    fi

    log_success "部署锁已释放 [$lock_name]"
    return 0
}

# ============================================
# Source guard — 仅允许 source 加载，禁止直接执行
# ============================================
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    echo "remote-ops.sh 是函数库，不支持直接执行"
    echo "请通过 source scripts/lib/remote-ops.sh 加载"
    exit 1
fi
