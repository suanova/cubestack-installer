#!/usr/bin/env python3
"""Validate installer inputs for operator-managed CubeStack auth.

This is intentionally a local, self-contained check: the public installer must
fail before the version-tree platform layer starts rendering the operator CR.
The helper canonicalizes the Keycloak service URL and prints three tab-separated
values for the shell wrapper:

    <canonical-keycloak-url>\t<gateway-path>\t<issuer>\t<realm>

The gateway path is derived from the URL path so the Keycloak hostname and the
operator's ``gateway.path`` cannot drift apart. The IAM issuer is derived from
the same base URL and realm.
"""

from __future__ import annotations

import argparse
import ipaddress
import re
import sys
from urllib.parse import urlsplit, urlunsplit

REALM_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*\Z")
PATH_RE = re.compile(r"/[A-Za-z0-9._~/-]*\Z")
HOST_LABEL_RE = re.compile(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\Z")


def fail(message: str) -> int:
    print(f"认证配置错误: {message}", file=sys.stderr)
    return 1


def parse_authority(netloc: str) -> tuple[str, str]:
    """Return validated host (unbracketed) and canonical host[:port] authority."""
    if not netloc or "@" in netloc:
        raise ValueError("CUBESTACK_AUTH_EXTERNAL_URL 的主机/端口格式非法")

    if netloc.startswith("["):
        match = re.fullmatch(r"\[([0-9A-Fa-f:.]+)\](?::([0-9]+))?", netloc)
        if not match:
            raise ValueError("CUBESTACK_AUTH_EXTERNAL_URL 的 IPv6 主机/端口格式非法")
        host = match.group(1).lower()
        port_text = match.group(2)
        try:
            ipaddress.IPv6Address(host)
        except ValueError as exc:
            raise ValueError("CUBESTACK_AUTH_EXTERNAL_URL 的 IPv6 地址非法") from exc
        host_display = f"[{host}]"
    else:
        if ":" in netloc:
            host_part, _, port_text = netloc.rpartition(":")
            if ":" in host_part or not port_text:
                raise ValueError("CUBESTACK_AUTH_EXTERNAL_URL 的主机/端口格式非法")
        else:
            host_part, port_text = netloc, None
        host = host_part.lower().rstrip(".")
        if not host or len(host) > 253:
            raise ValueError("CUBESTACK_AUTH_EXTERNAL_URL 的主机名非法")
        labels = host.split(".")
        if any(
            not label or len(label) > 63 or not HOST_LABEL_RE.fullmatch(label)
            for label in labels
        ):
            raise ValueError("CUBESTACK_AUTH_EXTERNAL_URL 的主机名非法")
        host_display = host

    port = None
    if port_text is not None:
        if not port_text.isdigit():
            raise ValueError("CUBESTACK_AUTH_EXTERNAL_URL 的端口必须是数字")
        port = int(port_text)
        if port < 1 or port > 65535:
            raise ValueError("CUBESTACK_AUTH_EXTERNAL_URL 的端口必须在 1-65535 之间")

    canonical_netloc = host_display if port is None else f"{host_display}:{port}"
    return host, canonical_netloc


def validate_url(raw: str) -> tuple[str, str, str]:
    url = raw.strip()
    if not url:
        raise ValueError("CUBESTACK_AUTH_EXTERNAL_URL 不能为空")

    try:
        parts = urlsplit(url)
    except ValueError as exc:
        raise ValueError(f"CUBESTACK_AUTH_EXTERNAL_URL 无法解析: {exc}") from exc

    if parts.scheme != "https":
        raise ValueError("CUBESTACK_AUTH_EXTERNAL_URL 必须使用 https://")
    if parts.username is not None or parts.password is not None:
        raise ValueError("CUBESTACK_AUTH_EXTERNAL_URL 不能包含用户名或密码")
    if parts.query or parts.fragment:
        raise ValueError("CUBESTACK_AUTH_EXTERNAL_URL 不能包含 query 或 fragment")

    host, canonical_netloc = parse_authority(parts.netloc)

    if host == "localhost" or host.endswith(".localhost"):
        raise ValueError("CUBESTACK_AUTH_EXTERNAL_URL 不能指向 localhost")
    if host == "svc" or host.endswith(".svc") or host == "cluster.local" or host.endswith(".cluster.local"):
        raise ValueError("CUBESTACK_AUTH_EXTERNAL_URL 不能指向集群内部 Service")
    try:
        address = ipaddress.ip_address(host)
    except ValueError:
        address = None
    if address is not None and (address.is_loopback or address.is_unspecified):
        raise ValueError("CUBESTACK_AUTH_EXTERNAL_URL 不能指向回环或未指定地址")

    raw_path = parts.path
    if not raw_path:
        raise ValueError("CUBESTACK_AUTH_EXTERNAL_URL 必须包含 Keycloak Gateway 子路径")
    if not PATH_RE.fullmatch(raw_path):
        raise ValueError("CUBESTACK_AUTH_EXTERNAL_URL 的路径只允许字母、数字、点、下划线、波浪线、连字符和 /")
    if "//" in raw_path:
        raise ValueError("CUBESTACK_AUTH_EXTERNAL_URL 的路径不能包含连续的 /")
    if raw_path == "/":
        raise ValueError("CUBESTACK_AUTH_EXTERNAL_URL 必须包含非根 Keycloak Gateway 子路径")
    if any(segment in (".", "..") for segment in raw_path.split("/")):
        raise ValueError("CUBESTACK_AUTH_EXTERNAL_URL 的路径不能包含 . 或 .. 段")

    # 仅允许一个尾部斜杠, 先检查原始路径再归一化。
    path = raw_path[:-1] if raw_path.endswith("/") else raw_path
    if not path or path == "/":
        raise ValueError("CUBESTACK_AUTH_EXTERNAL_URL 必须包含非根 Keycloak Gateway 子路径")

    canonical = urlunsplit(("https", canonical_netloc, path, "", ""))
    return canonical, path, canonical.rstrip("/")


def validate_realm(raw: str) -> str:
    realm = raw.strip()
    if not realm:
        raise ValueError("CUBESTACK_AUTH_REALM 不能为空")
    if not REALM_RE.fullmatch(realm):
        raise ValueError(
            "CUBESTACK_AUTH_REALM 只允许字母、数字、点、下划线和连字符，"
            "且必须以字母或数字开头"
        )
    return realm


def validate_proxy_addresses(raw: str) -> None:
    if not raw.strip():
        raise ValueError("CUBESTACK_AUTH_PROXY_TRUSTED_ADDRESSES 不能为空")
    for entry in raw.split(","):
        value = entry.strip()
        if not value:
            raise ValueError("CUBESTACK_AUTH_PROXY_TRUSTED_ADDRESSES 不能包含空项")
        if "%" in value:
            raise ValueError(f"可信代理 {value!r} 不能包含 IPv6 scope/zone")
        try:
            if "/" in value:
                address_part, _, prefix = value.partition("/")
                if not prefix.isdigit():
                    raise ValueError(
                        f"可信代理 CIDR {value!r} 必须使用 CIDR 前缀长度，不支持 netmask"
                    )
                network = ipaddress.ip_network(f"{address_part}/{prefix}", strict=False)
                if network.prefixlen == 0 or network.network_address.is_unspecified:
                    raise ValueError(
                        f"可信代理 CIDR {value!r} 不能覆盖未指定地址或整个地址族"
                    )
            else:
                address = ipaddress.ip_address(value)
                if address.is_unspecified:
                    raise ValueError(f"可信代理地址 {value!r} 不能是未指定地址")
        except ValueError as exc:
            if "不能" in str(exc) or "必须使用" in str(exc):
                raise
            raise ValueError(
                f"可信代理 {value!r} 不是合法的 IP/CIDR（不支持 hostname/port）"
            ) from exc


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--url", required=True)
    parser.add_argument("--realm", required=True)
    parser.add_argument("--proxy-trusted-addresses", required=True)
    args = parser.parse_args()

    try:
        canonical, path, base = validate_url(args.url)
        realm = validate_realm(args.realm)
        validate_proxy_addresses(args.proxy_trusted_addresses)
    except ValueError as exc:
        return fail(str(exc))

    issuer = f"{base}/realms/{realm}"
    print(f"{canonical}\t{path}\t{issuer}\t{realm}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
