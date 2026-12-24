#!/usr/bin/env bats
# SPDX-License-Identifier: MIT
#
# Tests for route-guardian's alert path: delivery through the alerting plugin,
# per-type rate limit, BOTH_WANS_DOWN, and recovery with downtime. Until
# v0.11.0 route-guardian defined its own send_alert, which shadowed the plugin
# contract: with ALERTING_BACKEND set, one alert became an endless chain of
# calls that delivered nothing, and the route-missing alerts died on an unset
# variable of a private library.

load '../helpers'

setup() {
    setup_test_env
    export ROUTE_GUARDIAN_LIB_MODE=1
    export ROUTE_GUARDIAN_STATE_DIR="$STATE_DIR/route-guardian"
    export DELIVERED="$TMPROOT/delivered"
    # A plugin that records each delivery as "<alert_type>|<first line>".
    cat > "$TMPROOT/record.sh" <<'EOF'
send_alert() {
    printf '%s|%s\n' "$1" "${2%%$'\n'*}" >> "$DELIVERED"
}
EOF
    export ALERTING_BACKEND=record
    export ALERTING_PLUGIN_PATH="$TMPROOT/record.sh"
    # shellcheck source=/dev/null
    source "${SRC_DIR}/services/route-guardian.sh" 2>/dev/null
    init_alert_outbox "$RG_ALERT_OUTBOX"
    # Both default routes present unless a test says otherwise.
    check_route_exists() { return 0; }
}

teardown() {
    teardown_test_env
}

# Call after `wait` in the test itself: `run` is a subshell and could not wait
# for the background deliveries of this shell.
_deliveries() {
    if [[ -f "$DELIVERED" ]]; then
        cat "$DELIVERED"
    fi
}

@test "route-guardian: does not shadow the plugin contract (send_alert)" {
    run bash -c 'export ROUTE_GUARDIAN_LIB_MODE=1; source "$1" 2>/dev/null; declare -F send_alert send_recovery_alert' \
        _ "${SRC_DIR}/services/route-guardian.sh"
    [ -z "$output" ]
}

@test "route-guardian: has sfu_write_file without the toolkit" {
    declare -F sfu_write_file
}

@test "rg_alert: delivers once through the plugin" {
    rg_alert ROUTE_FAILURE "eth0: route add failed" "x"
    wait
    run _deliveries
    [ "${#lines[@]}" -eq 1 ]
    [ "${lines[0]}" = "WARN_FAILOVER|Route Guardian ROUTE_FAILURE: eth0: route add failed" ]
}

@test "rg_alert: the same type is not repeated within ALERT_RATE_LIMIT_SECONDS" {
    rg_alert SYSTEM_ERROR "first" "x"
    rg_alert SYSTEM_ERROR "second" "x"
    rg_alert ROUTE_FAILURE "other type" "x"
    wait
    run _deliveries
    [ "${#lines[@]}" -eq 2 ]
    [[ "${lines[*]}" == *"first"* ]]
    [[ "${lines[*]}" != *"second"* ]]
}

@test "rg_alert: DSL_ROUTE_MISSING is delivered (died on an unset variable before)" {
    rg_alert DSL_ROUTE_MISSING "DSL route needs repair" "x"
    wait
    run _deliveries
    [ "${#lines[@]}" -eq 1 ]
    [[ "${lines[0]}" == "WARN_FAILOVER|Route Guardian DSL_ROUTE_MISSING:"* ]]
}

@test "rg_alert: both routes missing becomes one critical BOTH_WANS_DOWN" {
    check_route_exists() { return 1; }
    rg_alert DSL_ROUTE_MISSING "DSL route needs repair" "x"
    rg_alert LTE_ROUTE_MISSING "LTE route lost" "x"
    wait
    run _deliveries
    [ "${#lines[@]}" -eq 1 ]
    [[ "${lines[0]}" == "CRIT_FAILOVER|Route Guardian BOTH_WANS_DOWN:"* ]]
}

@test "rg_recovery_alert: reports the downtime of an open event, once" {
    rg_alert DSL_ROUTE_MISSING "DSL route needs repair" "x"
    rg_recovery_alert DSL_ROUTE_MISSING "DSL route restored" "x"
    rg_recovery_alert DSL_ROUTE_MISSING "DSL route restored" "x"
    wait
    run _deliveries
    [ "${#lines[@]}" -eq 2 ]
    [[ "${lines[0]}" == "WARN_FAILOVER|Route Guardian DSL_ROUTE_MISSING:"* ]]
    [ "${lines[1]}" = "INFO_FAILOVER|Route Guardian RECOVERY_DSL_ROUTE_MISSING: DSL route restored" ]
}

@test "rg_recovery_alert: a returning route also ends BOTH_WANS_DOWN" {
    check_route_exists() { return 1; }
    rg_alert DSL_ROUTE_MISSING "DSL route needs repair" "x"
    rg_recovery_alert LTE_ROUTE_MISSING "LTE route present again" "x"
    wait
    run _deliveries
    [ "${#lines[@]}" -eq 2 ]
    [[ "$output" == *"RECOVERY_BOTH_WANS_DOWN"* ]]
    [ ! -e "$ROUTE_GUARDIAN_STATE_DIR/alerts/events/BOTH_WANS_DOWN.event" ]
}

