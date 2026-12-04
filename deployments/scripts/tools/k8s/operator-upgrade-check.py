#!/usr/bin/env python3
"""operator-upgrade-check.py — pure extraction/classification for --check-upgrade.

The shell wrapper (operator-upgrade-check.sh) performs all remote kubectl reads and
passes the results here as files.  This module never talks to a cluster and never
writes anything except the optional ``--json-out`` file.

Statuses / exit codes (kept identical to the shell entry point):

    0   CURRENT               current product == target product
    10  UPGRADE_AVAILABLE     same release line, target is newer
    2   BLOCKED               invalid/older target, missing/invalid upgrade-contract
    3   NEEDS_CONFIRMATION    cross-line, current unknown, or DB major change
    5   ERROR                 runtime/parse problem

The JSON schema is intentionally small and stable:

    {"status": "...", "exitCode": 10,
     "current": {"product": "...", "kind": "...", "line": "...",
                 "createdAt": "...", "operatorChart": "...", "source": "..."},
     "target":  {"product": "...", "kind": "...", "line": "...",
                 "createdAt": "...", "operatorChart": "...", "contract": true},
     "reasons": ["..."],
     "db": {"postgresql": {"live": "...", "target": "..."},
            "redis":      {"live": "...", "target": "..."}}}
"""
from __future__ import annotations

import argparse
import datetime
import json
import os
import re
import sys

import yaml

EXIT_CURRENT = 0
EXIT_BLOCKED = 2
EXIT_CONFIRM = 3
EXIT_ERROR = 5
EXIT_UPGRADE = 10

STATUS_BY_EXIT = {
    EXIT_CURRENT: "CURRENT",
    EXIT_UPGRADE: "UPGRADE_AVAILABLE",
    EXIT_BLOCKED: "BLOCKED",
    EXIT_CONFIRM: "NEEDS_CONFIRMATION",
    EXIT_ERROR: "ERROR",
}

_GA_KINDS = {"ga", "release", "stable", "lts"}
_PRE_KINDS = {"snapshot", "daily", "nightly", "rc", "alpha", "beta", "dev", "preview"}
_PRODUCT_RE = re.compile(r"^[vV]?(\d+)\.(\d+)(?:\.(\d+))?(?:[-+](.+))?$")
_DATE_RE = re.compile(r"(?<!\d)(\d{8})(?!\d)")


def _text(value) -> str:
    if value is None:
        return ""
    if isinstance(value, datetime.datetime):
        return value.isoformat()
    return str(value).strip()


def empty_current() -> dict:
    return {
        "product": "",
        "kind": "",
        "line": "",
        "createdAt": "",
        "operatorChart": "",
        "source": "unknown",
    }


def empty_target() -> dict:
    return {
        "product": "",
        "kind": "",
        "line": "",
        "createdAt": "",
        "operatorChart": "",
        "contract": False,
    }


def manifest_fields(doc: dict) -> dict:
    """Extract the shared identity fields from a release.yaml mapping."""
    operator = doc.get("operator") if isinstance(doc.get("operator"), dict) else {}
    chart = operator.get("chart") if isinstance(operator.get("chart"), dict) else {}
    return {
        "product": _text(doc.get("product")),
        "kind": _text(doc.get("kind")),
        "line": _text(doc.get("line")),
        "createdAt": _text(doc.get("created_at") or doc.get("createdAt")),
        "operatorChart": _text(chart.get("version")),
    }


def _load_yaml(path: str):
    with open(path, encoding="utf-8") as fh:
        return yaml.safe_load(fh)


def _load_json(path: str):
    with open(path, encoding="utf-8") as fh:
        return json.load(fh)


def _line_from_product(product: str) -> str:
    match = re.match(r"^[vV]?(\d+)\.(\d+)", product or "")
    if match:
        return f"{match.group(1)}.{match.group(2)}"
    return ""


def _line_key(line: str):
    nums = re.findall(r"\d+", line or "")
    if len(nums) >= 2:
        return (int(nums[0]), int(nums[1]))
    if len(nums) == 1:
        return (int(nums[0]), 0)
    return None


