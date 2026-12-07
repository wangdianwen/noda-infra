#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""cf-swjs-cache-rule.py 单元测试（noda-infra#27：/sw.js 旁路边缘缓存规则）

不打真网络：merge_rules（ensure 合并/幂等判定/delete 摘除）纯函数级验证。
运行：pytest deploy/tests/test_cf_swjs_cache_rule.py
"""

import importlib.util
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
MOD_PATH = os.path.join(os.path.dirname(HERE), "cf-swjs-cache-rule.py")


def load_mod():
    spec = importlib.util.spec_from_file_location("cf_swjs_cache_rule", MOD_PATH)
    mod = importlib.util.module_from_spec(spec)
    sys.modules["cf_swjs_cache_rule"] = mod
    spec.loader.exec_module(mod)
    return mod


mod = load_mod()


def other_rule(desc="some-other-cache-rule"):
    return {"id": "r1", "ref": "other", "action": "set_cache_settings",
            "action_parameters": [{"cache": True}],
            "expression": '(http.request.uri.path matches "^/_next/")',
            "description": desc, "enabled": True}


def test_ensure_creates_when_missing():
    rules, ours_before = mod.merge_rules([], mod.DESIRED)
    assert ours_before is False
    assert rules == [mod.DESIRED]
    assert rules[-1]["expression"] == mod.EXPRESSION
    assert rules[-1]["action_parameters"] == [{"cache": False}]


def test_ensure_preserves_other_rules_and_appends_at_tail():
    rules, ours_before = mod.merge_rules([other_rule()], mod.DESIRED)
    assert ours_before is False
    assert [r["ref"] for r in rules] == ["other", mod.RULE_REF]


def test_ensure_idempotent_noop_when_identical():
    existing = [other_rule(), dict(mod.DESIRED, id="r9")]
    rules, ours_before = mod.merge_rules(existing, mod.DESIRED)
    assert ours_before is True
    # 幂等：内容一致 → 原规则对象原样保留（verify 的"符合期望"判定同此口径）
    assert rules == existing


def test_ensure_replaces_drifted_ours():
    drifted = dict(mod.DESIRED, action_parameters=[{"cache": True}], id="r9")
    rules, ours_before = mod.merge_rules([other_rule(), drifted], mod.DESIRED)
    assert ours_before is True
    assert len(rules) == 2
    assert rules[-1]["action_parameters"] == [{"cache": False}]
    assert all(r["ref"] != mod.RULE_REF for r in rules[:-1])


def test_ensure_replaces_ours_when_only_ours_marker_without_ref():
    # description 前缀命中也算 ours（防面板手工重建丢 ref 后删除失联）
    hand = dict(mod.DESIRED, ref=None, id="rX", description=mod.DESC_MARKER + " 手工重建")
    rules, ours_before = mod.merge_rules([hand], mod.DESIRED)
    assert ours_before is True
    assert rules[-1]["ref"] == mod.RULE_REF


def test_delete_removes_only_ours():
    existing = [other_rule(), dict(mod.DESIRED, id="r9")]
    rules, ours_before = mod.merge_rules(existing, None)
    assert ours_before is True
    assert rules == [other_rule()]


def test_delete_noop_when_absent():
    rules, ours_before = mod.merge_rules([other_rule()], None)
    assert ours_before is False
    assert rules == [other_rule()]


def test_delete_cleans_marker_rule_without_ref():
    hand = dict(mod.DESIRED, ref=None, description=mod.DESC_MARKER + " 手工重建")
    rules, ours_before = mod.merge_rules([hand], None)
    assert ours_before is True
    assert rules == []


def test_project_keeps_only_api_write_keys():
    r = dict(mod.DESIRED, id="abc", version="3", last_updated="2026-12-08")
    p = mod.project(r)
    assert set(p) == set(mod.PROJECT_KEYS) - {"id"} | {"id"}
    assert "version" not in p and "last_updated" not in p


def test_expression_matches_only_apex_swjs():
    # 语义锚：精确 apex host + 精确路径；query 串不计入 uri.path（CF 字段语义）
    assert mod.EXPRESSION == \
        '(http.host eq "noda.co.nz" and http.request.uri.path eq "/sw.js")'
