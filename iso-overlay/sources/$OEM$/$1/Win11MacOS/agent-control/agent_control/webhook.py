"""SSRF-safe optional HTTPS webhook dispatcher (DESIGN.md 6.7)."""

from __future__ import annotations

import ipaddress
import logging
import socket
from typing import Any
from urllib.parse import urlparse

import httpx

logger = logging.getLogger("win11_macos.webhook")

CGNAT_NET = ipaddress.ip_network("100.64.0.0/10")
ULA_NET = ipaddress.ip_network("fc00::/7")
LINK_LOCAL_V4 = ipaddress.ip_network("169.254.0.0/16")
LINK_LOCAL_V6 = ipaddress.ip_network("fe80::/10")
NAT64_WELL_KNOWN = ipaddress.ip_network("64:ff9b::/96")
NAT64_LOCAL_USE = ipaddress.ip_network("64:ff9b:1::/48")


class WebhookSSRRError(ValueError):
    """Raised when a webhook URL violates SSRF safety rules."""


def is_ip_allowed(ip_str: str) -> bool:
    """Return True only for globally routable public IPs; reject all private/special ranges."""
    try:
        ip = ipaddress.ip_address(ip_str)
    except ValueError:
        return False

    # Unmap IPv4-mapped IPv6 addresses (e.g. ::ffff:127.0.0.1) and re-check
    if isinstance(ip, ipaddress.IPv6Address) and ip.ipv4_mapped is not None:
        ip = ip.ipv4_mapped

    if not ip.is_global:
        return False
    if (
        ip.is_loopback
        or ip.is_private
        or ip.is_link_local
        or ip.is_multicast
        or ip.is_reserved
        or ip.is_unspecified
    ):
        return False
    if isinstance(ip, ipaddress.IPv4Address):
        if ip in CGNAT_NET or ip in LINK_LOCAL_V4:
            return False
    else:
        if ip in ULA_NET or ip in LINK_LOCAL_V6:
            return False
        # Python marks NAT64 prefixes as global even when they embed loopback/private IPv4.
        if ip in NAT64_WELL_KNOWN or ip in NAT64_LOCAL_USE:
            return False
    return True


def validate_webhook_url(url: str) -> tuple[str, str, int, str]:
    """Validate URL scheme/credentials/port and resolve + verify EVERY DNS IP.

    Returns (hostname, pinned_ip, port, path_and_query).
    """
    if not url or not isinstance(url, str):
        raise WebhookSSRRError("Webhook URL must be a non-empty string")

    parsed = urlparse(url)
    if parsed.scheme.lower() != "https":
        raise WebhookSSRRError("Webhook URL must use https:// scheme")
    if parsed.username is not None or parsed.password is not None:
        raise WebhookSSRRError("Webhook URL must not contain embedded credentials")
    if not parsed.hostname:
        raise WebhookSSRRError("Webhook URL missing hostname")

    port = parsed.port if parsed.port is not None else 443
    if port != 443 and port < 1024:
        raise WebhookSSRRError(f"Webhook port {port} is not allowed (must be 443 or >= 1024)")

    hostname = parsed.hostname
    try:
        addr_infos = socket.getaddrinfo(hostname, port, type=socket.SOCK_STREAM)
    except socket.gaierror as exc:
        raise WebhookSSRRError(f"DNS resolution failed for {hostname}: {exc}") from exc

    if not addr_infos:
        raise WebhookSSRRError(f"No DNS records resolved for {hostname}")

    resolved_ips: list[str] = []
    for info in addr_infos:
        ip_str = str(info[4][0])
        if not is_ip_allowed(ip_str):
            raise WebhookSSRRError(f"Blocked non-public resolved IP {ip_str} for {hostname}")
        if ip_str not in resolved_ips:
            resolved_ips.append(ip_str)

    path_and_query = parsed.path or "/"
    if parsed.query:
        path_and_query = f"{path_and_query}?{parsed.query}"

    return hostname, resolved_ips[0], port, path_and_query


async def dispatch_webhook(url: str | None, payload: dict[str, Any], timeout_s: float = 5.0) -> bool:
    """Validate and POST JSON to an optional HTTPS webhook with IP pinning and redirects disabled.

    Never raises or blocks local response; never includes local bearer token.
    """
    if not url:
        return False
    try:
        hostname, pinned_ip, port, path_and_query = validate_webhook_url(url)
    except WebhookSSRRError as exc:
        logger.warning("Webhook blocked by SSRF guard: %s", exc)
        return False

    # Pin the resolved IP in the target URL while preserving Host header and TLS SNI
    ip_host = f"[{pinned_ip}]" if ":" in pinned_ip else pinned_ip
    pinned_url = f"https://{ip_host}:{port}{path_and_query}"
    host_header = hostname if port == 443 else f"{hostname}:{port}"

    try:
        async with httpx.AsyncClient(
            timeout=httpx.Timeout(timeout_s, connect=timeout_s, read=timeout_s),
            follow_redirects=False,
        ) as client:
            resp = await client.post(
                pinned_url,
                json=payload,
                headers={"Host": host_header, "User-Agent": "Win11MacOS-AgentControl/1.0"},
                extensions={"sni_hostname": hostname},
            )
            return 200 <= resp.status_code < 300
    except Exception as exc:
        logger.warning("Webhook dispatch failed: %s", exc)
        return False