def same_line(current_line: str, target_line: str) -> bool:
    current_key = _line_key(current_line)
    target_key = _line_key(target_line)
    if current_key is not None and target_key is not None:
        return current_key == target_key
    return (current_line or "").strip() == (target_line or "").strip()


def _kind_rank(kind: str):
    normalized = (kind or "").strip().lower()
    if normalized in _GA_KINDS:
        return 3
    if normalized in _PRE_KINDS:
        return 1
    return None


def _natural_key(value: str):
    parts = re.split(r"(\d+)", (value or "").lower())
    return [(0, int(part)) if part.isdigit() else (1, part) for part in parts if part != ""]


def _parse_product(product: str):
    match = _PRODUCT_RE.match((product or "").strip())
    if not match:
        return None
    major, minor, patch, prerelease = match.groups()
    return (int(major), int(minor), int(patch) if patch is not None else None, prerelease)


def _product_date(value: str) -> str:
    match = _DATE_RE.search(value or "")
    return match.group(1) if match else ""


def _compare_parsed(current, target):
    """Compare two _parse_product tuples. None means "cannot decide"."""
    current_main = (current[0], current[1], current[2] if current[2] is not None else -1)
    target_main = (target[0], target[1], target[2] if target[2] is not None else -1)
    if current_main != target_main:
        return 1 if target_main > current_main else -1

    current_pre, target_pre = current[3], target[3]
    if current_pre is None and target_pre is None:
        return 0
    # A final release (no pre-release suffix) is newer than a pre-release of
    # the same major.minor.patch tuple (semver ordering).
    if current_pre is None:
        return -1
    if target_pre is None:
        return 1

    current_date = _product_date(current_pre)
    target_date = _product_date(target_pre)
    if current_date and target_date:
        if current_date != target_date:
            return 1 if target_date > current_date else -1
        # Same date but a different build hash: hashes are not ordered, so let
        # created_at decide (the caller does that when this returns None).
        if current_pre != target_pre:
            return None

    current_key = _natural_key(current_pre)
    target_key = _natural_key(target_pre)
    if current_key == target_key:
        return 0
    return 1 if target_key > current_key else -1


def _parse_time(value: str):
    value = (value or "").strip()
    if not value:
        return None
    if value.endswith("Z"):
        value = value[:-1] + "+00:00"
    try:
        parsed = datetime.datetime.fromisoformat(value)
    except ValueError:
        for fmt in ("%Y-%m-%dT%H:%M:%S%z", "%Y-%m-%dT%H:%M:%S", "%Y-%m-%d"):
            try:
                parsed = datetime.datetime.strptime(value, fmt)
                break
            except ValueError:
                parsed = None
        if parsed is None:
            return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=datetime.timezone.utc)
    return parsed.astimezone(datetime.timezone.utc)


def compare_versions(current: dict, target: dict):
    """Return 1 (target newer), -1 (target older), 0 (same), None (unknown)."""
    current_rank = _kind_rank(current.get("kind", ""))
    target_rank = _kind_rank(target.get("kind", ""))
    if current_rank is not None and target_rank is not None and current_rank != target_rank:
        return 1 if target_rank > current_rank else -1

    current_parsed = _parse_product(current.get("product", ""))
    target_parsed = _parse_product(target.get("product", ""))
    if current_parsed is not None and target_parsed is not None:
        result = _compare_parsed(current_parsed, target_parsed)
    else:
        # Fallback for unusual product strings: date-stamped names compare by
        # date first; other names use natural ordering (same spirit as sort -V).
        current_date = _product_date(current.get("product", ""))
        target_date = _product_date(target.get("product", ""))
        if current_date and target_date and current_date != target_date:
            result = 1 if target_date > current_date else -1
        elif current_date and target_date and current_date == target_date:
            result = None
        else:
            current_key = _natural_key(current.get("product", ""))
            target_key = _natural_key(target.get("product", ""))
            if current_key == target_key:
                result = 0
            else:
                result = 1 if target_key > current_key else -1

    if result is not None:
        return result

    current_time = _parse_time(current.get("createdAt", ""))
    target_time = _parse_time(target.get("createdAt", ""))
    if current_time is not None and target_time is not None and current_time != target_time:
        return 1 if target_time > current_time else -1
    return None


