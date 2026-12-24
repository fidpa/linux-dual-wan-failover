#!/usr/bin/env bats
# SPDX-License-Identifier: MIT
#
# The delivery result on its way from the plugin to the caller, and the alert
# queue in common.sh. Until v0.17.2 the plugins and send_notification returned
# 0 for every outcome, so an alert counted as sent although nobody got it.
#
# Nothing here reaches a network: curl is a stub for the bundled plugins, and
# the queue tests use a plugin that records its calls.

load '../helpers'

setup() {
    setup_test_env
    export ATTEMPTS="$TMPROOT/attempts"
    export DELIVERED="$TMPROOT/delivered"
    export PLUGIN_RC="$TMPROOT/plugin.rc"
    : > "$ATTEMPTS"
    : > "$DELIVERED"
    echo 0 > "$PLUGIN_RC"

    # Follows the contract; the result comes from $PLUGIN_RC.
    cat > "$TMPROOT/record.sh" <<'EOF'
send_alert() {
    local rc
    rc=$(cat "$PLUGIN_RC")
    printf '%s\n' "${2%%$'\n'*}" >> "$ATTEMPTS"
    [[ "$rc" != 0 ]] || printf '%s|%s\n' "$1" "$2" >> "$DELIVERED"
    return "$rc"
}
EOF
    export ALERTING_BACKEND=record
    export ALERTING_PLUGIN_PATH="$TMPROOT/record.sh"
    # shellcheck source=/dev/null
    source "${SRC_DIR}/lib/common.sh"
    OUTBOX="$TMPROOT/outbox"
    init_alert_outbox "$OUTBOX"
}

teardown() {
    teardown_test_env
}

attempts()  { wc -l < "$ATTEMPTS"; }
# Pretend the last attempt was two minutes ago.
make_due()  { touch -d '2 minutes ago' "$OUTBOX/$1.msg"; }

# bundled_plugin NAME CURL_EXIT HTTP_CODE [ENV...]: runs its send_alert once.
bundled_plugin() {
    local name="$1" curl_exit="$2" http_code="$3"
    shift 3
    mkdir -p "$TMPROOT/bin"
    cat > "$TMPROOT/bin/curl" <<EOF
#!/usr/bin/env bash
echo called >> "$TMPROOT/curl.calls"
printf '%s' "$http_code"
exit $curl_exit
EOF
    chmod +x "$TMPROOT/bin/curl"
    run env PATH="$TMPROOT/bin:$PATH" "$@" \
        bash -c 'source "$1"; send_alert WARN_FAILOVER "text"' _ \
        "$TEST_REPO_ROOT/plugins/alerting/$name.sh"
}

# ---- Bundled plugins ---------------------------------------------------------

