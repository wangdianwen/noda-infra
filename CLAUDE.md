# Noda Infrastructure - Claude 项目指南

## 项目概述

Noda 基础设施仓库，管理 Docker Compose 部署配置。包含 PostgreSQL、Nginx（noda-static）、SeaweedFS、noda-api（Go 聚合 API）、noda-jobs（Go 调度守护进程）、noda-ops（备份 + Cloudflare Tunnel）。运行时零 Node（2026-09-12 S5 静态化终态）：全部前端为静态导出入 SeaweedFS 桶。Keycloak 已于 2026-09-12 下线（认证在 Go authapi），noda-frontend SSR 同期退役。

## 架构

```
浏览器 → Cloudflare CDN → Cloudflare Tunnel (noda-ops 容器) → noda-static-prod (nginx) → Docker 内部服务
  noda.co.nz（apex 主站）→ noda-static-prod → SeaweedFS 桶 sites/nearby/（静态站）
                            /api/nearby|user/* → noda-api-prod:3014  (Go noda-api 数据接口)
  www.noda.co.nz        → 301 → noda.co.nz
  auth.noda.co.nz       → noda-static-prod → noda-api-prod:3004      (Go authapi)
  admin.noda.co.nz/api/* → noda-static-prod → noda-api-prod:3011     (Go adminapi)
  comments.noda.co.nz   → noda-static-prod → noda-api-prod:3012      (Go commentapi)
  shuotong.wang         → noda-static-prod → SeaweedFS 桶 sites/shuotong/
  class/findclass.noda.co.nz → 410（2026-10-25 整站下线，noda-apps #46；DNS 切除排其阶段 F）
  nearby.noda.co.nz     → 301 → noda.co.nz（权重迁移桥，冻结至 ≥2026-11-30）
  cron 状态             → noda-jobs-prod:3016（唯一 scheduler；admin cronjobs 页经 adminapi cron-pull 直连）
```

| 服务 | 端口 | 备注 |
|------|------|------|
| PostgreSQL | 5432 | 数据持久化在 `noda-infra_postgres_data` 卷 |
| noda-api-prod | 3001/3004/3011/3012/3014 | Go API 多 listener（gin；3001 仅 /api/health 供 compose healthcheck；3014 = noda-api 数据接口） |
| noda-jobs-prod | 3016 | Go 调度守护进程（noda-api 同镜像换 entrypoint）：全部产品 cron（crawl-* 供给线/lifecycle/富化/运营）；:3016 只读状态 + 手动触发 |
| noda-static-prod | 80/81/443 | nginx 边缘路由，静态站由 SeaweedFS 桶伺服（网络别名 noda-infra-nginx） |
| seaweedfs | 8333/9333 | S3 对象存储：桶 `noda-static`（静态站/头像/爬虫图片） |
| noda-ops | 8080 (healthcheck) | 备份 cron（DB/B2/Doppler/filesystem）+ Cloudflare Tunnel |

## api 蓝绿切换（B4 2026-10-03）

`_start_prod_api` remote 分支已改蓝绿：新容器以 `noda-api-prod-next` 启动并临时
加网络别名 `noda-api-prod`（docker DNS 新旧双 IP，nginx resolver valid=10s 逐
请求重解析），健康门通过后 rm 旧容器 + rename 接管正式名——**/graphql 等上游
不再有 recreate 停机窗**。回滚语义：新容器 unhealthy → rm -next 即回落旧容器
（旧容器全程未动）。双活窗口约 30-90s，前提=迁移向后兼容（仓库迁移规范既有
要求）；r4s 内存高压期（MemAvailable<300MB）双 api 并存 +190M，宜错峰发版。
jobs 容器维持原 recreate（非用户面）；static 原为 recreate，已随 issue #13 改蓝绿（见下节）。

**新鲜度门禁（2026-10-03）**：`pipeline_deploy_prod` 部署前 `pipeline_check_freshness`
ls-remote 核对本班 GIT_SHA 与 origin/main——落后即拒绝（防并行发版的「后切一班
构建于更旧 main」回退覆盖，#517/#518 撞车形态根治；apps-prod 锁只管切换串行管
不了这个）。凭据经 Jenkinsfile Deploy Prod 注入 GIT_SSH_COMMAND；ls-remote 失败
fail-open 放行并告警。部署后核对镜像 tag=本班 commit 的铁律不变。