def image_major(ref: str) -> str:
    """Extract the leading numeric major from an image ref or bare tag."""
    ref = (ref or "").strip()
    ref = ref.split("@", 1)[0]
    if "/" in ref or ":" in ref:
        last = ref.rsplit("/", 1)[-1]
        if ":" not in last:
            return ""
        tag = last.rsplit(":", 1)[1]
    else:
        tag = ref
    if tag.startswith("v") or tag.startswith("V"):
        tag = tag[1:]
    match = re.match(r"(\d+)", tag)
    return match.group(1) if match else ""


def _read_env_value(path: str, key: str) -> str:
    pattern = re.compile(r"^[ \t]*" + re.escape(key) + r"[ \t]*=[ \t]*(.*)$")
    with open(path, encoding="utf-8") as fh:
        for line in fh:
            match = pattern.match(line)
            if not match:
                continue
            value = match.group(1).strip()
            if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
                value = value[1:-1]
            else:
                value = value.split("#", 1)[0].strip()
            return value
    return ""


def _read_release_version(path: str) -> str:
    return _read_env_value(path, "RELEASE_VERSION")


def read_contract(modules_dir: str):
    """Return (ok, reason). Mirrors operator-upgrade-preflight.sh messaging."""
    if not modules_dir:
        return False, "目标版本树未实现 Phase 1 upgrade 契约: 无法确定 modules 目录"
    marker = os.path.join(modules_dir, "upgrade-contract")
    if not os.path.isfile(marker):
        return False, f"目标版本树未实现 Phase 1 upgrade 契约: {marker} 不存在"
    try:
        with open(marker, encoding="utf-8") as fh:
            lines = fh.read().splitlines()
    except OSError as exc:
        return False, f"目标版本树 upgrade 契约不可读: {marker}({exc})"
    if any(line.strip() == "version=1" for line in lines):
        return True, ""
    return False, f"目标版本树未实现 Phase 1 upgrade 契约: {marker} 缺少 version=1"


def target_images(doc):
    """Return (tags, problems). Malformed shapes are target-blocking problems."""
    tags = tags_empty()
    problems = []
    if not isinstance(doc, dict):
        return tags, ["目标 release.yaml 不是 YAML mapping"]
    components = doc.get("components")
    if components is None:
        return tags, problems
    if not isinstance(components, dict):
        return tags, ["目标 release.yaml 的 components 不是 mapping"]
    cuberouter = components.get("cuberouter")
    if cuberouter is None:
        return tags, problems
    if not isinstance(cuberouter, dict):
        return tags, ["目标 release.yaml 的 components.cuberouter 不是 mapping"]
    images = cuberouter.get("images")
    if images is None:
        return tags, problems
    if not isinstance(images, list):
        return tags, ["目标 release.yaml 的 components.cuberouter.images 不是 list"]
    for index, entry in enumerate(images):
        if not isinstance(entry, dict):
            problems.append(
                "目标 release.yaml 的 components.cuberouter.images"
                f"[{index}] 不是 mapping"
            )
            continue
        name = _text(entry.get("name"))
        if name in ("postgresql", "redis"):
            tags[name] = _text(entry.get("tag"))
    return tags, problems


