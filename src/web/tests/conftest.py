"""Shared pytest fixtures: redirect config paths to a temp directory.

The Web-UI lives at ``src/web/`` under the repo root. Tests import the
package as ``web.<module>`` — we extend ``sys.path`` to include
``<repo>/src`` so the import resolves cleanly without an editable install.
"""

from __future__ import annotations

import json
import re
import sqlite3
import sys
import time
from datetime import datetime, timedelta
from importlib.metadata import PackageNotFoundError, version
from pathlib import Path

import pytest

# tests/ → web/ → src/  (the parent of `src` becomes the repo root)
SRC = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(SRC))

# Floors from requirements.txt. A distro python3-flask (Debian 12 ships 2.2)
# imports fine and then fails 27 tests on the test-client cookie API, which
# reads like a regression instead of the wrong interpreter.
_MIN_VERSIONS = {"flask": (3, 1), "werkzeug": (3, 1)}


def pytest_configure(config):
    for dist, floor in _MIN_VERSIONS.items():
        try:
            found = version(dist)
        except PackageNotFoundError:
            continue  # the import in the tests fails with a clear message
        if tuple(int(p) for p in re.findall(r"\d+", found)[:2]) < floor:
            raise pytest.UsageError(
                f"{dist} {found} is installed, src/web/requirements.txt needs "
                f">={'.'.join(map(str, floor))}. Run the suite from a venv: "
                "python3 -m venv .venv && .venv/bin/pip install -r src/web/requirements.txt"
            )


def write_ip_stub(path: Path, body: str) -> None:
    """Install a shell script that stands in for ``ip``."""
    path.write_text(f"#!/bin/sh\n{body}\n", encoding="utf-8")
    path.chmod(0o755)


@pytest.fixture()
def fixtures_dir(tmp_path: Path, monkeypatch) -> Path:
    """Create a writable wan-state directory and re-point config paths."""
    state_dir = tmp_path / "wan-state"
    state_dir.mkdir()
    prom_file = tmp_path / "wan_quality.prom"
    events_db = tmp_path / "events.db"
    log_path = tmp_path / "app.log"
    audit_path = tmp_path / "audit.log"

    from web import config as cfg
    from web.middleware import audit_log as _audit_log
    monkeypatch.setattr(_audit_log, "_logger", None)
    monkeypatch.setattr(cfg, "STATE_DIR", state_dir)
    monkeypatch.setattr(cfg, "CONNECTION_METRICS_FILE", state_dir / "connection_metrics")
    monkeypatch.setattr(cfg, "WAN_QUALITY_PROM_FILE", prom_file)
    monkeypatch.setattr(cfg, "EVENTS_DB", events_db)
    monkeypatch.setattr(cfg, "MANUAL_ACTION_FILE", state_dir / "manual_action.json")
    # Real path is a system state file; redirect so results never depend on
    # whether the host running the tests happens to have an active block.
    monkeypatch.setattr(cfg, "QUOTA_HARD_BLOCK_FILE", tmp_path / "quota-block.nft")
    # Never the host's routing table: results would depend on the machine.
    ip_stub = tmp_path / "ip"
    write_ip_stub(ip_stub, """echo '[{"dst":"8.8.8.8","dev":"eth0"}]'""")
    monkeypatch.setattr(cfg, "IP_BINARY", str(ip_stub))
    # Without this the anti-flapping pre-check in app.py would read the real
    # production path — tests would depend on whether a failover timestamp
    # happens to exist on the machine. Absent by default → pre-check inert.
    monkeypatch.setattr(cfg, "LAST_FAILOVER_FILE", state_dir / "last_failover")
    monkeypatch.setattr(cfg, "MANUAL_ACTION_LOCK", tmp_path / "manual_action.lock")
    monkeypatch.setattr(cfg, "CONFIG_LOCK", tmp_path / "config.lock")
    monkeypatch.setattr(cfg, "STAGING_CONFIG_PATH", tmp_path / "staging_failover.conf")
    monkeypatch.setattr(cfg, "CONFIG_PATH", tmp_path / "failover.conf")
    monkeypatch.setattr(cfg, "OVERRIDE_CONFIG_PATH", tmp_path / "failover-overrides.conf")
    monkeypatch.setattr(cfg, "APP_LOG", log_path)
    monkeypatch.setattr(cfg, "AUDIT_LOG", audit_path)

    return tmp_path


