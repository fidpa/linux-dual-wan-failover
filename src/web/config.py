"""Centralised configuration for the linux-dual-wan-failover Web-UI.

All paths and tunables are environment-driven — see
``systemd/failover-web.service`` for the production values, or
``docs/how-to/configure-web-ui.md`` for the operator-facing reference.

Defaults are chosen so the service runs out of the box on a system that
followed ``install.sh`` and the standard XDG-flavoured directory layout
(``/etc/linux-dual-wan-failover``, ``/run/linux-dual-wan-failover``,
``/var/lib/linux-dual-wan-failover``, ``/var/log/linux-dual-wan-failover``).
"""

from __future__ import annotations

import os
import re
from pathlib import Path

# ---------------------------------------------------------------------------
# Repo + service identity
# ---------------------------------------------------------------------------
#
# Used to derive the default systemd unit names and the on-disk layout. Override
# only when you renamed the package — the service-name override is the most
# common reason (e.g. when you want to run two instances side by side).

PROJECT_NAME: str = os.environ.get("FAILOVER_WEB_PROJECT_NAME", "linux-dual-wan-failover")
TARGET_SERVICE: str = os.environ.get("FAILOVER_WEB_TARGET_SERVICE", "failover-monitor.service")

# ---------------------------------------------------------------------------
# File-system paths
# ---------------------------------------------------------------------------

# Runtime IPC directory — shared with failover-monitor for the manual_action
# file-trigger. Must be group-writable by the wan-state group (or whichever
# group failover-web's SupplementaryGroups grants).
RUNTIME_DIR: Path = Path(
    os.environ.get("FAILOVER_WEB_RUNTIME_DIR", f"/run/{PROJECT_NAME}")
)
STATE_DIR: Path = Path(
    os.environ.get("FAILOVER_WEB_STATE_DIR", str(RUNTIME_DIR / "wan-state"))
)

# connection_metrics is written by failover-monitor
# (performance.sh::export_metrics_json). Path layout matches
# src/services/failover-metrics-collector.py and lib/performance.sh.
CONNECTION_METRICS_FILE: Path = Path(
    os.environ.get(
        "FAILOVER_WEB_CONNECTION_METRICS_FILE",
        str(STATE_DIR / "connection_metrics"),
    )
)
WAN_QUALITY_PROM_FILE: Path = Path(
    os.environ.get(
        "FAILOVER_WEB_WAN_QUALITY_PROM",
        "/var/lib/node_exporter/textfile_collector/wan_quality.prom",
    )
)
EVENTS_DB: Path = Path(
    os.environ.get(
        "FAILOVER_WEB_EVENTS_DB",
        f"/var/lib/{PROJECT_NAME}/failover-metrics-collector/failover-events.db",
    )
)
# Base config: static, read-only for the web app (used to display the
# effective defaults). The UI never writes this file.
CONFIG_PATH: Path = Path(
    os.environ.get("FAILOVER_WEB_CONFIG_PATH", f"/etc/{PROJECT_NAME}/failover.conf")
)
# Override config: the ONLY file the UI writes (via the root-validating
# install helper). The daemon sources it AFTER the base config, so override
# values win (bash last-wins). Keeping operator edits in a separate file
# means the base config can stay pristine/versioned and a UI edit can never
# clobber non-whitelisted settings.
OVERRIDE_CONFIG_PATH: Path = Path(
    os.environ.get(
        "FAILOVER_WEB_OVERRIDE_CONFIG_PATH",
        f"/etc/{PROJECT_NAME}/failover-overrides.conf",
    )
)
STAGING_CONFIG_PATH: Path = Path(
    os.environ.get(
        "FAILOVER_WEB_STAGING_CONFIG_PATH",
        "/var/lib/failover-web/staging/failover.conf",
    )
)
# Wall-clock unix timestamp of the last failover, written by the daemon
# (world-readable). Basis for the anti-flapping pre-check in app.py.
LAST_FAILOVER_FILE: Path = Path(
    os.environ.get("FAILOVER_WEB_LAST_FAILOVER_FILE", str(STATE_DIR / "last_failover"))
)

