"""Short-lived request budgets for a single API worker."""
from __future__ import annotations

import math
import time
from ipaddress import IPv6Address, ip_address
from threading import Lock

from fastapi import HTTPException


def source(host: str | None) -> str:
    """Use only the ASGI peer. IPv6 privacy addresses share their /64."""
    try:
        address = ip_address(host)
    except ValueError:
        return "unknown"
    if isinstance(address, IPv6Address):
        if address.ipv4_mapped is None:
            return f"v6:{int(address) >> 64}"
        address = address.ipv4_mapped
    return str(address)


class RateLimits:
    def __init__(self, clock=time.monotonic):
        self._clock = clock
        self._lock = Lock()
        self._until = 0.0
        self._counts = {}

    def _charge(self, *budgets):
        # Test all budgets before spending any. A blocked session must not
        # drain the remaining allowance of another device on the same account.
        with self._lock:
            now = self._clock()
            if now >= self._until:
                self._counts.clear()
                self._until = now + 60
            for key, maximum in budgets:
                if self._counts.get(key, 0) >= maximum:
                    retry = math.ceil(self._until - now)
                    raise HTTPException(429, "try_later", headers={"Retry-After": str(retry)})
            for key, _ in budgets:
                self._counts[key] = self._counts.get(key, 0) + 1

    def public(self, host, path):
        # Never allocate keys from arbitrary paths, device names or bearer text.
        # Global ceilings bound both distributed attempts and the peer map.
        if path.startswith("/v1/auth/"):
            operation = path.split("/", 4)[3]
            if operation not in ("register", "login", "recover"):
                operation = "other"
            per_peer, total = 30, 120
        else:
            operation = "anonymous"
            per_peer, total = 600, 1200
        self._charge((("all", operation), total),
                     (("peer", operation, source(host)), per_peer))

    def member(self, session, audio):
        # Both IDs come from a live session row. The database already caps
        # accounts and sessions per account.
        operation = "audio" if audio else "api"
        per_session = 60 if audio else 600
        self._charge((("session", operation, session["id"]), per_session),
                     (("account", operation, session["account"]), 2 * per_session))
