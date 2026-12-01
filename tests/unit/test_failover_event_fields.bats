#!/usr/bin/env bats
# SPDX-License-Identifier: MIT
#
# Duration and reason of a failover event. Until v0.15.2 no service wrote
# last_failover_duration_ms, so actual_failover_duration_ms stayed NULL on
# every row, and the collector stored "Score change: ..." as the reason
# whatever failover-monitor had decided (issue #7).

load '../helpers'

setup() {
    setup_test_env
    CALLS="$TMPROOT/calls"
    : > "$CALLS"
    COLLECTOR="${SRC_DIR}/services/failover-metrics-collector.py"
}

teardown() {
    teardown_test_env
}

# --- safe_route_change() writes the duration -----------------------------------

load_safe_route_change() {
    eval "$(sed -n '/^safe_route_change() {/,/^}/p' "${SRC_DIR}/lib/routing.sh")"
    FAILOVER_LOCKFILE_HOLD_SECONDS=30
    log() { :; }
    log_info_structured() { :; }
    _acquire_route_lock() { return 0; }
    _release_route_lock() { echo "release_route_lock" >> "$CALLS"; }
    backup_current_routes() { echo "$TMPROOT/backup"; }
    _create_failover_lockfile() { :; }
    _release_failover_lockfile() { echo "release_failover_lockfile $1" >> "$CALLS"; }
    get_gateway_for_interface() { echo "198.51.100.1"; }
    execute_route_change() { return "${MOCK_EXEC_RC:-0}"; }
    verify_route_change() { return 0; }
    rollback_route_change() { :; }
    save_state() { echo "save_state $1 $2" >> "$CALLS"; }
}

@test "safe_route_change: a successful change saves its duration in ms" {
    load_safe_route_change
    run safe_route_change wlan0 eth0
    [ "$status" -eq 0 ]
    grep -qE '^save_state last_failover_duration_ms [0-9]+$' "$CALLS"
    # After the route lock is released, before the settle window forks.
    [ "$(sed -n '1p' "$CALLS")" = "release_route_lock" ]
    [[ "$(sed -n '2p' "$CALLS")" == "save_state last_failover_duration_ms "* ]]
    [ "$(sed -n '3p' "$CALLS")" = "release_failover_lockfile 30" ]
}

@test "safe_route_change: a failed change saves no duration" {
    load_safe_route_change
    MOCK_EXEC_RC=1
    run safe_route_change wlan0 eth0
    [ "$status" -eq 1 ]
    ! grep -q 'last_failover_duration_ms' "$CALLS"
}

# --- perform_failover() writes the reason ----------------------------------------

@test "perform_failover: saves the reason before active_wan" {
    # The collector reads the reason once it sees active_wan change.
    local body reason_line wan_line
    body=$(sed -n '/^perform_failover() {/,/^}/p' "${SRC_DIR}/services/failover-monitor.sh")
    reason_line=$(grep -n 'save_state "last_failover_reason" "\$reason"' <<< "$body" | cut -d: -f1)
    wan_line=$(grep -n 'save_state "active_wan" "\$to_interface"' <<< "$body" | cut -d: -f1)
    [ -n "$reason_line" ]
    [ -n "$wan_line" ]
    [ "$reason_line" -lt "$wan_line" ]
}

# --- Collector -------------------------------------------------------------------