MANUAL_ACTION_FILE: Path = Path(
    os.environ.get(
        "FAILOVER_WEB_MANUAL_ACTION_FILE",
        str(STATE_DIR / "manual_action.json"),
    )
)
# Backup-link quota hard block: while this file exists, nftables drops all
# traffic via the backup interface (quota-hard-block.sh). Single source of
# truth — the web UI evaluates no threshold of its own.
QUOTA_HARD_BLOCK_FILE: Path = Path(
    os.environ.get(
        "FAILOVER_WEB_QUOTA_HARD_BLOCK_FILE",
        "/var/lib/linux-dual-wan-failover-quota-block/quota-block.nft",
    )
)
MANUAL_ACTION_LOCK: Path = Path(
    os.environ.get(
        "FAILOVER_WEB_MANUAL_ACTION_LOCK",
        "/var/lib/failover-web/manual_action.lock",
    )
)
CONFIG_LOCK: Path = Path(
    os.environ.get("FAILOVER_WEB_CONFIG_LOCK", "/var/lib/failover-web/config.lock")
)

# Path of the root-owned config installer. The installer re-validates every
# line against the same schema this app uses, then atomically renames the
# staged file into ``OVERRIDE_CONFIG_PATH``. failover-web's sudoers grants
# exactly this command (no arguments — both source and destination are baked in).
INSTALL_HELPER: str = os.environ.get(
    "FAILOVER_WEB_INSTALL_HELPER", "/usr/local/sbin/install-failover-conf"
)

# ---------------------------------------------------------------------------
# Networking
# ---------------------------------------------------------------------------

WEB_PORT: int = int(os.environ.get("FAILOVER_WEB_PORT", "8091"))
WEB_BIND: str = os.environ.get("FAILOVER_WEB_BIND", "127.0.0.1")

# Route lookup behind ``active_interface`` in /api/state. The lookup sends no
# packet: the kernel only answers which way one to this address would go.
# Debian, Ubuntu, Fedora and Arch all provide /sbin/ip, some through a symlink.
IP_BINARY: str = "/sbin/ip"
ROUTE_PROBE_ADDRESS: str = "8.8.8.8"
ROUTE_LOOKUP_TIMEOUT_SECONDS: float = 1.0

# Optional: a Prometheus instance for the (out-of-scope) charting feature.
# Empty default means "no charts". The dashboard handles this gracefully.
PROM_URL: str = os.environ.get("FAILOVER_WEB_PROM_URL", "")
PROM_TIMEOUT_SECONDS: int = int(os.environ.get("FAILOVER_WEB_PROM_TIMEOUT", "5"))

# ---------------------------------------------------------------------------
# Logging
# ---------------------------------------------------------------------------

LOG_DIR: Path = Path(
    os.environ.get("FAILOVER_WEB_LOG_DIR", f"/var/log/{PROJECT_NAME}")
)
APP_LOG: Path = Path(
    os.environ.get("FAILOVER_WEB_APP_LOG", str(LOG_DIR / "failover-web.log"))
)
AUDIT_LOG: Path = Path(
    os.environ.get(
        "FAILOVER_WEB_AUDIT_LOG", str(LOG_DIR / "failover-web-audit.log")
    )
)
# Production mode: refuse to start when the audit log is not writable. Tests
# and local dev set this to 0 to allow a stderr fallback.
AUDIT_LOG_REQUIRE_FILE: bool = os.environ.get("FAILOVER_WEB_AUDIT_LOG_REQUIRE_FILE", "1") == "1"
# LOG_MAX_BYTES/LOG_BACKUP_COUNT/AUDIT_LOG_BACKUP_COUNT removed: in-process
# rotation (RotatingFileHandler) is not multiprocess-safe — with 2 gunicorn
# workers sharing one file, doRollover() permanently fails once the size cap
# is hit and the log goes dead. Rotation is now logrotate's job (see
# systemd/failover-web.logrotate); the handlers are WatchedFileHandler.

# ---------------------------------------------------------------------------
# SSE / freshness
# ---------------------------------------------------------------------------