def parse_target(manifest_path: str, env_path: str, modules_dir: str, to_release: str):
    target = empty_target()
    blocked = []
    warnings = []

    if not manifest_path or not os.path.isfile(manifest_path):
        blocked.append(f"目标 release.yaml 不存在: {manifest_path or '<未指定>'}")
        contract_ok, contract_reason = read_contract(modules_dir)
        target["contract"] = contract_ok
        if contract_reason:
            blocked.append(contract_reason)
        return target, tags_empty(), blocked, warnings

    try:
        doc = _load_yaml(manifest_path)
    except (OSError, yaml.YAMLError) as exc:
        blocked.append(f"目标 release.yaml 无法解析: {manifest_path}({exc})")
        doc = None

    if doc is not None:
        if not isinstance(doc, dict):
            blocked.append(f"目标 release.yaml 不是 YAML mapping: {manifest_path}")
        else:
            target.update(manifest_fields(doc))
            if not target["product"]:
                blocked.append(f"目标 release.yaml 缺少 product: {manifest_path}")
            if not target["line"]:
                target["line"] = _line_from_product(target["product"])
            if not target["line"]:
                blocked.append("目标 release.yaml 缺少 line 且无法从 product 推导")
            if not target["operatorChart"]:
                warnings.append("目标 release.yaml 缺少 operator.chart.version")
            if not target["createdAt"]:
                warnings.append("目标 release.yaml 缺少 created_at")
            if not target["kind"]:
                warnings.append("目标 release.yaml 缺少 kind")

    release_version = ""
    kubespray_version = ""
    if not env_path or not os.path.isfile(env_path):
        blocked.append(f"目标 release.env 不存在: {env_path or '<未指定>'}")
    else:
        try:
            release_version = _read_release_version(env_path)
            kubespray_version = _read_env_value(env_path, "KUBESPRAY_VERSION")
        except OSError as exc:
            blocked.append(f"目标 release.env 不可读: {env_path}({exc})")
        if not release_version:
            blocked.append(f"目标 release.env 缺少 RELEASE_VERSION: {env_path}")
        elif target["product"] and release_version != target["product"]:
            warnings.append(
                f"release.yaml product({target['product']}) 与 release.env "
                f"RELEASE_VERSION({release_version}) 不一致; 以 release.yaml 为准"
            )
        if not kubespray_version:
            blocked.append(
                f"目标 release.env 缺少 KUBESPRAY_VERSION: {env_path}"
                "(目标版本树不完整)"
            )

    if to_release:
        if not release_version:
            blocked.append(f"--to-release={to_release} 但目标 release.env 无 RELEASE_VERSION")
        elif to_release != release_version:
            blocked.append(
                f"--to-release={to_release} 与版本树 release.env "
                f"RELEASE_VERSION={release_version} 不一致"
            )

    contract_ok, contract_reason = read_contract(modules_dir)
    target["contract"] = contract_ok
    if contract_reason:
        blocked.append(contract_reason)

    if doc is None:
        tags = tags_empty()
    else:
        tags, image_problems = target_images(doc)
        blocked.extend(image_problems)
    return target, tags, blocked, warnings


def tags_empty() -> dict:
    return {"postgresql": "", "redis": ""}


def parse_current(csc_path: str, csc_rc: int, cm_path: str, cm_rc: int):
    """Extract current release identity from CSC + release ConfigMap."""
    current = empty_current()
    unknown = []
    runtime = []

    if csc_rc != 0:
        runtime.append(f"无法读取 CubeStackCluster(kubectl get csc, rc={csc_rc})")
        return current, unknown, runtime
    if not csc_path or not os.path.isfile(csc_path):
        runtime.append("CubeStackCluster 查询结果缺失")
        return current, unknown, runtime
    try:
        csc = _load_json(csc_path)
    except (OSError, ValueError) as exc:
        runtime.append(f"CubeStackCluster JSON 解析失败: {exc}")
        return current, unknown, runtime

    items = csc.get("items") if isinstance(csc, dict) else None
    if not isinstance(items, list):
        runtime.append("CubeStackCluster JSON 缺少 items 列表")
        return current, unknown, runtime
    if len(items) != 1:
        unknown.append(f"期望恰好 1 个 CubeStackCluster, 实际 {len(items)}; 当前版本未知")
        return current, unknown, runtime

    spec = items[0].get("spec") if isinstance(items[0], dict) else None
    release_ref = ((spec or {}).get("releaseRef") or {}) if isinstance(spec, dict) else {}
    ref_name = _text(release_ref.get("name")) if isinstance(release_ref, dict) else ""
    if not ref_name:
        unknown.append("CubeStackCluster 未设置 spec.releaseRef.name(旧安装/未知版本)")
        return current, unknown, runtime

    if cm_rc != 0:
        if cm_rc == 255:
            runtime.append(f"读取 release ConfigMap 时 SSH 连接失败(rc=255): {ref_name}")
        else:
            unknown.append(f"release ConfigMap 不可读(rc={cm_rc}): {ref_name}")
        return current, unknown, runtime
    if not cm_path or not os.path.isfile(cm_path):
        unknown.append(f"release ConfigMap 查询结果缺失: {ref_name}")
        return current, unknown, runtime
    try:
        cm = _load_json(cm_path)
    except (OSError, ValueError) as exc:
        runtime.append(f"release ConfigMap JSON 解析失败: {ref_name}({exc})")
        return current, unknown, runtime

    data = cm.get("data") if isinstance(cm, dict) else None
    manifest_text = data.get("release.yaml") if isinstance(data, dict) else None
    if not isinstance(manifest_text, str) or not manifest_text.strip():
        unknown.append(f"release ConfigMap 缺少 data[\"release.yaml\"]: {ref_name}")
        return current, unknown, runtime
    try:
        doc = yaml.safe_load(manifest_text)
    except yaml.YAMLError as exc:
        unknown.append(f"release ConfigMap 中的 release.yaml 无法解析: {ref_name}({exc})")
        return current, unknown, runtime
    if not isinstance(doc, dict):
        unknown.append(f"release ConfigMap 中的 release.yaml 不是 YAML mapping: {ref_name}")
        return current, unknown, runtime

    current.update(manifest_fields(doc))
    if not current["product"]:
        unknown.append(f"当前 release.yaml 缺少 product: {ref_name}")
        return current, unknown, runtime
    if not current["line"]:
        current["line"] = _line_from_product(current["product"])
    if not current["line"]:
        unknown.append(f"当前 release.yaml 缺少 line 且无法从 product 推导: {ref_name}")
        return current, unknown, runtime
    current["source"] = "csc-releaseRef"
    return current, unknown, runtime


