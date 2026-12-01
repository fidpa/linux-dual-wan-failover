#!/usr/bin/env bats
# SPDX-License-Identifier: MIT
#
# failover-monitor both-degraded alert: one alert per situation, a reminder
# at most every BOTH_DEGRADED_ALERT_COOLDOWN, an all-clear after a full quiet
# interval. Sources the daemon in FAILOVER_MONITOR_LIB_MODE; notifications are
# a spy that records "<level>|<headline>" per message, the monotonic clock is
# fixed at MONO.

load '../helpers'

setup() {
    setup_test_env
    export FAILOVER_MONITOR_LIB_MODE=1
    export PID_FILE="$RUNTIME_DIR/failover-monitor.pid"
    export SYS_CLASS_NET="$TMPROOT/sys-class-net"
    # Names other than eth0/lte0, so the alert text must use the config.
    export PRIMARY_IFACE="wan0"
    export BACKUP_IFACE="wwan0"
    unset BOTH_DEGRADED_ALERT_COOLDOWN
    # shellcheck source=/dev/null
    source "${SRC_DIR}/services/failover-monitor.sh"
    DEFAULT_BOTH_DEGRADED_ALERT_COOLDOWN="${BOTH_DEGRADED_ALERT_COOLDOWN:-unset}"

    NOTIFY_LOG="$TMPROOT/notify.log"
    NOTIFY_BODY="$TMPROOT/notify-body.log"
    : > "$NOTIFY_LOG"
    : > "$NOTIFY_BODY"
    send_notification() {
        printf '%s|%s\n' "${2:-info}" "${1%%$'\n'*}" >> "$NOTIFY_LOG"
        printf '%s\n' "$1" >> "$NOTIFY_BODY"
    }
    save_state() { :; }
    safe_route_change() { :; }
    MONO=100000
    get_monotonic_time() { echo "$MONO"; }

    BOTH_DEGRADED_ALERT_COOLDOWN=3600
    both_degraded_since=0
    both_degraded_last_seen=0
    both_degraded_last_seen_mono=0
    last_degraded_alert_mono=0
    NOW=$(date +%s)
}

teardown() {
    teardown_test_env
}

notify_count() { wc -l < "$NOTIFY_LOG"; }

@test "default: reminder interval and quiet interval are 3600 s" {
    [ "$DEFAULT_BOTH_DEGRADED_ALERT_COOLDOWN" = "3600" ]
}

@test "first alert opens the situation, repeats inside the interval stay silent" {
    handle_both_interfaces_degraded 0 25
    handle_both_interfaces_degraded 0 0
    # 400 s later: a fixed limit of 300 s would let a repeat through.
    MONO=$((MONO + 400))
    handle_both_interfaces_degraded 0 20

    [ "$(notify_count)" -eq 1 ]
    grep -qx 'critical|FAILOVER ALERT: both WAN interfaces degraded' "$NOTIFY_LOG"
    [ "$both_degraded_since" -gt 0 ]
}

@test "alert text is English and names the configured interfaces" {
    current_wan="backup"
    handle_both_interfaces_degraded 5 25

    grep -qx 'Staying on the current WAN (backup).' "$NOTIFY_BODY"
    grep -qx 'wan0: 5/100' "$NOTIFY_BODY"
    grep -qx 'wwan0: 25/100' "$NOTIFY_BODY"
    run grep -q 'eth0\|lte0' "$NOTIFY_BODY"
    [ "$status" -ne 0 ]
}

@test "after a full interval a reminder names the start of the situation" {
    both_degraded_since=$((NOW - 60))
    both_degraded_last_seen=$((NOW - 30))
    both_degraded_last_seen_mono=$((MONO - 30))
    last_degraded_alert_mono=$((MONO - 3601))

    handle_both_interfaces_degraded 0 25

    [ "$(notify_count)" -eq 1 ]
    grep -qx "critical|FAILOVER ALERT (reminder): both WAN interfaces degraded since $(date -d "@$both_degraded_since" +%H:%M)" "$NOTIFY_LOG"
    [ "$both_degraded_since" -eq $((NOW - 60)) ]
}