SSE_TICK_SECONDS: float = float(os.environ.get("FAILOVER_WEB_SSE_TICK_SECONDS", "5"))
SSE_HEARTBEAT_SECONDS: float = float(os.environ.get("FAILOVER_WEB_SSE_HEARTBEAT_SECONDS", "15"))
SSE_MAX_CONNECTIONS_PER_IP: int = int(os.environ.get("FAILOVER_WEB_SSE_MAX_PER_IP", "3"))
STATE_STALE_SECONDS: int = int(os.environ.get("FAILOVER_WEB_STATE_STALE_SECONDS", "30"))
STATE_MISSING_SECONDS: int = int(os.environ.get("FAILOVER_WEB_STATE_MISSING_SECONDS", "60"))

# ---------------------------------------------------------------------------
# Rate limits (per source IP)
# ---------------------------------------------------------------------------

RATE_LIMITS: dict[str, str] = {
    "failback": "1 per 60 seconds",
    "force_failover": "1 per 120 seconds",
    "config_put": "1 per 30 seconds",
    "diag": "1 per 10 seconds",
    "charts": "60 per minute",
}

# ---------------------------------------------------------------------------
# CSRF / Origin policy
# ---------------------------------------------------------------------------
#
# Comma-separated list of hostnames allowed in the Origin/Referer header for
# mutating endpoints. Set this to your reverse-proxy hostname plus any trusted
# bastion hosts. ``localhost`` and ``127.0.0.1`` are included by default so
# dev / test setups work without further configuration.

_csrf_hosts_env = os.environ.get("FAILOVER_WEB_CSRF_HOSTS", "")
if _csrf_hosts_env:
    CSRF_ALLOWED_HOSTS: tuple[str, ...] = tuple(
        h.strip() for h in _csrf_hosts_env.split(",") if h.strip()
    )
else:
    CSRF_ALLOWED_HOSTS = ("localhost", "127.0.0.1")

# Production runs behind HTTPS (nginx upstream), so Secure=True is correct.
# Tests and HTTP-only local dev set this to 0.
CSRF_COOKIE_SECURE: bool = os.environ.get("FAILOVER_WEB_CSRF_COOKIE_SECURE", "1") == "1"

# ---------------------------------------------------------------------------
# Manual-action handshake
# ---------------------------------------------------------------------------

MANUAL_ACTION_MAX_AGE_SECONDS: int = 30  # daemon ignores older requests
ALLOWED_MANUAL_ACTIONS: tuple[str, ...] = ("failback", "force_failover")

# ---------------------------------------------------------------------------
# Diag tools whitelist
# ---------------------------------------------------------------------------

DIAG_TOOLS: dict[str, str] = {
    "ping": "/bin/ping",
    "dig": "/usr/bin/dig",
    "traceroute": "/usr/bin/traceroute",
    "mtr": "/usr/bin/mtr",
}


_CONF_KEYS = ("PRIMARY_IFACE", "BACKUP_IFACE", "FAILOVER_WEB_LABEL_PRIMARY", "FAILOVER_WEB_LABEL_BACKUP")
_CONF_LINE_RE = re.compile(
    r"""^\s*(?:export\s+)?(?P<key>""" + "|".join(_CONF_KEYS) + r""")\s*=\s*
        (?:"(?P<dq>[^"]*)"|'(?P<sq>[^']*)'|(?P<bare>[^\s#"']*))""",
    re.VERBOSE,
)
# Kernel interface names: at most 15 characters (IFNAMSIZ - 1). A leading
# dash is rejected because the name ends up as an argument to ping/mtr -I.
_IFACE_RE = re.compile(r"^[A-Za-z0-9_.:][A-Za-z0-9_.:-]{0,14}$")


def _conf_values() -> dict[str, str]:
    """Return the interface names and UI labels as set in ``CONFIG_PATH``.

    The daemons source failover.conf with bash (``load_failover_config()``
    in src/lib/config.sh); the unit file passes neither interface names nor
    labels, so this file is the only place the Web-UI can learn them from.
    Plain assignments only, optionally with ``export``; bash last-wins. A
    computed value (``$`` or a backtick) is not evaluated: it drops the key,
    so the caller's fallback applies instead of the literal text. A missing
    or unreadable file yields an empty dict.
    """
    try:
        text = CONFIG_PATH.read_text(encoding="utf-8")
    except OSError:
        return {}
    found: dict[str, str] = {}
    for line in text.splitlines():
        m = _CONF_LINE_RE.match(line)
        if not m:
            continue
        key = m.group("key")
        value = next((v for v in (m.group("dq"), m.group("sq"), m.group("bare")) if v is not None), "")
        if "$" in value or "`" in value:
            found.pop(key, None)
        elif value:
            found[key] = value.strip()
    return found