def _live_db_images(path: str, rc: int, kind: str, label: str):
    """Return (images, reason). DB data is report-only; failures never block."""
    if rc != 0:
        return [], f"无法读取 {label} 列表(rc={rc}); DB major 未判定"
    if not path or not os.path.isfile(path):
        return [], f"{label} 查询结果缺失; DB major 未判定"
    try:
        doc = _load_json(path)
    except (OSError, ValueError) as exc:
        return [], f"{label} JSON 解析失败({exc}); DB major 未判定"
    items = doc.get("items") if isinstance(doc, dict) else None
    if not isinstance(items, list):
        return [], f"{label} JSON 缺少 items 列表; DB major 未判定"
    images = []
    for item in items:
        if not isinstance(item, dict):
            continue
        spec = item.get("spec") if isinstance(item.get("spec"), dict) else {}
        if kind == "pg":
            image = spec.get("imageName")
        else:
            kubernetes_config = spec.get("kubernetesConfig") if isinstance(spec.get("kubernetesConfig"), dict) else {}
            image = kubernetes_config.get("image")
        image = _text(image)
        if image:
            images.append(image)
    return images, ""


def evaluate_db(pg_path: str, pg_rc: int, redis_path: str, redis_rc: int, target_tags: dict):
    """Return (db_json, major_changes, warnings)."""
    pg_images, pg_reason = _live_db_images(pg_path, pg_rc, "pg", "CNPG Cluster")
    redis_images, redis_reason = _live_db_images(redis_path, redis_rc, "redis", "RedisReplication")

    db = {
        "postgresql": {
            "live": ",".join(sorted(set(pg_images))),
            "target": _text(target_tags.get("postgresql", "")),
        },
        "redis": {
            "live": ",".join(sorted(set(redis_images))),
            "target": _text(target_tags.get("redis", "")),
        },
    }
    warnings = [reason for reason in (pg_reason, redis_reason) if reason]
    changes = []

    for key, label, images in (
        ("postgresql", "PostgreSQL", pg_images),
        ("redis", "Redis", redis_images),
    ):
        target_tag = db[key]["target"]
        target_major = image_major(target_tag) if target_tag else ""
        if not target_major:
            if target_tag:
                warnings.append(f"无法解析目标 {label} tag major: {target_tag}; DB major 未判定")
            else:
                warnings.append(
                    f"release.yaml 缺少 cuberouter:{key} 镜像 tag; DB major 未判定"
                )
            continue
        live_majors = set()
        for image in images:
            major = image_major(image)
            if not major:
                warnings.append(f"无法解析活体 {label} 镜像 major: {image}")
            else:
                live_majors.add(major)
        different = sorted(major for major in live_majors if major != target_major)
        if different:
            changes.append(f"{label} {','.join(different)}->{target_major}")

    return db, changes, warnings


