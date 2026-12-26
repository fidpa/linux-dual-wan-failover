"""The real writer against the real reader.

``connection_metrics`` is written by bash (export_metrics_json) and read by
Python. Hand-written fixtures on both sides once let the two disagree about
the key names: scores and counters were always null in /api/state.
"""

from __future__ import annotations

import subprocess
from pathlib import Path

from web import config as cfg
from web.readers import state_reader

REPO = Path(__file__).resolve().parents[4]

_WRITER = """
log() { :; }
source "$1"
declare -A consecutive_failures=([wan-a]=3 [wwan0]=0)
declare -A consecutive_recoveries=([wan-a]=0 [wwan0]=42)
PRIMARY_IFACE=wan-a BACKUP_IFACE=wwan0 METRICS_FILE="$2"
FAILURE_THRESHOLD=5 RECOVERY_THRESHOLD=20 current_wan=backup
export_metrics_json 17 88
"""


def test_reader_understands_what_the_daemon_writes(fixtures_dir):
    subprocess.run(
        [
            "bash",
            "-c",
            _WRITER,
            "writer",
            str(REPO / "src/lib/performance.sh"),
            str(cfg.CONNECTION_METRICS_FILE),
        ],
        check=True,
        timeout=20,
    )
    snap = state_reader.read_snapshot()

    assert snap.timestamp > 0
    assert snap.current_wan == "backup"
    assert (snap.primary_interface, snap.backup_interface) == ("wan-a", "wwan0")
    assert snap.thresholds == {"failure": 5, "recovery": 20}

    primary, backup = snap.interfaces["wan-a"], snap.interfaces["wwan0"]
    assert (primary.role, primary.score, primary.failures, primary.recoveries) == (
        "primary",
        17,
        3,
        0,
    )
    assert (backup.role, backup.score, backup.failures, backup.recoveries) == (
        "backup",
        88,
        0,
        42,
    )