## static 蓝绿切换（issue #13，2026-11-12）

SERVICE=nginx 班次 deploy（`pipeline_deploy_nginx` r4s 路径 → `_deploy_prod_static_bluegreen`）
已从 rm→run recreate（实测 ~7s 502 窗口 ×2，#95 判例）改为蓝绿：新容器以
`noda-static-prod-next` 启动——docker run 参数与正式容器完全一致（经
`_start_prod_static` bluegreen 变体单源复用），仅两处差异：**双 network-alias
（noda-static-prod + noda-infra-nginx，与正式容器相同）**、**不带 -p 宿主端口**
（cloudflared 经 docker DNS 名 `noda-infra-nginx:81` 直连容器，host 1808x 端口
零真实消费方）。健康门（wait_container_healthy，120s）通过后 `docker rm -f` 旧
容器 + `rename` 接管正式名——双别名期间 docker DNS 新旧双 IP 轮询，**变更窗口
零停机**。回滚语义：新容器不健康 → rm -next 返回失败，旧容器全程未动（同 api B4）。
双 static 并存约 +21M（vs 1.7G available，非约束）。

**代价**：切换后正式容器无 host 调试端口（1808x 随旧容器消失）——宿主侧
`curl 127.0.0.1:1808x` 不再可用；verify 探针走 docker exec（容器内 127.0.0.1:81）
不受影响。切流末步（rm 旧容器 + rename）各自校验退出码，失败返回 1 并在日志
写明人工补救路径（`docker rename noda-static-prod-next noda-static-prod`）。
jobs 容器维持原 recreate（非用户面）。

## 部署规则

### 禁止直接使用 Docker Compose 命令

**严禁 LLM 直接运行 `docker compose up/down/restart/start/stop` 等命令来上线/下线服务。**

所有服务部署、重启、下线操作必须通过项目脚本执行：

| 操作 | 脚本 |
|------|------|
| 全量部署（基础设施+应用） | `bash scripts/deploy/deploy-infrastructure-prod.sh` |
| 部署应用（后端容器 + 产品静态站） | Jenkins `noda-apps` Pipeline（参数 PRODUCT + LAYER；恒直发 prod——2026-12-19 业主拍板 e85ce3a 撤 Deploy Pre-prod/Human Approval 双阶段，4 stages：Queue Gate→Test→Build→Deploy Prod） |

> preprod 刷新模型（e85ce3a 判例）：preprod 环境/桶保留、**不再逐班刷新**，验证需求时手动刷新——api 面 `docker compose -f docker/docker-compose.preprod-local.yml up -d --force-recreate preprod-noda-api`（env 走 Doppler prd_pre 导出）；static 面 `_publish_static_to_stg <product>`（fs 后端蓝绿）。`pipeline_deploy_preprod` 为留置死代码（无调用方），勿当活路径引用。

> legacy 单容器手动回退已于 2026-09-10 全部移除（脚本 + 旧容器均删）。紧急回退：`docker run` 启动保留在 r4s 的 `noda-apps:56fd05aa` 镜像（挂载 noda-network、env 参照 git 历史中 env-noda-apps.env），或用 pipeline 重发上一个 SHA 的三容器镜像。

允许的 docker compose 命令仅限只读操作：`ps`、`logs`、`config`、`images`。

### 项目名一致性
- `docker-compose.yml` 和 `docker-compose.prod.yml` 项目名必须一致（当前为 `noda-infra`）
- 不一致会创建重复容器和空数据卷

### 构建时 vs 运行时环境变量
前端 `NEXT_PUBLIC_*` 变量在构建时写入 JS 产物，运行时环境变量对静态站无效。
**修改前端配置必须重新构建并发布静态站（Jenkins `infra-deploy` SERVICE=<product>-static），不能只改运行时环境变量。**

### Docker 缓存治理（2026-10-06 起，硬性）

**每次发布（noda-apps / infra Pipeline）的 post 阶段必须清理全部 Docker 缓存**，防止 Mac 盘 Docker.raw 无限增长（228G 盘 2026-10-06 一天内两次告急均因此）：