def _iface(name: str) -> str:
    """Return ``name`` if it is a usable interface name, else an empty string."""
    name = name.strip()
    return name if _IFACE_RE.fullmatch(name) else ""


def wan_interfaces() -> tuple[str, str]:
    """Resolve (primary, backup) for the Web-UI.

    Order of precedence per name:
      1. ``PRIMARY_IFACE`` / ``BACKUP_IFACE`` in the Web-UI unit's
         environment (drop-in)
      2. the same variables in ``CONFIG_PATH`` (failover.conf), where the
         daemons read them
      3. the kernel-name fallback ``eth0`` / ``lte0``

    A value that is not a valid interface name is skipped like an empty one.
    """
    conf = _conf_values()
    primary = _iface(os.environ.get("PRIMARY_IFACE", "")) or _iface(conf.get("PRIMARY_IFACE", "")) or "eth0"
    backup = _iface(os.environ.get("BACKUP_IFACE", "")) or _iface(conf.get("BACKUP_IFACE", "")) or "lte0"
    return primary, backup


def wan_labels() -> tuple[str, str]:
    """Resolve the (primary, backup) UI labels: environment, failover.conf, then Primary/Backup."""
    conf = _conf_values()
    primary = os.environ.get("FAILOVER_WEB_LABEL_PRIMARY", "").strip() or conf.get("FAILOVER_WEB_LABEL_PRIMARY", "") or "Primary"
    backup = os.environ.get("FAILOVER_WEB_LABEL_BACKUP", "").strip() or conf.get("FAILOVER_WEB_LABEL_BACKUP", "") or "Backup"
    return primary, backup


def _diag_interfaces() -> tuple[str, ...]:
    """Resolve the diag interface whitelist.

    ``FAILOVER_WEB_DIAG_INTERFACES`` (comma-separated) wins; otherwise the
    two WAN interfaces from :func:`wan_interfaces`.
    """
    explicit = os.environ.get("FAILOVER_WEB_DIAG_INTERFACES", "")
    if explicit:
        return tuple(s.strip() for s in explicit.split(",") if s.strip())
    return wan_interfaces()


DIAG_INTERFACES: tuple[str, ...] = _diag_interfaces()
DIAG_TIMEOUT_SECONDS: int = 30
DIAG_MAX_OUTPUT_BYTES: int = 64 * 1024

# ---------------------------------------------------------------------------
# UI labels
# ---------------------------------------------------------------------------
#
# Operators usually think in transport names ("DSL", "LTE") rather than in
# kernel interface names. Set FAILOVER_WEB_LABEL_PRIMARY / _BACKUP in
# failover.conf (or the environment) when the transport differs (e.g. fiber,
# a phone hotspot). Defaults are derived from the failover roles
# ("Primary", "Backup") so the UI is always coherent even before the
# operator personalises the labels.

PRIMARY_IFACE, BACKUP_IFACE = wan_interfaces()

PRIMARY_LABEL, BACKUP_LABEL = wan_labels()

INTERFACE_LABELS: dict[str, str] = {
    PRIMARY_IFACE: PRIMARY_LABEL,
    BACKUP_IFACE: BACKUP_LABEL,
}

# ---------------------------------------------------------------------------
# Alerting (plugin contract — see plugins/alerting/README.md)
# ---------------------------------------------------------------------------

ALERTING_BACKEND: str = os.environ.get("ALERTING_BACKEND", "none")
# Plugin lookup mirrors the order documented in plugins/alerting/README.md:
#   1. ALERTING_PLUGIN_PATH (full path override for custom plugins)
#   2. ALERTING_PLUGIN_DIR/<backend>.sh
ALERTING_PLUGIN_DIR: Path = Path(
    os.environ.get(
        "ALERTING_PLUGIN_DIR",
        f"/usr/local/lib/{PROJECT_NAME}/plugins/alerting",
    )
)
ALERTING_PLUGIN_PATH: str = os.environ.get("ALERTING_PLUGIN_PATH", "")
ALERT_TIMEOUT_SECONDS: float = float(os.environ.get("FAILOVER_WEB_ALERT_TIMEOUT", "10"))
