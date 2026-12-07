#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""cf-swjs-cache-rule.py — noda zone Cache Rule：/sw.js 旁路边缘缓存（noda-infra#27）

## 背景（2026-12-07 诊断，诊断链路全文见 cf-custom-rules.md 对应日志段）

origin nginx 对 /sw.js 的下发是对的：apex 块 location / → seaweedfs-nearby-static
snippet → `add_header Cache-Control $nearby_cache_control`（nearby.map.conf default
分支 = "no-cache"，preprod 实测 200 + Cache-Control: no-cache，ETag 与 prod 一致）。
但 .js 在 Cloudflare 默认可边缘缓存扩展名列表内（无需 Cache Everything）——
CF 边缘存储后按 zone Browser Cache TTL（默认 4h=14400）改写**浏览器侧**的
Cache-Control（origin 头不含 max-age 时被默认值覆盖；对照实验：/_next/static/*
origin 带 max-age=31536000 原样透传 HIT，sw.js origin no-cache → 浏览器收到
max-age=14400、cf-cache-status: REVALIDATED）。

后果：浏览器 4h 内直接用本地缓存的 sw.js 副本、不发任何请求 → SW 新版本发布后
最长 4h 才开始被更新检查（叠加 SW 24h 硬上限前用户可能滞留旧 SW），拖慢
noda-apps#566 修复（去 4s 导航超时）到达全部用户的速度。

## 修法

zone `http_request_cache_settings` 阶段单条 Cache Rule（bypass）：
    expression: (http.host eq "noda.co.nz" and http.request.uri.path eq "/sw.js")
    action:     set_cache_settings，action_parameters: [{"cache": false}]
旁路后 CF 不缓存该路径，origin 的 `Cache-Control: no-cache` 原样到浏览器
（cf-cache-status: DYNAMIC，与 HTML 同路径）→ 浏览器每次导航回源校验 SW 脚本，
发版即时换代。sw.js ~7KB，逐次回源负载可忽略；仅匹配精确路径，其余静态资源
（含 /_next/* 一年 immutable、/images/*）缓存策略零影响。

## 用法（token：环境变量 CF_API_TOKEN > doppler noda/prd 的 CF_CACHE_API_TOKEN
（缓存规则专用，权限 Zone.Cache Rules:Edit + Zone:Read，**待建**）> 既有
CF_BAN_API_TOKEN。注意：CF_BAN_API_TOKEN 仅 WAF 域授权，对 cache 阶段 403
（2026-12-08 实证）——建好 CF_CACHE_API_TOKEN 前走面板路径，runbook 见
cf-custom-rules.md）

    python3 cf-swjs-cache-rule.py verify          # 只读：列出现有 cache 规则与本规则状态
    python3 cf-swjs-cache-rule.py ensure          # 建/更新本规则（幂等，保留他规则）
    python3 cf-swjs-cache-rule.py ensure --dry-run
    python3 cf-swjs-cache-rule.py delete          # 回滚：仅移除本规则

改完线上核验（#27 验收门）：
    curl -sI https://noda.co.nz/sw.js | grep -iE 'cache-control|cf-cache-status'
    → 期望 cache-control: no-cache 且 cf-cache-status: DYNAMIC（改前 14400/REVALIDATED）
"""

import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.request

API = "https://api.cloudflare.com/client/v4"
ENV_FILE = "/etc/noda/ip-ban.env"  # DOPPLER_SERVICE_TOKEN（与 ip-ban.py 同源）
ZONE_NAME = "noda.co.nz"
PHASE = "http_request_cache_settings"
DESC_MARKER = "swjs-cache-bypass"  # 定位/守护本规则的 description 前缀（勿漂移，同 UA_MARKER 约定）
RULE_REF = "swjs-cache-bypass"

DRY_RUN = "--dry-run" in sys.argv

# 期望规则（project() 之外的 id/version 等 API 回显字段不参与对比/回写）
EXPRESSION = '(http.host eq "%s" and http.request.uri.path eq "/sw.js")' % ZONE_NAME
DESIRED = {
    "ref": RULE_REF,
    "action": "set_cache_settings",
    "action_parameters": [{"cache": False}],
    "expression": EXPRESSION,
    "description": (DESC_MARKER + "（noda-infra#27）：/sw.js 旁路边缘缓存——"
                    "origin no-cache 免被默认 Browser Cache TTL(4h) 改写，保 SW 发版即时换代"),
    "enabled": True,
}
PROJECT_KEYS = ("id", "ref", "action", "action_parameters",
                "expression", "description", "enabled")


def log(msg):
    print(time.strftime("%F %T"), msg, flush=True)


def env_settings():
    """读 ENV_FILE 的 KEY=VALUE（同 ip-ban.py；不存在返回空）"""
    out = {}
    if os.path.exists(ENV_FILE):
        with open(ENV_FILE) as f:
            for line in f:
                m = re.match(r"([A-Z][A-Z0-9_]*)=(.*)", line.strip())
                if m:
                    out[m.group(1)] = m.group(2).strip().strip('"').strip("'")
    return out


def http_json(url, token, method="GET", body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method)
    req.add_header("Authorization", "Bearer " + token)
    req.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(req, timeout=30) as resp:
        return json.loads(resp.read().decode())


def load_cf_token():
    """token 优先级（2026-12-08 实证 CF_BAN_API_TOKEN 仅 WAF 域授权——对
    cache_settings 阶段 GET 直接 403）：环境变量 CF_API_TOKEN > doppler
    CF_CACHE_API_TOKEN（缓存规则专用 token，待建，权限 Zone.Cache Rules:Edit
    + Zone:Read）> 既有 CF_BAN_API_TOKEN（r4s env 文件 / doppler CLI）。"""
    candidates = [os.environ.get("CF_API_TOKEN", "").strip()]
    for secret in ("CF_CACHE_API_TOKEN", "CF_BAN_API_TOKEN"):
        if env_settings().get("DOPPLER_SERVICE_TOKEN"):
            r = http_json("https://api.doppler.com/v3/configs/config/secret"
                          "?project=noda&config=prd&name=" + secret,
                          env_settings()["DOPPLER_SERVICE_TOKEN"])
            candidates.append((r.get("value") or {}).get("computed", ""))
        else:
            r = subprocess.run(
                ["doppler", "secrets", "get", secret,
                 "--project", "noda", "--config", "prd", "--plain"],
                capture_output=True, text=True, timeout=30)
            candidates.append((r.stdout or "").strip())
    tok = next((t for t in candidates if t.startswith("cfat_")), "")
    if not tok:
        raise RuntimeError("CF token 解析失败（env / CF_API_TOKEN / doppler 均未取得）")
    return tok


def resolve_zone_id(cf):
    r = http_json("%s/zones?name=%s" % (API, ZONE_NAME), cf)
    if not r.get("success") or not r.get("result"):
        raise RuntimeError("zone %s 不可达: %s" % (ZONE_NAME, r.get("errors")))
    return r["result"][0]["id"]


def entrypoint_url(zone_id):
    return "%s/zones/%s/rulesets/phases/%s/entrypoint" % (API, zone_id, PHASE)


def get_rules(cf, zone_id):
    """404 = 该 zone 此 phase 尚无 entrypoint ruleset，返回空列表（同 ip-ban.py；
    随后的 PUT 自动创建）。403 = token 缺 Cache Rules 授权（CF_BAN_API_TOKEN
    即此状态），报可行动错误。"""
    try:
        r = http_json(entrypoint_url(zone_id), cf)
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return []
        if e.code == 403:
            raise RuntimeError(
                "token 对 %s 阶段无授权（403）——需 Zone.Cache Rules:Edit + "
                "Zone:Read 的 token（doppler 建 CF_CACHE_API_TOKEN，或面板手工建规则，"
                "runbook 见 cf-custom-rules.md）" % PHASE) from e
        raise
    if not r.get("success"):
        raise RuntimeError("CF get: %s" % r.get("errors"))
    return r["result"]["rules"] or []


def project(rule):
    return {k: rule[k] for k in PROJECT_KEYS if k in rule}


def put_rules(cf, zone_id, rules):
    if DRY_RUN:
        log("dry-run: skip PUT (%d rules)" % len(rules))
        return None
    r = http_json(entrypoint_url(zone_id), cf, method="PUT",
                  body={"rules": [project(x) for x in rules]})
    if not r.get("success"):
        raise RuntimeError("CF put: %s" % r.get("errors"))
    return r


def _is_ours(rule):
    return str(rule.get("description", "")).startswith(DESC_MARKER) \
        or rule.get("ref") == RULE_REF


def merge_rules(existing, desired=None):
    """合并语义（纯函数，单测覆盖）：
    - ensure（desired 非 None）：保留他规则（cache 规则 first-match-wins，本规则
      精确路径匹配、与任何宽规则不冲突，稳定排尾），替换/追加本规则；
    - delete（desired=None）：仅摘除本规则。
    返回 (rules, ours_before)——ours_before 标记改动前是否存在本规则（幂等判定用）。
    """
    others = [r for r in existing if not _is_ours(r)]
    ours = [r for r in existing if _is_ours(r)]
    if desired is None:
        return others, bool(ours)
    # 本规则已存在且逐字段一致 → 原样返回（幂等 no-op，不空转 PUT）
    if ours and project(ours[-1]) == project(dict(ours[-1], **desired)):
        return others + [ours[-1]], True
    return others + [desired], bool(ours)


def cmd_verify(cf, zid):
    existing = get_rules(cf, zid)
    log("zone=%s phase=%s 现有 %d 条规则" % (ZONE_NAME, PHASE, len(existing)))
    for r in existing:
        log("  - %s | action=%s | enabled=%s | %s"
            % (r.get("description", "")[:60], r.get("action"),
               r.get("enabled"), r.get("expression")))
    ours = [r for r in existing if _is_ours(r)]
    if not ours:
        log("本规则缺失 → 需 ensure")
    else:
        want = project(dict(ours[0], **DESIRED))
        ok = project(ours[0]) == want
        log("本规则 %s（%s）"
            % ("符合期望" if ok else "漂移（与期望不一致，需 ensure 拉回）",
               "id=%s" % ours[0].get("id")))
    log('线上核验：curl -sI https://%s/sw.js | grep -iE "cache-control|cf-cache-status"'
        " → 期望 no-cache / DYNAMIC" % ZONE_NAME)
    return 0


def cmd_ensure(cf, zid):
    existing = get_rules(cf, zid)
    log("zone=%s phase=%s 现有 %d 条规则" % (ZONE_NAME, PHASE, len(existing)))
    rules, ours_before = merge_rules(existing, DESIRED)
    if ours_before and rules == existing:
        log("本规则已符合期望，幂等 no-op")
        return 0
    others = len([r for r in existing if not _is_ours(r)])
    if ours_before:
        log("本规则漂移 → 拉回期望（保留 %d 条他规则）" % others)
    else:
        log("本规则缺失 → 新建（保留 %d 条他规则）" % others)
    put_rules(cf, zid, rules)
    log("done%s" % ("（dry-run 未回写）" if DRY_RUN else ""))
    return 0


def cmd_delete(cf, zid):
    existing = get_rules(cf, zid)
    rules, ours_before = merge_rules(existing, None)
    if not ours_before:
        log("本规则不存在，幂等 no-op")
        return 0
    log("移除本规则（保留 %d 条他规则）" % len(rules))
    put_rules(cf, zid, rules)
    log("done%s" % ("（dry-run 未回写）" if DRY_RUN else ""))
    return 0


def main():
    cmd = next((a for a in sys.argv[1:] if not a.startswith("-")), None)
    if cmd not in ("verify", "ensure", "delete"):
        print(__doc__)
        return 1
    try:
        cf = load_cf_token()
        zid = resolve_zone_id(cf)
        return {"verify": cmd_verify, "ensure": cmd_ensure,
                "delete": cmd_delete}[cmd](cf, zid)
    except RuntimeError as e:
        log("fail: %s" % e)
        return 2


if __name__ == "__main__":
    sys.exit(main())
