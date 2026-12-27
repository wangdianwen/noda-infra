#!/bin/bash
# ============================================
# #811 登录网关显式 /zh 前缀语言锁定回归矩阵（noda-apps#811，2026-12-27）
# ============================================
# 背景：简体站 /zh/… 的登录/注册/忘记密码链接落到 auth.noda.co.nz 后，被一年期
# 共享 cookie noda_locale=en|zh-TW 改判成英文/繁体登录页。根修（commit ca83b63，
# main 7f7476e）：auth.map.conf 增 $auth_explicit_zh（$request_uri 判显式 /zh
# 前缀）与 $auth_negotiated（组合键 "$auth_explicit_zh:$auth_locale"，显式 zh
# 时协商值为空）；default.conf auth 块协商 regex location 改判依据
# $auth_locale → $auth_negotiated，location / 剥 /zh 前缀由外链 302 改内部
# rewrite last（浏览器 URL 不漂移、不改写 cookie、逐请求覆盖）。
#
# 本脚本从仓内真实配置字节组装 auth vhost 离线 harness：
#   - default.conf 提取 http 级 $forwarded_proto/$forwarded_port map（1-16 行）
#     与 auth server 块全文（首个 ^server{ 到配对 ^}），零改写只换挂载点；
#   - auth.map.conf / origin-gate.map.conf / ip-blacklist.map.conf / snippets/
#     整目录原字节挂载；SeaweedFS 用桩静态树顶 /var/noda-static；
#   - 桩：ratelimit 三个 zone、ip-blacklist glob 的 dummy .geo。
# 配置漂移守卫：提取块内断言 #811 标志（$auth_explicit_zh/$auth_negotiated/
# 剥前缀 rewrite）存在，锚点失效即硬失败——配置改了没跑本矩阵会被拦下。
# 断言面：显式 /zh × 4 cookie 态 × 3 入口一律 200 简体 0 跳且不改写 cookie；
# 裸路径 cookie/AL 协商回归；en/zh-TW 带前缀直达回归；剥前缀各形态与原行为
# 对齐；无循环（/zh/login2 等净 404）；/%7Ah 病态编码不误剥；/api 410 墓碑
# 零触碰。矩阵只打 127.0.0.1 随机高位端口，绝不触生产。
# 可独立运行；全部通过退出 0，任一失败退出 1。
#
# 用法: bash scripts/tests/test-auth-locale-811.sh
#   TEST_NGINX_IMAGE=<img> 覆盖镜像（默认优先本地 noda-static:*，与 prod 同源；
#   缺则拉 nginx:alpine——harness 不用 geoip2，两者等价）
# ============================================
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
CONF_D="$REPO_ROOT/config/nginx/conf.d"
SNIPPETS="$REPO_ROOT/config/nginx/snippets"

PASS=0
FAIL=0
WORK="$(mktemp -d /tmp/noda-auth-811-test.XXXXXX)"
CNAME="wt811-auth-locale-test-$$"
PORT=""
NGINX_PID=""
cleanup() {
    [ -n "$NGINX_PID" ] && docker rm -f "$CNAME" >/dev/null 2>&1
    rm -rf "$WORK"
}
trap cleanup EXIT

die() { echo "FATAL: $*" >&2; exit 1; }

# ---------- 1. 组装 harness（全部来自真实配置字节） ----------
mkdir -p "$WORK/conf.d" "$WORK/snippets" "$WORK/static/sites/auth/zh" \
    "$WORK/static/sites/auth/en" "$WORK/static/sites/auth/zh-TW" "$WORK/geo"

# http 级 map 头（default.conf 1-16 行：$forwarded_proto/$forwarded_port，
# proxy-common.conf 与 Location 规整依赖）
sed -n '1,16p' "$CONF_D/default.conf" > "$WORK/conf.d/00-http-header-maps.conf"
grep -q 'map \$host \$forwarded_proto' "$WORK/conf.d/00-http-header-maps.conf" \
    || die "default.conf 1-16 行锚点失效（$forwarded_proto map 不在头部）"

# auth server 块全文（首个 ^server { 到配对 ^}）
awk '/^server \{$/{f=1} f{print} f&&/^\}$/{exit}' "$CONF_D/default.conf" \
    > "$WORK/conf.d/99-auth-server.conf"
BLOCK="$WORK/conf.d/99-auth-server.conf"
grep -q 'server_name auth.noda.co.nz' "$BLOCK" || die "auth server 块提取锚点失效"
grep -q '\$auth_explicit_zh' "$BLOCK" || die "#811 标志 \$auth_explicit_zh 不在 auth 块——配置已漂移，本矩阵需同步修订"
grep -q '\$auth_negotiated' "$BLOCK" || die "#811 标志 \$auth_negotiated 不在 auth 块——配置已漂移，本矩阵需同步修订"
grep -q 'rewrite \^/zh(/.+)\$ \$1 last;' "$BLOCK" || die "#811 剥前缀 rewrite 语句不在 location /——配置已漂移，本矩阵需同步修订"

