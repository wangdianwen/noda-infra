# ============================================
# Wiki Fetch 服务端取页容器（noda-apps#659）
# ============================================
# 弃 Mac 真实 Chrome 工具（#655 业主裁定 2026-12-15），统一服务端 Playwright。
# 形状 = #655 r4s 探针实证版（ARM64 Alpine + 系统 chromium + playwright python，
# 700MB 限位，8 台 browser 源全 200 无挑战）；契约 = noda-apps ops/wiki-fetch/
# wiki_fetch.py 平移（见 wiki_fetch.py 头注「与 Mac 版的全部差异」）。
#
# PLAYWRIGHT_NODEJS_PATH=/usr/bin/node：playwright 自带的 node 驱动是 glibc 串，
# musl（Alpine）下跑不起来——指 apk 系统 node。正文不落盘：容器无持久卷，
# /tmp 即弃；日志走 /dev/stdout → docker logs → 宿主 /var/log/noda-wiki-fetch.log。
# 构建先例 = deploy/Dockerfile.ourauckland-cdp（r4s 本地 docker build，ARM64 原生，
# docker root 在 /mnt/mmc1-4/System/Docker，大盘不挤 / 分区）：
#   tar -C deploy/wiki-fetch -cf - . | ssh r4s "docker build -t wiki-fetch:<tag> -"
# 版本 pin 纪律（2026-10-27 emSign 教训）：playwright 显式 pin，升版=改这一行重发。
FROM python:3.11-alpine

# chromium：浏览器本体（/usr/bin/chromium-browser）；nodejs：playwright 驱动宿主
# （PLAYWRIGHT_NODEJS_PATH）；无需 `playwright install`——只用系统 chromium，
# 不下载 playwright 自带浏览器家族（省 ~400MB 且避免 glibc 浏览器在 musl 下不可用）
RUN apk add --no-cache chromium nodejs && \
    pip install --no-cache-dir playwright==1.66.0 && \
    test -x /usr/bin/chromium-browser || { ls /usr/bin/ | grep -i chrom; exit 1; }

ENV PLAYWRIGHT_EXECUTABLE_PATH=/usr/bin/chromium-browser \
    PLAYWRIGHT_NODEJS_PATH=/usr/bin/node \
    WIKI_FETCH_HEADLESS=1 \
    WIKI_FETCH_LOG=/dev/stdout \
    WIKI_FETCH_PROFILE_DIR=/tmp/wiki-fetch-profile

COPY wiki_fetch.py /app/wiki_fetch.py
WORKDIR /app

# 一次性批处理容器（非守护）：退出码 0=正常结束（至少取回一些页；队列为空 /
# dry-run 同为 0）/ 1=接口不可用、意外错误、或整轮没有取回任何页（含全部页取页
# 失败——单页崩溃有逐页护栏接住不崩轮，noda-apps#715 同型，issue #48）/
# 2=令牌问题 / 3=probe 取到挑战页。资源限位在运行侧：--memory=700m（见
# wiki-fetch-run.sh——OOM 只杀取页容器，不连坐 prod）。
ENTRYPOINT ["python", "wiki_fetch.py"]