@test "a situation from an earlier day shows its date" {
    both_degraded_since=$((NOW - 172800))
    both_degraded_last_seen=$((NOW - 30))
    both_degraded_last_seen_mono=$((MONO - 30))
    last_degraded_alert_mono=$((MONO - 3601))

    handle_both_interfaces_degraded 0 25

    grep -qx "critical|FAILOVER ALERT (reminder): both WAN interfaces degraded since $(date -d "@$both_degraded_since" '+%Y-%m-%d %H:%M')" "$NOTIFY_LOG"
}

@test "all-clear only after a full interval without a finding" {
    both_degraded_since=$((NOW - 5000))
    both_degraded_last_seen=$((NOW - 3500))
    last_degraded_alert_mono=$((MONO - 3000))

    both_degraded_last_seen_mono=$((MONO - 3500))
    resolve_both_degraded_if_quiet
    [ ! -s "$NOTIFY_LOG" ]
    [ "$both_degraded_since" -gt 0 ]

    both_degraded_last_seen_mono=$((MONO - 3601))
    resolve_both_degraded_if_quiet
    [ "$(notify_count)" -eq 1 ]
    grep -q '^info|FAILOVER: all clear' "$NOTIFY_LOG"
    [ "$both_degraded_since" -eq 0 ]
    [ "$both_degraded_last_seen_mono" -eq 0 ]
    [ "$last_degraded_alert_mono" -eq 0 ]
}

@test "a wall-clock step does not close the situation" {
    # NTP moved the wall clock two hours ahead; on the monotonic clock the
    # last finding is only 60 s old.
    both_degraded_since=$((NOW - 7300))
    both_degraded_last_seen=$((NOW - 7200))
    both_degraded_last_seen_mono=$((MONO - 60))
    last_degraded_alert_mono=$((MONO - 100))

    resolve_both_degraded_if_quiet

    [ ! -s "$NOTIFY_LOG" ]
    [ "$both_degraded_since" -eq $((NOW - 7300)) ]
}

@test "no all-clear without an open situation, a new situation alerts at once" {
    resolve_both_degraded_if_quiet
    [ ! -s "$NOTIFY_LOG" ]

    handle_both_interfaces_degraded 10 10
    grep -qx 'critical|FAILOVER ALERT: both WAN interfaces degraded' "$NOTIFY_LOG"
}

@test "check_failover_conditions sends the all-clear on a quiet round" {
    get_connection_score() { echo 100; }
    current_wan="primary"
    both_degraded_since=$((NOW - 5000))
    both_degraded_last_seen=$((NOW - 3601))
    both_degraded_last_seen_mono=$((MONO - 3601))
    last_degraded_alert_mono=$((MONO - 3601))

    check_failover_conditions

    grep -q '^info|FAILOVER: all clear' "$NOTIFY_LOG"
    [ "$both_degraded_since" -eq 0 ]
}

@test "invalid cooldown values fall back to 3600 s, leading zeros read as decimal" {
    local value
    for value in 3600s abc 0 59 ""; do
        BOTH_DEGRADED_ALERT_COOLDOWN="$value"
        _normalize_both_degraded_cooldown
        [ "$BOTH_DEGRADED_ALERT_COOLDOWN" = "3600" ]
    done

    BOTH_DEGRADED_ALERT_COOLDOWN=0900
    _normalize_both_degraded_cooldown
    [ "$BOTH_DEGRADED_ALERT_COOLDOWN" = "900" ]

    BOTH_DEGRADED_ALERT_COOLDOWN=60
    _normalize_both_degraded_cooldown
    [ "$BOTH_DEGRADED_ALERT_COOLDOWN" = "60" ]
}