# 真实 map/snippet 原字节挂载（ip-blacklist 的 glob include 按 2026-12-25 本地
# 判例换成具体文件——musl GLOB_NOCHECK 对 virtiofs 匹配失败会把模式串原样回传
# 致 -t 报 open("*.geo")；prod 真 Linux/glibc 无此象，#811 断言面不受影响）
cp "$CONF_D/auth.map.conf" "$CONF_D/origin-gate.map.conf" "$WORK/conf.d/"
sed 's|include /var/log/rl429/nginx-geo/\*.geo;|include /var/log/rl429/nginx-geo/dummy.geo;|' \
    "$CONF_D/ip-blacklist.map.conf" > "$WORK/conf.d/ip-blacklist.map.conf"
grep -q 'map "\$auth_explicit_zh:\$auth_locale" \$auth_negotiated' "$WORK/conf.d/auth.map.conf" \
    || die "auth.map.conf #811 组合 map 锚点失效——配置已漂移，本矩阵需同步修订"
cp -R "$SNIPPETS/." "$WORK/snippets/"

# 桩：ratelimit zone 子集（auth 块消费 rl_graphql/rl_auth；真 ratelimit.conf
# 带 rl429 geo/log 面，离线不需要）
cat > "$WORK/conf.d/10-ratelimit-stub.conf" <<'EOF'
# 测试桩：conf.d/ratelimit.conf 的 zone 子集（离线 harness 专用）
limit_req_zone $binary_remote_addr zone=rl_graphql:1m rate=120r/m;
limit_req_zone $binary_remote_addr zone=rl_api:1m rate=120r/m;
limit_req_zone $binary_remote_addr zone=rl_auth:1m rate=30r/m;
EOF

# 桩：ip-blacklist glob（/var/log/rl429/nginx-geo/*.geo）至少一个文件，
# 防 musl GLOB_NOCHECK 对 virtiofs 空匹配回传模式串致 -t 失败（本地判例）
printf '192.0.2.1 0;\n' > "$WORK/geo/dummy.geo"

# 桩：SeaweedFS sites/auth/ 桶静态树（export 平铺布局；lang+data-page 双标记）
page() { # page <file> <lang> <marker>
    printf '<!doctype html><html lang="%s"><head><title>t</title></head><body data-page="%s">page</body></html>\n' "$2" "$3" > "$WORK/static/sites/auth/$1"
}
page zh/login.html zh login
page zh/register.html zh register
page zh/forgot-password.html zh forgot-password
page zh/reset-password.html zh reset-password
page zh/profile.html zh profile
page zh.html zh root
page 404.html zh notfound
for l in en zh-TW; do
    page "$l/login.html" "$l" login
    page "$l/register.html" "$l" register
    page "$l/forgot-password.html" "$l" forgot-password
    page "$l.html" "$l" root
done

