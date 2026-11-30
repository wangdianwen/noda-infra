#!/bin/sh
# issue#25（noda-infra，2026-12-01）：postgres stale lock 自愈入口包装
#
# 事故实证（preprod-postgres crash 循环）：
#   ① postmaster.pid 残留在 pgdata 卷（跨容器重建存活），空文件/stale pid
#      直接 FATAL（空文件连 pid 判定都没法做）；
#   ② Unix socket 锁 .s.PGSQL.*.lock 残留在容器可写层——restart:unless-stopped
#      的 restart 路径保留容器层；postgres 对 socket lock 不做 stale 判定，
#      残留即 FATAL: lock file .s.PGSQL.5432.lock already exists。
# 官方 docker-entrypoint.sh 不清理二者 → 恒败循环需人工进容器删文件。
# 本包装在官方入口前置清理；此刻容器内尚无 postmaster 进程，清理恒安全。
# （prod 侧 read_only+tmpfs /var/run/postgresql 已天然免疫 socket 锁残留，
#   但 pgdata 卷内 postmaster.pid 风险同款存在——模板统一加挂。）
#
# 用法（compose 服务级）：
#   entrypoint: ["/bin/sh", "/usr/local/bin/postgres-entrypoint-guard.sh", "postgres"]
#   volumes 追加:
#     - ./postgres-entrypoint-guard.sh:/usr/local/bin/postgres-entrypoint-guard.sh:ro
#   末参（"postgres"）原样透传给官方 docker-entrypoint.sh，initdb/启动全链不变。

pgdata=${PGDATA:-/var/lib/postgresql/data}

# ① pgdata 内 stale/空 postmaster.pid（仅已初始化的 data dir 才可能存在）
if [ -f "$pgdata/PG_VERSION" ] && [ -f "$pgdata/postmaster.pid" ]; then
    pid=$(head -n 1 "$pgdata/postmaster.pid" 2>/dev/null | tr -cd '0-9')
    if [ -n "$pid" ] && grep -qs postgres "/proc/$pid/cmdline" 2>/dev/null; then
        echo "[stale-lock-guard] postmaster.pid 指向存活 postgres(pid=$pid)，保留"
    else
        echo "[stale-lock-guard] 清除 stale/空 postmaster.pid(pid='${pid:-空}')"
        rm -f "$pgdata/postmaster.pid"
    fi
fi

# ② Unix socket 锁：默认 socket 目录（Debian 构建为 /var/run/postgresql）与
#    pgdata 双侧都清（历史事故锁文件曾落在 pgdata）。此刻无 postmaster，恒安全。
rm -f /var/run/postgresql/.s.PGSQL.*.lock "$pgdata"/.s.PGSQL.*.lock 2>/dev/null

# 透传官方入口（initdb/临时目录/最终 exec postgres 全链不变）
exec docker-entrypoint.sh "$@"