def classify(args) -> dict:
    target, target_tags, target_blocked, target_warnings = parse_target(
        args.manifest, args.release_env, args.modules_dir, args.to_release
    )
    current, current_unknown, current_runtime = parse_current(
        args.csc, args.csc_rc, args.cm, args.cm_rc
    )
    runtime_errors = list(args.runtime_error or []) + current_runtime

    db, db_changes, db_warnings = evaluate_db(
        args.pg, args.pg_rc, args.redis, args.redis_rc, target_tags
    )

    reasons = []
    if runtime_errors:
        status, exit_code = "ERROR", EXIT_ERROR
        reasons.extend(runtime_errors)
    elif target_blocked:
        status, exit_code = "BLOCKED", EXIT_BLOCKED
        reasons.extend(target_blocked)
        if current_unknown:
            reasons.extend(current_unknown)
    elif current_unknown:
        status, exit_code = "NEEDS_CONFIRMATION", EXIT_CONFIRM
        reasons.extend(current_unknown)
    elif current["product"] == target["product"]:
        status, exit_code = "CURRENT", EXIT_CURRENT
        reasons.append(f"当前版本与目标版本一致: {current['product']}")
    elif not same_line(current["line"], target["line"]):
        status, exit_code = "NEEDS_CONFIRMATION", EXIT_CONFIRM
        reasons.append(
            f"跨 release line: {current['line'] or '<未知>'} -> "
            f"{target['line'] or '<未知>'}(需人工确认升级路径)"
        )
    else:
        order = compare_versions(current, target)
        if order == 0:
            status, exit_code = "CURRENT", EXIT_CURRENT
            reasons.append(
                "当前版本与目标版本语义一致: "
                f"{current['product']} == {target['product']}"
            )
        elif order == -1:
            status, exit_code = "BLOCKED", EXIT_BLOCKED
            reasons.append(
                f"目标版本更旧: {current['product']} -> {target['product']}"
            )
        elif order is None:
            status, exit_code = "BLOCKED", EXIT_BLOCKED
            reasons.append(
                "无法确定目标版本是否比当前版本更新: "
                f"{current['product']} -> {target['product']}"
            )
        else:
            if db_changes:
                status, exit_code = "NEEDS_CONFIRMATION", EXIT_CONFIRM
            else:
                status, exit_code = "UPGRADE_AVAILABLE", EXIT_UPGRADE
            reasons.append(
                f"目标版本同 line({target['line']})且更新: "
                f"{current['product']} -> {target['product']}"
            )

    reasons.extend(target_warnings)
    reasons.extend(db_warnings)
    for change in db_changes:
        reasons.append(
            f"DB major 变化: {change}(需人工确认; 升级需 --allow-db-major-upgrade 与独立 runbook)"
        )
    if status == "CURRENT" and db_changes:
        # Nothing to upgrade, so keep CURRENT; the DB drift is still reported.
        reasons.append("注意: 当前产品版本未变, 但活体 DB major 与目标清单不一致")

    return {
        "status": status,
        "exitCode": exit_code,
        "current": current,
        "target": target,
        "reasons": reasons,
        "db": db,
    }