- 已固化在 `scripts/lib/cleanup.sh`：`cleanup_after_deploy` → build cache **全清**（`BUILD_CACHE_RETENTION_HOURS=all` 为默认；可设小时数回退保守模式，但那会重新引入无限增长）→ `docker_host_hygiene`（fstrim 收缩 Docker.raw + 未使用镜像清理 + 磁盘水位 <30G 大声告警）
- **prune 不缩 Docker.raw**：Mac 的 Docker.raw 是稀疏文件，必须 fstrim（nsenter1 进 VM `fstrim /var/lib/docker`）宿主机空间才回来（实测 prune 后仍占 29G、fstrim 后 22G）——这是 `docker_host_hygiene` 存在的理由，勿删
- 并发保护：函数内置 mkdir 原子锁 + 活跃 `docker build` 检测，有并发构建在跑自动跳过本轮；勿移除该保护（管线无 disableConcurrentBuilds）
- 临时开关：`SKIP_BUILD_CACHE_CLEANUP=1` / `SKIP_DOCKER_HOST_HYGIENE=1`（仅排查问题时临时用，禁止常设）
- Jenkins 轮换工作区孤儿副本（`ws-*@tmp`/`ws-*@2`，单个可达 3.2G）由 `cleanup_jenkins_temp_files` 清 48h 未动者

### Cloudflare 缓存
静态资源更新后需要清除 CDN 缓存。静态资源 URL 包含 hash，但 index.html 会被缓存。

## 历史修复记录（已归档）

Google 登录 8080 修复（Keycloak 时代，2026-04）、Phase 16 端口收敛、
preprod 双容器负载均衡等记录随 Keycloak/SSR 退役已从本文件移除——
完整历史见 git log 本文件旧版本。仅沉淀跨时代仍适用的方法论：

### 调试方法论
1. 用 Chrome DevTools MCP 跟踪完整 redirect chain 与 cookie domain，不要只验证单一端点
2. 问题表象所在层不一定等于根因所在层（逐层往下查）
3. 构建期烤入产物的值无法用运行时环境变量覆盖（静态导出同理：`NEXT_PUBLIC_*` 改了必须重发静态站）
4. compose 项目名不一致会创建重复容器与空数据卷（当前 `noda-infra`，勿改）
5. macOS 单文件 bind mount 在文件被重写后 inode 失联——改 nginx conf 后需 force-recreate preprod-noda-static

## 环境对照

| | Prod（R4S，root@192.168.100.1，Jenkins 经 r4s-ssh-key） | Pre-prod（Mac 本机） |
|---|---|---|
| 数据库 | `noda_prod` | `noda_preprod` |
| 站点 | `*.noda.co.nz` | `*-preprod.noda.co.nz` |
| nginx | `noda-static-prod`（conf.d/*.conf） | `preprod-noda-static`（liuyao-local.conf，模板为 liuyao-local.conf.example，改后 cp/同步并 force-recreate） |
| 桶 | R4S seaweedfs `noda-static` | Mac seaweedfs-stg `noda-static` |

## 常见问题
- **发布后页面没更新**：① CF CDN 缓存（HTML 短缓存 5-15 分钟）② `NEXT_PUBLIC_*` 变更需重新构建+发布静态站 ③ 浏览器强刷
- **登录异常**：认证在 Go authapi（:3004），会话在 `auth_sessions` 表；Google OAuth PKCE 直连，回调域名须在 Google Console 白名单
- **cron 任务**：唯一 scheduler 在 `noda-jobs-prod:3016`（`docker exec noda-jobs-prod wget -qO- 127.0.0.1:3016/status`）；admin cronjobs 页经 adminapi cron-pull 直连该端口

## CF 区级 UA 过滤（2026-10-03 来源定案）
- prod 五站对 `Python-urllib/*` UA 返回 **403，配置在 Cloudflare 面板**（区级
  WAF/僵尸程序过滤，人工配置——noda-infra 仓库无此规则、noda-static-prod nginx
  conf 无、CF_API_TOKEN 仅 Cache Purge 权限读不到防火墙规则）。GSC 验证爬虫
  CF 默认豁免不受影响。**自动化探针一律带浏览器 UA**。preprod 无 CF 代理不受
  拦。若要规则代码化需新建含 Zone.WAF Edit 权限的 CF token（待用户拍板）。