# harness 主 nginx.conf
cat > "$WORK/nginx.conf" <<'EOF'
worker_processes 1;
pid /tmp/nginx.pid;
error_log /dev/stderr warn;
events { worker_connections 256; }
http {
    include /etc/nginx/mime.types;
    default_type application/octet-stream;
    access_log off;
    sendfile on;
    include /etc/nginx/conf.d/*.conf;
}
EOF

# ---------- 2. 选镜像 + nginx -t ----------
IMAGE="${TEST_NGINX_IMAGE:-}"
if [ -z "$IMAGE" ]; then
    if docker image inspect noda-static:b6a7a2d0 >/dev/null 2>&1; then
        IMAGE=noda-static:b6a7a2d0   # prod 同源镜像（含 geoip2，本矩阵未用）
    else
        IMAGE=nginx:alpine
        docker pull -q "$IMAGE" >/dev/null 2>&1 || die "nginx:alpine 拉取失败且无本地 noda-static 镜像；可用 TEST_NGINX_IMAGE=<img> 指定"
    fi
fi

docker_mnt() {
    printf -- '-v %s/nginx.conf:/etc/nginx/nginx.conf:ro -v %s/conf.d:/etc/nginx/conf.d:ro -v %s/snippets:/etc/nginx/snippets:ro -v %s/static:/var/noda-static:ro -v %s/geo:/var/log/rl429/nginx-geo:ro' "$WORK" "$WORK" "$WORK" "$WORK" "$WORK"
}

echo "== nginx -t（镜像 ${IMAGE}，harness=${WORK}）=="
docker run --rm $(docker_mnt) "$IMAGE" nginx -t || die "nginx -t 未通过"
echo "== nginx -t PASS =="

# ---------- 3. 起临时容器（127.0.0.1 随机高位端口） ----------
for attempt in 1 2 3 4 5; do
    PORT=$(( (RANDOM % 20000) + 20000 ))
    if docker run -d --rm --name "$CNAME" -p "127.0.0.1:$PORT:81" \
        $(docker_mnt) "$IMAGE" nginx -g 'daemon off;' >/dev/null 2>&1; then
        NGINX_PID=1
        break
    fi
done
[ -n "$NGINX_PID" ] || die "临时容器启动失败（5 次换端口均失败）"

ready=0
for i in $(seq 1 30); do
    [ "$(curl -s -o /dev/null -w '%{http_code}' --max-time 2 -H 'Host: auth.noda.co.nz' "http://127.0.0.1:$PORT/health")" = "200" ] && { ready=1; break; }
    sleep 0.5
done
[ "$ready" = "1" ] || { docker logs "$CNAME" 2>&1 | tail -20; die "容器就绪探活失败"; }

# ---------- 4. 断言矩阵 ----------
HDR="$WORK/h.txt"; BODY="$WORK/b.txt"
R_STATUS=""; R_LOCATION=""; R_LANG=""; R_MARKER=""; R_SETCOOKIE=""

req() { # req <path> [cookie] [accept_language] [follow]
    local path="$1" cookie="${2:-}" al="${3:-en-NZ,en;q=0.9}" follow="${4:-}"
    local args=(-s -D "$HDR" -o "$BODY" -w '%{http_code}|%{redirect_url}' --max-time 5 -g)
    [ -n "$cookie" ] && args+=(-H "Cookie: noda_locale=$cookie")
    args+=(-H "Accept-Language: $al")
    [ "$follow" = "L" ] && args+=(-L --max-redirs 5)
    local out
    out=$(curl "${args[@]}" -H 'Host: auth.noda.co.nz' "http://127.0.0.1:$PORT$path")
    R_STATUS="${out%%|*}"
    R_LOCATION="${out#*|}"
    R_LANG=$(grep -o 'lang="[^"]*"' "$BODY" 2>/dev/null | head -1 | cut -d'"' -f2)
    R_MARKER=$(grep -o 'data-page="[^"]*"' "$BODY" 2>/dev/null | head -1 | cut -d'"' -f2)
    R_SETCOOKIE=$(grep -ci '^set-cookie' "$HDR" 2>/dev/null || true)
}

ok()   { PASS=$((PASS+1)); }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL: $*"; }

# assert <desc> <期望status> <期望redirect_url|-> <期望lang|-> [期望data-page|-] [禁SetCookie:1]
assert() {
    local desc="$1" es="$2" el="$3" eg="${4:-}" em="${5:-}" enosc="${6:-}"
    [ "$R_STATUS" = "$es" ] && ok || bad "$desc — status 期望 $es 实得 $R_STATUS"
    if [ "$el" = "-" ]; then
        [ -z "$R_LOCATION" ] && ok || bad "$desc — 期望 0 跳，实际 Location: $R_LOCATION"
    else
        [ "$R_LOCATION" = "$el" ] && ok || bad "$desc — Location 期望 $el 实得 $R_LOCATION"
    fi
    if [ "$eg" != "" ] && [ "$eg" != "-" ]; then
        [ "$R_LANG" = "$eg" ] && ok || bad "$desc — lang 期望 $eg 实得 ${R_LANG:-<无>}（marker=${R_MARKER:-?}）"
    fi
    if [ "$em" != "" ] && [ "$em" != "-" ]; then
        [ "$R_MARKER" = "$em" ] && ok || bad "$desc — data-page 期望 $em 实得 ${R_MARKER:-<无>}"
    fi
    if [ "$enosc" = "1" ]; then
        [ "${R_SETCOOKIE:-0}" = "0" ] && ok || bad "$desc — 出现 Set-Cookie（#811 要求逐请求覆盖不改写 cookie）"
    fi
}

BASE="http://127.0.0.1:$PORT"
FROM="from=https%3A%2F%2Fnoda.co.nz%2Fzh"

echo "== A. 显式 /zh 入口 × 4 cookie 态 × 3 入口：一律 200 简体、0 跳、URL 不漂移、不改写 cookie =="
for entry in login register forgot-password; do
    for ck in en zh-TW zh; do
        req "/zh/$entry?$FROM" "$ck"
        assert "GET /zh/$entry?from=… cookie=$ck" 200 "-" zh "$entry" 1
    done
    req "/zh/$entry?$FROM" ""
    assert "GET /zh/$entry?from=… 无cookie" 200 "-" zh "$entry" 1
done

echo "== B. 裸路径协商回归（cookie 优先、from 全链保留、Location 相对不泄漏 :81）=="
req "/login?$FROM" en
assert "GET /login cookie=en" 302 "$BASE/en/login?$FROM" - "-" -
req "/login?$FROM" zh-TW
assert "GET /login cookie=zh-TW" 302 "$BASE/zh-TW/login?$FROM" - "-" -
req "/login?$FROM" zh
assert "GET /login cookie=zh" 200 "-" zh "login" -
req "/login?$FROM" ""
assert "GET /login 无cookie" 200 "-" zh "login" -
req "/register?from=%2F" en
assert "GET /register cookie=en" 302 "$BASE/en/register?from=%2F" - "-" -
req "/forgot-password?from=%2F" zh-TW
assert "GET /forgot-password cookie=zh-TW" 302 "$BASE/zh-TW/forgot-password?from=%2F" - "-" -
echo "== B2. Accept-Language 协商回归（无 cookie；#617 口径：AL 只判 zh-TW/zh）=="
req "/login?$FROM" "" "zh-TW,zh;q=0.9,en;q=0.8"
assert "GET /login 无cookie AL=zh-TW,…" 302 "$BASE/zh-TW/login?$FROM" - "-" -
req "/login?$FROM" "" "zh-CN,zh;q=0.9"
assert "GET /login 无cookie AL=zh…" 200 "-" zh "login" -

echo "== C. en / zh-TW 带前缀直达回归（任意 cookie 落各自语言）=="
req "/en/login?$FROM" en
assert "GET /en/login cookie=en" 200 "-" en "login" -
req "/en/login?$FROM" zh-TW
assert "GET /en/login cookie=zh-TW" 200 "-" en "login" -
req "/en/login?$FROM" ""
assert "GET /en/login 无cookie" 200 "-" en "login" -
req "/zh-TW/login?$FROM" zh-TW
assert "GET /zh-TW/login cookie=zh-TW" 200 "-" zh-TW "login" -
req "/zh-TW/login?$FROM" en
assert "GET /zh-TW/login cookie=en" 200 "-" zh-TW "login" -
req "/zh-TW/login?$FROM" ""
assert "GET /zh-TW/login 无cookie" 200 "-" zh-TW "login" -
req "/en/forgot-password?from=%2F" en
assert "GET /en/forgot-password cookie=en" 200 "-" en "forgot-password" -

echo "== D. 剥前缀形态与原行为对齐（旧 302 规整已除，/zh* 面直伺服、URL 不漂移）=="
req "/zh" en
assert "GET /zh cookie=en（裸 /zh 原样伺服）" 200 "-" zh "root" 1
req "/zh/" en
assert "GET /zh/ cookie=en（根页直伺服，0 跳）" 200 "-" zh "root" 1
req "/zh/login/" en
assert "GET /zh/login/ cookie=en（尾斜杠 snippet 规整）" 200 "-" zh "login" 1
req "/zh?x=1" en
assert "GET /zh?x=1 cookie=en（裸 /zh 带 query）" 200 "-" zh "root" 1
req "/zh-TW" en
assert "GET /zh-TW cookie=en（根页 zh-TW.html）" 200 "-" zh-TW "root" -

echo "== E. 无循环：不存在的面净 404（内部重定向上限远未触顶）=="
req "/zh/login2" en
assert "GET /zh/login2 cookie=en" 404 "-" zh "notfound" -
req "/zh/profile/sub" zh-TW
assert "GET /zh/profile/sub cookie=zh-TW" 404 "-" zh "notfound" -
req "/profile/sub" zh
assert "GET /profile/sub cookie=zh（协商改写 /zh/profile/sub 后 snippet miss）" 404 "-" zh "notfound" -

echo "== F. /%7Ah 病态编码不误剥（原始请求行判定守卫）=="
req "/%7Ah/login" en
assert "GET /%7Ah/login cookie=en" 200 "-" zh "login" -

echo "== G. /api 410 墓碑零触碰 =="
req "/api/v1/nope" en
assert "GET /api/v1/nope" 410 "-" - "-" -

echo "== H. 根路径 = /login 规整（原 SSR redirect 语义）=="
req "/" ""
assert "GET /" 302 "$BASE/login" - "-" -

echo
echo "============================================"
echo "断言总数: $((PASS+FAIL))  PASS: $PASS  FAIL: $FAIL"
echo "============================================"
[ "$FAIL" = "0" ] || exit 1
echo "#811 回归矩阵全绿（harness 已清理）"