def render_human(result: dict, target_root: str) -> str:
    current = result["current"]
    target = result["target"]

    def value(item: dict, key: str) -> str:
        return item.get(key) or "<未知>"

    lines = ["==== CubeStack 升级检查(只读) ===="]
    if current.get("source") == "csc-releaseRef":
        lines.append("当前集群(来源: csc-releaseRef):")
        lines.append(f"  product:         {value(current, 'product')}")
        lines.append(f"  kind:            {value(current, 'kind')}")
        lines.append(f"  line:            {value(current, 'line')}")
        lines.append(f"  created_at:      {value(current, 'createdAt')}")
        lines.append(f"  operator.chart:  {value(current, 'operatorChart')}")
    else:
        lines.append("当前集群: 无法从集群确定版本(见下方原因)")
    lines.append(f"目标版本树: {target_root or '<未指定>'}")
    lines.append(f"  product:         {value(target, 'product')}")
    lines.append(f"  kind:            {value(target, 'kind')}")
    lines.append(f"  line:            {value(target, 'line')}")
    lines.append(f"  created_at:      {value(target, 'createdAt')}")
    lines.append(f"  operator.chart:  {value(target, 'operatorChart')}")
    lines.append(f"  upgrade-contract: {'yes' if target.get('contract') else 'no'}")
    lines.append("数据库 major(仅报告):")
    for key, label in (("postgresql", "postgresql"), ("redis", "redis")):
        entry = result["db"].get(key) or {}
        lines.append(
            f"  {label}: live={entry.get('live') or '<未知>'} "
            f"target={entry.get('target') or '<未知>'}"
        )
    lines.append(f"状态: {result['status']} (exit {result['exitCode']})")
    if result["reasons"]:
        lines.append("原因:")
        for reason in result["reasons"]:
            lines.append(f"  - {reason}")
    return "\n".join(lines)


def cmd_release_ref(args) -> int:
    try:
        csc = _load_json(args.csc)
    except (OSError, ValueError) as exc:
        sys.stderr.write(f"operator-upgrade-check: 无法解析 CSC JSON({exc})\n")
        return EXIT_ERROR
    items = csc.get("items") if isinstance(csc, dict) else None
    if not isinstance(items, list) or len(items) != 1:
        return 0
    spec = items[0].get("spec") if isinstance(items[0], dict) else None
    release_ref = (spec or {}).get("releaseRef") if isinstance(spec, dict) else None
    name = _text(release_ref.get("name")) if isinstance(release_ref, dict) else ""
    if name:
        print(name)
    return 0


def cmd_classify(args) -> int:
    result = classify(args)
    text = json.dumps(result, ensure_ascii=False, indent=2)

    if args.json_out:
        try:
            with open(args.json_out, "w", encoding="utf-8") as fh:
                fh.write(text + "\n")
        except OSError as exc:
            sys.stderr.write(f"operator-upgrade-check: 无法写入 {args.json_out}({exc})\n")
            return EXIT_ERROR

    if args.human:
        print(render_human(result, args.target_root))
    else:
        print(text)
    return int(result["exitCode"])


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="CubeStack read-only upgrade check helper")
    sub = parser.add_subparsers(dest="command", required=True)

    release_ref = sub.add_parser("release-ref", help="print spec.releaseRef.name from CSC JSON")
    release_ref.add_argument("--csc", required=True)
    release_ref.set_defaults(func=cmd_release_ref)

    classify_parser = sub.add_parser("classify", help="classify current vs target")
    classify_parser.add_argument("--csc", default="")
    classify_parser.add_argument("--csc-rc", type=int, default=0)
    classify_parser.add_argument("--cm", default="")
    classify_parser.add_argument("--cm-rc", type=int, default=-1)
    classify_parser.add_argument("--manifest", default="")
    classify_parser.add_argument("--release-env", default="")
    classify_parser.add_argument("--modules-dir", default="")
    classify_parser.add_argument("--pg", default="")
    classify_parser.add_argument("--pg-rc", type=int, default=0)
    classify_parser.add_argument("--redis", default="")
    classify_parser.add_argument("--redis-rc", type=int, default=0)
    classify_parser.add_argument("--to-release", default="")
    classify_parser.add_argument("--runtime-error", action="append", default=[])
    classify_parser.add_argument("--target-root", default="")
    classify_parser.add_argument("--human", action="store_true")
    classify_parser.add_argument("--json-out", default="")
    classify_parser.set_defaults(func=cmd_classify)
    return parser


def main(argv=None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return int(args.func(args))
    except Exception as exc:  # pragma: no cover - defensive: shell maps to rc 5
        sys.stderr.write(f"operator-upgrade-check: 内部错误: {exc}\n")
        return EXIT_ERROR


if __name__ == "__main__":
    sys.exit(main())