@test "rg_recovery_alert: nothing is reported without an open event" {
    rg_recovery_alert LTE_ROUTE_MISSING "LTE route present again" "x"
    wait
    run _deliveries
    [ "${#lines[@]}" -eq 0 ]
}

# ---- Failed delivery ---------------------------------------------------------

# A plugin that fails while $TMPROOT/webhook-down exists.
_plugin_with_outage() {
    cat > "$TMPROOT/record.sh" <<'EOF'
send_alert() {
    [[ ! -e "$TMPROOT/webhook-down" ]] || return 1
    printf '%s|%s\n' "$1" "${2%%$'\n'*}" >> "$DELIVERED"
}
EOF
    touch "$TMPROOT/webhook-down"
}

@test "failed delivery: a one-time alert arrives once the webhook is back" {
    _plugin_with_outage
    rg_alert PREFLIGHT_CRITICAL "cannot start" "x"
    wait
    # Still inside ALERT_RATE_LIMIT_SECONDS: nothing raises it a second time
    rg_alert PREFLIGHT_CRITICAL "cannot start" "x"
    wait
    [ ! -e "$DELIVERED" ]

    rm "$TMPROOT/webhook-down"
    touch -d '2 minutes ago' "$RG_ALERT_OUTBOX/PREFLIGHT_CRITICAL.msg"
    flush_alert_outbox
    [ "$(cat "$DELIVERED")" = "CRIT_FAILOVER|Route Guardian PREFLIGHT_CRITICAL: cannot start" ]
}

@test "failed delivery: the recovery is neither first nor lost" {
    _plugin_with_outage
    rg_alert DSL_ROUTE_MISSING "DSL route needs repair" "x"
    wait
    rg_recovery_alert DSL_ROUTE_MISSING "DSL route restored" "x"
    wait
    [ ! -e "$DELIVERED" ]

    rm "$TMPROOT/webhook-down"
    touch -d '2 minutes ago' "$RG_ALERT_OUTBOX/DSL_ROUTE_MISSING.msg"
    flush_alert_outbox
    run _deliveries
    [ "${#lines[@]}" -eq 2 ]
    [[ "${lines[0]}" == *"Guardian DSL_ROUTE_MISSING:"* ]]
    [[ "${lines[1]}" == *"Guardian RECOVERY_DSL_ROUTE_MISSING:"* ]]
}

@test "failed delivery: a preventive alert is repeated despite its cooldown" {
    _plugin_with_outage
    send_preventive_alert HIGH_ROUTE_COUNT "many routes" "x"
    wait
    rm "$TMPROOT/webhook-down"
    touch -d '2 minutes ago' "$RG_ALERT_OUTBOX/HIGH_ROUTE_COUNT.msg"
    flush_alert_outbox
    run _deliveries
    [[ "$output" == "WARN_FAILOVER|Route Guardian HIGH_ROUTE_COUNT:"* ]]
}

# Runs the daemon itself for some seconds, unprivileged and with stubbed
# commands. As root it could take the route lock of a running installation.
_run_daemon() {
    local seconds="$1"
    mkdir -p "$TMPROOT/bin"
    printf '#!/bin/sh\ncase "$*" in *addr*) echo "    inet 192.0.2.5/24";; esac\n' > "$TMPROOT/bin/ip"
    chmod +x "$TMPROOT/bin/ip"
    # `lo` is the one interface that exists everywhere
    env -u ROUTE_GUARDIAN_LIB_MODE PATH="$TMPROOT/bin:$PATH" \
        PRIMARY_IFACE=lo BACKUP_IFACE=lo ROUTE_GUARDIAN_CHECK_INTERVAL=1 \
        timeout -k 3 "$seconds" "${SRC_DIR}/services/route-guardian.sh" monitor 3>&-
}

@test "monitor loop: repeats a delivery that no alert triggers" {
    [ "$EUID" -ne 0 ] || skip "not as root"
    _run_daemon 7 > /dev/null 2>&1 &
    # The stubbed routing table raises alerts in the first cycle, and each of
    # them starts a flush. Afterwards ALERT_RATE_LIMIT_SECONDS holds them back.
    timeout 6 sh -c "until [ -s \"\$DELIVERED\" ]; do sleep 0.1; done"
    sleep 2
    queue_notification ZZ_LATE "only the loop sends this"
    wait
    grep -q "only the loop sends this" "$DELIVERED"
}

@test "monitor loop: sends alerts of the previous run, a slow webhook does not hold it up" {
    [ "$EUID" -ne 0 ] || skip "not as root"
    cat > "$TMPROOT/record.sh" <<'EOF'
send_alert() {
    echo "$2" >> "$DELIVERED"
    sleep 8 3>&-
    return 1
}
EOF
    # ZZ_: the queue is read in name order, so a later flush would send it last
    queue_notification ZZ_PREVIOUS "from the previous run"

    run _run_daemon 5
    # Sent at the start, before anything this run raises
    [ "$(head -n1 "$DELIVERED")" = "from the previous run" ]
    # With a bare `wait` in the loop the first cycle alone takes 8 s
    [ "$(grep -c 'Starting comprehensive route health check\|skipping route checks' <<< "$output")" -ge 2 ]
}