@test "bundled plugins: 0 only after a 2xx answer" {
    local url=(ALERT_MATTERMOST_WEBHOOK_URL=http://stub/ ALERT_WEBHOOK_URL=http://stub/)
    local name
    for name in mattermost webhook; do
        bundled_plugin "$name" 0 200 "${url[@]}"
        [ "$status" -eq 0 ]
        # curl -f exits 0 on a redirect it does not follow
        bundled_plugin "$name" 0 301 "${url[@]}"
        [ "$status" -eq 1 ]
        bundled_plugin "$name" 22 500 "${url[@]}"
        [ "$status" -eq 1 ]
        bundled_plugin "$name" 28 000 "${url[@]}"
        [ "$status" -eq 1 ]
    done
    [ "$(wc -l < "$TMPROOT/curl.calls")" -eq 8 ]
}

@test "bundled plugins: 78 without a webhook URL, curl is not called" {
    local name
    for name in mattermost webhook; do
        bundled_plugin "$name" 0 200
        [ "$status" -eq 78 ]
    done
    [ ! -e "$TMPROOT/curl.calls" ]
}

# ---- send_notification -------------------------------------------------------

@test "send_notification: returns the delivery result and warns about a failure" {
    send_notification "arrives" "info"

    echo 7 > "$PLUGIN_RC"
    run send_notification "is lost" "critical"
    [ "$status" -eq 1 ]
    [[ "$output" == *"[WARN] Alert not delivered: is lost"* ]]
}

@test "a wrong configuration is reported once per service start" {
    echo 78 > "$PLUGIN_RC"
    local log="$TMPROOT/log.txt" rc=0
    send_notification "one" 2>> "$log" || rc=$?
    [ "$rc" -eq 78 ]
    send_notification "two" 2>> "$log" || true
    [ "$(grep -c 'Alerts are not delivered' "$log")" -eq 1 ]
}

# ---- Queue -------------------------------------------------------------------

@test "queue: a delivered alert is sent once and removed" {
    queue_notification ROUTE "route lost" "warning"
    flush_alert_outbox
    flush_alert_outbox
    [ "$(cat "$DELIVERED")" = "WARN_FAILOVER|route lost" ]
    [ "$(attempts)" -eq 1 ]
    [ ! -e "$OUTBOX/ROUTE.msg" ]
}

@test "queue: a failed alert stays, is repeated after the interval and names its time" {
    echo 1 > "$PLUGIN_RC"
    queue_notification ROUTE "route lost" "critical"
    run flush_alert_outbox
    [[ "$output" == *"[WARN] Alert ROUTE not delivered"* ]]
    [ -e "$OUTBOX/ROUTE.msg" ]

    # Not before the interval is over
    echo 0 > "$PLUGIN_RC"
    flush_alert_outbox
    [ "$(attempts)" -eq 1 ]

    # The fault began an hour ago
    local began
    began=$(($(date +%s) - 3600))
    sed -i "1s/.*/$began/" "$OUTBOX/ROUTE.msg"
    make_due ROUTE
    flush_alert_outbox
    grep -qx 'CRIT_FAILOVER|route lost' "$DELIVERED"
    grep -qx "Delayed delivery, this message is from $(date -d "@$began" '+%Y-%m-%d %H:%M:%S')." "$DELIVERED"
    [ ! -e "$OUTBOX/ROUTE.msg" ]
}

@test "queue: a plugin with the old contract (always 0) works unchanged" {
    # Built from the example that plugins/alerting/README.md had until v0.17.2
    cat > "$TMPROOT/old.sh" <<'EOF'
send_alert() {
    local alert_type="$1"
    local message="$2"
    printf '%s|%s\n' "$alert_type" "$message" >> "$DELIVERED"
    false >/dev/null 2>&1 || true
}
EOF
    ALERTING_PLUGIN_PATH="$TMPROOT/old.sh"
    queue_notification ROUTE "route lost" "warning"
    flush_alert_outbox
    flush_alert_outbox
    [ "$(cat "$DELIVERED")" = "WARN_FAILOVER|route lost" ]
    [ ! -e "$OUTBOX/ROUTE.msg" ]
    send_notification "direct" "info"
}

@test "queue: with a wrong configuration nothing piles up, one warning per start" {
    echo 78 > "$PLUGIN_RC"
    local log="$TMPROOT/log.txt"
    # Each flush runs in a subshell, like the background jobs of the services
    queue_notification A "a" 2>> "$log"
    ( flush_alert_outbox ) 2>> "$log"
    queue_notification B "b" 2>> "$log"
    ( flush_alert_outbox ) 2>> "$log"
    [ "$(grep -c 'Alerts are not delivered' "$log")" -eq 1 ]
    [ ! -e "$OUTBOX/A.msg" ]
    [ ! -e "$OUTBOX/B.msg" ]

    init_alert_outbox "$OUTBOX"
    queue_notification C "c" 2>> "$log"
    ( flush_alert_outbox ) 2>> "$log"
    [ "$(grep -c 'Alerts are not delivered' "$log")" -eq 2 ]
}

@test "queue: one alert per key, the first one carries the start of the fault" {
    echo 1 > "$PLUGIN_RC"
    queue_notification ROUTE "first"
    flush_alert_outbox
    queue_notification ROUTE "second"
    echo 0 > "$PLUGIN_RC"
    make_due ROUTE
    flush_alert_outbox
    [ "$(cat "$DELIVERED")" = "INFO_FAILOVER|first" ]
}

@test "queue: an all-clear waits for its alert" {
    echo 1 > "$PLUGIN_RC"
    queue_notification ROUTE "lost"
    flush_alert_outbox
    queue_notification RECOVERY_ROUTE "back"
    echo 0 > "$PLUGIN_RC"
    # The all-clear is due, its alert is not yet
    flush_alert_outbox
    [ ! -s "$DELIVERED" ]

    make_due ROUTE
    flush_alert_outbox
    [ "$(cat "$DELIVERED")" = "INFO_FAILOVER|lost"$'\n'"INFO_FAILOVER|back" ]
}

@test "queue: a new fault drops the all-clear that nobody received" {
    echo 1 > "$PLUGIN_RC"
    queue_notification RECOVERY_ROUTE "back"
    flush_alert_outbox
    make_due RECOVERY_ROUTE
    queue_notification ROUTE "lost again"
    echo 0 > "$PLUGIN_RC"
    flush_alert_outbox
    [ "$(cat "$DELIVERED")" = "INFO_FAILOVER|lost again" ]
}

@test "queue: a fault raised while its all-clear is on the way wins" {
    # The plugin queues the new fault during the attempt, then fails
    cat > "$TMPROOT/record.sh" <<'EOF'
send_alert() {
    if [[ "$2" == back ]]; then
        queue_notification ROUTE "lost again"
        return 1
    fi
    printf '%s\n' "$2" >> "$DELIVERED"
}
EOF
    queue_notification RECOVERY_ROUTE "back"
    flush_alert_outbox
    [ ! -e "$OUTBOX/RECOVERY_ROUTE.msg" ]
    flush_alert_outbox
    [ "$(cat "$DELIVERED")" = "lost again" ]
}

@test "queue: an interrupted attempt is repeated" {
    queue_notification ROUTE "lost"
    # State after a kill between claiming and sending
    mv "$OUTBOX/ROUTE.msg" "$OUTBOX/ROUTE.sending"
    touch -d '2 minutes ago' "$OUTBOX/ROUTE.sending"
    flush_alert_outbox
    [ "$(cat "$DELIVERED")" = "INFO_FAILOVER|lost" ]
    [ ! -e "$OUTBOX/ROUTE.sending" ]
}

@test "queue: a clock set back does not silence an undelivered alert" {
    echo 1 > "$PLUGIN_RC"
    queue_notification ROUTE "lost"
    flush_alert_outbox
    touch -d '+1 day' "$OUTBOX/ROUTE.msg"
    echo 0 > "$PLUGIN_RC"
    flush_alert_outbox
    [ "$(cat "$DELIVERED")" = "INFO_FAILOVER|lost" ]
}

@test "queue: a flush during a running attempt does not send the alert again" {
    cat > "$TMPROOT/record.sh" <<'EOF'
send_alert() {
    : > "$TMPROOT/sending"
    sleep 1
    printf '%s\n' "$2" >> "$DELIVERED"
}
EOF
    queue_notification ROUTE "lost"
    # Its last attempt is long over, so only the lock prevents a second one
    flush_alert_outbox &
    timeout 5 sh -c "until [ -e \"\$TMPROOT/sending\" ]; do sleep 0.05; done"
    touch -d '2 minutes ago' "$OUTBOX/ROUTE.sending"
    flush_alert_outbox
    wait
    [ "$(cat "$DELIVERED")" = "lost" ]
}

@test "queue: a process left behind by the plugin does not block the queue" {
    cat > "$TMPROOT/record.sh" <<'EOF'
send_alert() {
    printf '%s\n' "$2" >> "$DELIVERED"
    sleep 5 3>&- &
    echo $! > "$TMPROOT/leftover.pid"
}
EOF
    queue_notification ROUTE "lost"
    flush_alert_outbox
    run flock -n "$OUTBOX/.lock" true
    kill "$(cat "$TMPROOT/leftover.pid")"
    [ "$status" -eq 0 ]
}

@test "queue: a plugin that ends the shell costs a warning, not the alert" {
    # The old README example refused to load without its variable, which ends
    # a non-interactive shell.
    cat > "$TMPROOT/record.sh" <<'EOF'
ALERT_PAGER_URL="${ALERT_PAGER_URL:?must be set}"
send_alert() { printf '%s\n' "$2" >> "$DELIVERED"; }
EOF
    run bash -c 'source "$1"; init_alert_outbox "$2"; queue_notification ROUTE lost; flush_alert_outbox; echo alive' \
        _ "$SRC_DIR/lib/common.sh" "$OUTBOX"
    [[ "$output" == *"Sending queued alerts was aborted"* ]]
    [[ "$output" == *"alive"* ]]
    [ -e "$OUTBOX/ROUTE.sending" ]
}

@test "queue: without a writable directory the alert is still sent once" {
    : > "$TMPROOT/file"
    init_alert_outbox "$TMPROOT/file/outbox"
    run queue_notification ROUTE "lost"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Cannot store alerts"* ]]
    [ "$(cat "$DELIVERED")" = "INFO_FAILOVER|lost" ]
}

@test "queue: ALERTING_BACKEND=none stores nothing" {
    ALERTING_BACKEND=none
    queue_notification ROUTE "lost"
    flush_alert_outbox
    [ ! -e "$OUTBOX" ]
    [ "$(attempts)" -eq 0 ]
}
