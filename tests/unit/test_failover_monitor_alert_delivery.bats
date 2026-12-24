#!/usr/bin/env bats
# SPDX-License-Identifier: MIT
#
# failover-monitor and failed deliveries: alerts it raises only once stay
# queued, and the main loop sends them. Sources the daemon in
# FAILOVER_MONITOR_LIB_MODE; the plugin fails while $TMPROOT/webhook-down
# exists.

load '../helpers'

setup() {
    setup_test_env
    export FAILOVER_MONITOR_LIB_MODE=1
    export FAILOVER_MONITOR_STATE_DIR="$TMPROOT/monitor-state"
    export PID_FILE="$RUNTIME_DIR/failover-monitor.pid"
    export SYS_CLASS_NET="$TMPROOT/sys-class-net"
    export DELIVERED="$TMPROOT/delivered"
    : > "$DELIVERED"
    cat > "$TMPROOT/record.sh" <<'EOF'
send_alert() {
    [[ ! -e "$TMPROOT/webhook-down" ]] || return 1
    printf '%s|%s\n' "$1" "${2%%$'\n'*}" >> "$DELIVERED"
}
EOF
    export ALERTING_BACKEND=record
    export ALERTING_PLUGIN_PATH="$TMPROOT/record.sh"
    # shellcheck source=/dev/null
    source "${SRC_DIR}/services/failover-monitor.sh"
    save_state() { :; }
    safe_route_change() { :; }
    get_connection_score() { echo 50; }
    OUTBOX="$FAILOVER_MONITOR_STATE_DIR/alert-outbox"
    init_alert_outbox "$OUTBOX"
    touch "$TMPROOT/webhook-down"
}

teardown() {
    teardown_test_env
}

# Webhook back, retry interval over, next flush.
webhook_returns() {
    rm "$TMPROOT/webhook-down"
    touch -d '2 minutes ago' "$OUTBOX"/*.msg
    flush_alert_outbox
}

@test "both degraded: alert and all-clear arrive in order after an outage" {
    handle_both_interfaces_degraded 0 0
    flush_alert_outbox
    both_degraded_last_seen_mono=$(( $(get_monotonic_time) - BOTH_DEGRADED_ALERT_COOLDOWN - 1 ))
    resolve_both_degraded_if_quiet
    flush_alert_outbox
    [ ! -s "$DELIVERED" ]

    webhook_returns
    [ "$(sed -n 1p "$DELIVERED")" = "CRIT_FAILOVER|FAILOVER ALERT: both WAN interfaces degraded" ]
    [[ "$(sed -n 2p "$DELIVERED")" == "INFO_FAILOVER|FAILOVER: all clear"* ]]
    [ "$(wc -l < "$DELIVERED")" -eq 2 ]
}

@test "failover blocked: the alert arrives although its interval is running" {
    mkdir -p "$QUOTA_HARD_BLOCK_STATE_DIR"
    : > "$QUOTA_HARD_BLOCK_STATE_DIR/quota-block.nft"
    perform_failover "$PRIMARY_IFACE" "$BACKUP_IFACE" "score_based"
    flush_alert_outbox
    perform_failover "$PRIMARY_IFACE" "$BACKUP_IFACE" "score_based"
    webhook_returns
    [ "$(wc -l < "$DELIVERED")" -eq 1 ]
    grep -q '^WARN_FAILOVER|FAILOVER BLOCKED' "$DELIVERED"
}

@test "prolonged backup: the alert arrives although its interval is running" {
    current_wan="backup"
    consecutive_recoveries[$PRIMARY_IFACE]=$RECOVERY_THRESHOLD
    echo $(( $(date +%s) - PROLONGED_BACKUP_ALERT_TIME - 60 )) > "$TMPROOT/on-backup-since"
    LAST_FAILOVER_TO_BACKUP_FILE="$TMPROOT/on-backup-since"
    is_failback_needed 0 80 || true
    flush_alert_outbox
    webhook_returns
    [ "$(wc -l < "$DELIVERED")" -eq 1 ]
    grep -q '^WARN_FAILOVER|WARNUNG: System seit' "$DELIVERED"
}

# Sent before the switch, the alert would leave through the dead link and hold
# up the failover for the webhook timeout. The spy notes what had been sent by
# the time of the switch.
_spy_on_switch() {
    rm "$TMPROOT/webhook-down"
    safe_route_change() { wc -l < "$DELIVERED" > "$TMPROOT/sent-before-switch"; }
    get_monotonic_time() { echo 100000; }
}

@test "primary without carrier: switches first, then sends the alert" {
    _spy_on_switch
    mkdir -p "$SYS_CLASS_NET/$PRIMARY_IFACE" "$SYS_CLASS_NET/$BACKUP_IFACE"
    echo 0 > "$SYS_CLASS_NET/$PRIMARY_IFACE/carrier"
    echo 1 > "$SYS_CLASS_NET/$BACKUP_IFACE/carrier"
    current_wan="primary"
    check_failover_conditions
    [ "$(cat "$TMPROOT/sent-before-switch")" -eq 0 ]
    flush_alert_outbox
    grep -q '^WARN_FAILOVER|FAILOVER (carrier pre-check)' "$DELIVERED"
}

@test "emergency failback: switches first, then sends the alert" {
    _spy_on_switch
    is_emergency_failback_needed() { return 0; }
    current_wan="backup"
    check_failover_conditions
    [ "$(cat "$TMPROOT/sent-before-switch")" -eq 0 ]
    flush_alert_outbox
    grep -q '^WARN_FAILOVER|EMERGENCY FAILBACK' "$DELIVERED"
}

@test "critical packet loss: a failed delivery is reported" {
    get_interface_packet_loss() { echo 80; }
    run is_critical_packet_loss "$PRIMARY_IFACE"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Failed to send critical packet loss alert"* ]]
}

@test "main loop: sends what a check queued" {
    rm "$TMPROOT/webhook-down"
    refresh_interface_scores() { :; }
    export_current_metrics() { :; }
    check_failover_conditions() { queue_notification FROM_CHECK "raised in a check"; }
    # Ends the loop after its first iteration
    script_watch_check() { wait; exit 0; }
    run main
    [ "$status" -eq 0 ]
    [ "$(cat "$DELIVERED")" = "INFO_FAILOVER|raised in a check" ]
}