@pytest.fixture()
def fresh_state(fixtures_dir: Path) -> Path:
    """Write a known-good connection_metrics + wan_quality.prom snapshot.

    Same keys as export_metrics_json() in src/lib/performance.sh.
    test_writer_reader.py runs the real writer against the reader.
    """
    state_dir = fixtures_dir / "wan-state"
    payload = {
        "timestamp": int(time.time()),
        "current_wan": "primary",
        "primary_interface": "eth0",
        "backup_interface": "lte0",
        "primary_score": 95,
        "backup_score": 88,
        "counters": {
            "primary": {"failures": 0, "recoveries": 200},
            "backup": {"failures": 1, "recoveries": 198},
        },
        "thresholds": {"failure": 5, "recovery": 20},
    }
    (state_dir / "connection_metrics").write_text(json.dumps(payload), encoding="utf-8")

    prom = """# HELP wan_latency_milliseconds WAN interface latency in milliseconds
# TYPE wan_latency_milliseconds gauge
wan_latency_milliseconds{interface="eth0",type="primary"} 0.42
wan_latency_milliseconds{interface="lte0",type="backup"} 1.81
wan_packet_loss_percent{interface="eth0"} 0
wan_packet_loss_percent{interface="lte0"} 0.5
wan_jitter_milliseconds{interface="eth0"} 0
wan_jitter_milliseconds{interface="lte0"} 0.3
wan_dns_time_milliseconds{interface="eth0"} 80
wan_dns_time_milliseconds{interface="lte0"} 150
wan_http_time_milliseconds{interface="eth0"} 45
wan_http_time_milliseconds{interface="lte0"} 130
wan_quality_score{interface="eth0"} 78
wan_quality_score{interface="lte0"} 60
"""
    (fixtures_dir / "wan_quality.prom").write_text(prom, encoding="utf-8")
    return fixtures_dir


@pytest.fixture()
def stale_state(fresh_state: Path) -> Path:
    """Backdate the state files by 90 s → 'missing'."""
    old = time.time() - 90
    import os
    os.utime(fresh_state / "wan-state" / "connection_metrics", (old, old))
    os.utime(fresh_state / "wan_quality.prom", (old, old))
    return fresh_state


def _ts_days_ago(days: int, clock: str) -> str:
    """SQLite DATETIME string for (today - days) at a fixed wall-clock time."""
    day = (datetime.now() - timedelta(days=days)).strftime("%Y-%m-%d")
    return f"{day} {clock}"


@pytest.fixture()
def events_db(fixtures_dir: Path) -> Path:
    """Seed a tiny failover_events table for history tests."""
    db = fixtures_dir / "events.db"
    conn = sqlite3.connect(db)
    conn.execute(
        """
        CREATE TABLE failover_events (
            id INTEGER PRIMARY KEY,
            timestamp DATETIME NOT NULL,
            event_type TEXT,
            from_interface TEXT,
            to_interface TEXT,
            primary_score_before INTEGER,
            backup_score_before INTEGER,
            reason TEXT,
            duration_seconds INTEGER,
            actual_failover_duration_ms INTEGER,
            inter_event_duration_seconds INTEGER,
            event_id TEXT
        )
        """
    )
    conn.executemany(
        """
        INSERT INTO failover_events
        (timestamp, event_type, from_interface, to_interface,
         primary_score_before, backup_score_before, reason,
         duration_seconds, actual_failover_duration_ms, inter_event_duration_seconds,
         event_id)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        [
            # Timestamps are relative to "now" so the seeded events always
            # fall inside the default days=30 query window (hardcoded dates
            # made the history test a time bomb).
            # event_id (Correlation-ID, PID_TIMESTAMP): last row NULL covers the
            # mix of migrated / pre-Correlation-ID events in one database.
            (_ts_days_ago(13, "10:15:00"), "failover", "eth0", "lte0", 25, 80, "score_based", 7, 4500, 0, "111_1700000001"),
            (_ts_days_ago(13, "12:30:00"), "failback", "lte0", "eth0", 95, 70, "score_based", 5, 3200, 8100, "222_1700000002"),
            (_ts_days_ago(2, "22:21:00"), "failover", "eth0", "lte0", 5, 90, "primary_no_carrier", 6, 5200, 200_000, None),
        ],
    )
    conn.commit()
    conn.close()
    return db


@pytest.fixture()
def client(fresh_state: Path):
    """Flask test-client bound to fresh_state fixtures."""
    from web.app import create_app
    app = create_app()
    app.config["TESTING"] = True
    with app.test_client() as c:
        yield c


@pytest.fixture()
def client_no_state(fixtures_dir: Path):
    """Flask test-client where the state files do not exist (freshness=missing)."""
    from web.app import create_app
    app = create_app()
    app.config["TESTING"] = True
    with app.test_client() as c:
        yield c