# Record one event with the collector, the state files under $TMPROOT/wan-state
# and the database under $TMPROOT/collector. Python in $1 runs before the event.
record_event() {
    mkdir -p "$TMPROOT/wan-state" "$TMPROOT/collector" "$TMPROOT/textfile"
    run env STATE_DIRECTORY="$TMPROOT/collector" LOGS_DIRECTORY="$LOG_DIR" \
        FAILOVER_CONFIG="$FAILOVER_CONF_PATH" python3 -I -c '
import importlib.util, os, sqlite3, sys, time
from pathlib import Path
spec = importlib.util.spec_from_file_location("collector", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
state = Path(sys.argv[2])
mod.LAST_FAILOVER_DURATION_FILE = state / "last_failover_duration_ms"
mod.LAST_FAILOVER_REASON_FILE = state / "last_failover_reason"
mod.LAST_FAILOVER_ID_FILE = state / "last_failover_id"
mod.PROM_TEXTFILE_DIR = Path(sys.argv[3])
exec(sys.argv[4])
c = mod.FailoverMetricsCollector()
c.record_failover_event("failover", "eth0", "wlan0", {}, {"primary_score": 0, "backup_score": 90})
row = sqlite3.connect(str(mod.SQLITE_FILE)).execute(
    "SELECT actual_failover_duration_ms, reason FROM failover_events ORDER BY id DESC LIMIT 1").fetchone()
print("ROW", row[0], "|", row[1])
' "$COLLECTOR" "$TMPROOT/wan-state" "$TMPROOT/textfile" "$1"
}

@test "collector: stores the duration and reason failover-monitor wrote" {
    record_event '
(state / "last_failover_duration_ms").write_text("213\n")
(state / "last_failover_reason").write_text("critical_packet_loss\n")
'
    [ "$status" -eq 0 ]
    [[ "$output" == *"ROW 213 | critical_packet_loss"* ]]
    grep -q '^failover_actual_duration_milliseconds{event_type="failover",from="eth0",to="wlan0"} 213$' \
        "$TMPROOT/textfile/failover_duration.prom"
}

@test "collector: ignores duration and reason older than FAILOVER_STATE_MAX_AGE" {
    record_event '
for name, text in (("last_failover_duration_ms", "213"), ("last_failover_reason", "critical_packet_loss")):
    p = state / name
    p.write_text(text)
    old = time.time() - mod.FAILOVER_STATE_MAX_AGE - 5
    os.utime(p, (old, old))
'
    [ "$status" -eq 0 ]
    [[ "$output" == *"ROW None | Score change: primary=0, backup=90"* ]]
}

@test "collector: without state files the row keeps the score fallback" {
    record_event 'pass'
    [ "$status" -eq 0 ]
    [[ "$output" == *"ROW None | Score change: primary=0, backup=90"* ]]
}

@test "collector: a non-numeric duration is logged and ignored" {
    record_event '
(state / "last_failover_duration_ms").write_text("abc")
(state / "last_failover_reason").write_text("manual_failover")
'
    [ "$status" -eq 0 ]
    [[ "$output" == *"Invalid duration value"* ]]
    [[ "$output" == *"ROW None | manual_failover"* ]]
}

@test "collector: SLA threshold uses milliseconds without truncation" {
    mkdir -p "$TMPROOT/collector" "$TMPROOT/textfile"

    run env \
        STATE_DIRECTORY="$TMPROOT/collector" \
        LOGS_DIRECTORY="$LOG_DIR" \
        FAILOVER_CONFIG="$FAILOVER_CONF_PATH" \
        python3 -I -c '
import importlib.util
import sys
from pathlib import Path

spec = importlib.util.spec_from_file_location(
    "collector", sys.argv[1]
)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

mod.PROM_TEXTFILE_DIR = Path(sys.argv[2])

collector = mod.FailoverMetricsCollector()

for duration, expected in (
    (None, False),
    (0, False),
    (4999, False),
    (5000, False),
    (5001, True),
    (5999, True),
    (6000, True),
):
    alerts = []

    collector._read_bash_failover_duration = (
        lambda: duration
    )
    collector._read_event_id = lambda: None
    collector._read_failover_reason = lambda: None
    collector._send_alert = alerts.append

    collector.record_failover_event(
        "failover",
        "eth0",
        "wlan0",
        {},
        {"primary_score": 0, "backup_score": 90},
    )

    assert bool(alerts) == expected, (
        duration,
        expected,
        alerts,
    )
    # The alert states the duration in ms; whole seconds read "5s" for 5999 ms.
    if alerts:
        assert f"*Actual Duration:* {duration}ms\n" in alerts[0], alerts
        assert "5s" not in alerts[0], alerts

print("SLA boundary cases passed")
' "$COLLECTOR" "$TMPROOT/textfile"

    [ "$status" -eq 0 ]
    [[ "$output" == *"SLA boundary cases passed"* ]]
}

@test "collector: zero duration remains a valid measurement" {
    record_event '
(state / "last_failover_duration_ms").write_text("0\n")
'
    [ "$status" -eq 0 ]
    [[ "$output" == *"ROW 0 |"* ]]

    grep -q \
        '^failover_actual_duration_milliseconds{.*} 0$' \
        "$TMPROOT/textfile/failover_duration.prom"

    grep -q \
        '^failover_actual_duration_seconds{.*} 0$' \
        "$TMPROOT/textfile/failover_duration.prom"
}

# --- Route transaction failure injection -----------------

@test "transaction: unavailable route lock prevents routing operations" {
    load_safe_route_change

    _acquire_route_lock() { return 1; }
    backup_current_routes() {
        echo "unexpected backup" >> "$CALLS"
        return 1
    }
    execute_route_change() {
        echo "unexpected execution" >> "$CALLS"
        return 1
    }

    run safe_route_change wlan0 eth0

    [ "$status" -eq 1 ]
    [ ! -s "$CALLS" ]
}

@test "transaction: failed route backup releases the route lock" {
    load_safe_route_change

    backup_current_routes() { return 1; }

    execute_route_change() {
        echo "unexpected execution" >> "$CALLS"
        return 1
    }

    run safe_route_change wlan0 eth0

    [ "$status" -eq 1 ]
    grep -qx 'release_route_lock' "$CALLS"
    ! grep -q 'unexpected execution' "$CALLS"
    ! grep -q 'last_failover_duration_ms' "$CALLS"
}

@test "transaction: missing gateway triggers rollback and releases locks" {
    load_safe_route_change

    get_gateway_for_interface() { return 1; }
    rollback_route_change() {
        echo "rollback" >> "$CALLS"
    }

    run safe_route_change wlan0 eth0

    [ "$status" -eq 1 ]
    [ "$(sed -n '1p' "$CALLS")" = "rollback" ]
    [ "$(sed -n '2p' "$CALLS")" = "release_route_lock" ]
    [ "$(sed -n '3p' "$CALLS")" = "release_failover_lockfile 0" ]
    ! grep -q 'last_failover_duration_ms' "$CALLS"
}

@test "transaction: failed route verification triggers rollback" {
    load_safe_route_change

    verify_route_change() { return 1; }
    rollback_route_change() {
        echo "rollback" >> "$CALLS"
    }

    run safe_route_change wlan0 eth0

    [ "$status" -eq 1 ]
    grep -qx 'rollback' "$CALLS"
    grep -qx 'release_route_lock' "$CALLS"
    grep -qx 'release_failover_lockfile 0' "$CALLS"
    ! grep -q 'last_failover_duration_ms' "$CALLS"
}

@test "transaction: execution failure rolls back before releasing the lock" {
    load_safe_route_change

    execute_route_change() { return 1; }
    rollback_route_change() {
        echo "rollback" >> "$CALLS"
    }

    run safe_route_change wlan0 eth0

    [ "$status" -eq 1 ]
    [ "$(sed -n '1p' "$CALLS")" = "rollback" ]
    [ "$(sed -n '2p' "$CALLS")" = "release_route_lock" ]
    [ "$(sed -n '3p' "$CALLS")" = "release_failover_lockfile 0" ]
}
