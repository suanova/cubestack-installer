#!/usr/bin/env python3
"""平台数据 PVC 分类器。

输入: kubectl get pvc -A -o json (stdin)
输出:
  --list-data          每行 ns/name
  --list-protected     每行 ns/name (含 kube-system/registry-pvc)
  --list-data-json     | 分隔: ns, name, storageClassName, accessModes, size, phase
"""
import argparse
import json
import re
import sys

NAME_PATTERNS = (
    re.compile(r"^cuberouter-postgres-"),
    re.compile(r"^cuberouter-redis-"),
    re.compile(r"^cubepilot-api-data$"),
)


def is_data(pvc: dict) -> bool:
    meta = pvc.get("metadata") or {}
    name = meta.get("name") or ""
    labels = meta.get("labels") or {}
    # registry-pvc 是基础设施 PVC, 即使被误打数据标签也不能进入数据分类。
    if meta.get("namespace") == "kube-system" and name == "registry-pvc":
        return False
    if labels.get("cubestack.io/data") == "true":
        return True
    return any(p.match(name) for p in NAME_PATTERNS)


def is_protected(pvc: dict) -> bool:
    meta = pvc.get("metadata") or {}
    if meta.get("namespace") == "kube-system" and meta.get("name") == "registry-pvc":
        return True
    return is_data(pvc)


def rows(doc: dict):
    for pvc in doc.get("items") or []:
        meta = pvc.get("metadata") or {}
        spec = pvc.get("spec") or {}
        status = pvc.get("status") or {}
        yield pvc, meta, spec, status


def main() -> int:
    ap = argparse.ArgumentParser()
    group = ap.add_mutually_exclusive_group(required=True)
    group.add_argument("--list-data", action="store_true")
    group.add_argument("--list-protected", action="store_true")
    group.add_argument("--list-data-json", action="store_true")
    args = ap.parse_args()

    try:
        doc = json.load(sys.stdin)
    except Exception as exc:  # noqa: BLE001 - CLI 边界
        print(f"invalid PVC JSON: {exc}", file=sys.stderr)
        return 1
    if not isinstance(doc, dict) or "items" not in doc:
        print("invalid PVC JSON: missing items[]", file=sys.stderr)
        return 1

    for pvc, meta, spec, status in rows(doc):
        ns, name = meta.get("namespace", ""), meta.get("name", "")
        if args.list_data and is_data(pvc):
            print(f"{ns}/{name}")
        elif args.list_protected and is_protected(pvc):
            print(f"{ns}/{name}")
        elif args.list_data_json and is_data(pvc):
            sc = spec.get("storageClassName") or ""
            am = ",".join(spec.get("accessModes") or [])
            size = ((spec.get("resources") or {}).get("requests") or {}).get("storage") or ""
            phase = status.get("phase") or ""
            print("|".join((ns, name, sc, am, size, phase)))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
