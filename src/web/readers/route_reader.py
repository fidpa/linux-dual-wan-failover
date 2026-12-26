"""Ask the kernel which interface internet traffic leaves through right now.

``current_wan`` is the daemon's record of its last decision. The daemon
switches the route first, verifies it, and writes the record afterwards, so
``current_wan`` trails a switch by several seconds. The route lookup here has
no such delay. IPv4 only, like the daemon's own route verification.
"""

from __future__ import annotations

import json
import subprocess

from .. import config

# Answers of the kernel that mean "there is no route", as opposed to "the
# lookup itself failed". iproute2 never translates them.
_NO_ROUTE = ("Network is unreachable", "No route to host")


def read_active_interface() -> tuple[str | None, str | None]:
    """Return ``(interface, error)`` for the route to a public address.

    * ``("eth0", None)``  the route leaves through eth0
    * ``(None, None)``    the kernel has no route
    * ``(None, "...")``  the lookup failed, the interface is unknown

    Never raises.
    """
    argv = [config.IP_BINARY, "-json", "-4", "route", "get", config.ROUTE_PROBE_ADDRESS]
    try:
        result = subprocess.run(
            argv,
            capture_output=True,
            text=True,
            errors="replace",
            timeout=config.ROUTE_LOOKUP_TIMEOUT_SECONDS,
            check=False,
        )
    except subprocess.TimeoutExpired:
        return (
            None,
            f"ip route get timed out after {config.ROUTE_LOOKUP_TIMEOUT_SECONDS:g} s",
        )
    except OSError as exc:
        return None, f"cannot run {config.IP_BINARY}: {exc.strerror}"

    if result.returncode != 0:
        detail = result.stderr.strip()
        if any(answer in detail for answer in _NO_ROUTE):
            return None, None
        return None, f"ip route get exited with {result.returncode}: {detail[:200]}"

    try:
        dev = json.loads(result.stdout)[0]["dev"]
    except (ValueError, LookupError, TypeError):
        dev = None
    if not isinstance(dev, str) or not dev:
        return None, "ip route get returned no interface"
    return dev, None
