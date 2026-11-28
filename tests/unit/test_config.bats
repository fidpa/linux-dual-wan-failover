#!/usr/bin/env bats
# SPDX-License-Identifier: MIT
#
# Config loading and shared paths. Until v0.14.0 the units loaded failover.conf
# through systemd's EnvironmentFile=, which does not parse shell syntax:
# "${LOG_DIR:-...}" arrived verbatim (the metrics collector crashed on start),
# and "10  # seconds" became route-guardian's sleep interval. Writers and
# readers of the shared state also disagreed on its directory. These tests pin
# the config format, load_failover_config() and the path constants.

load '../helpers'

setup() {
    setup_test_env
}

teardown() {
    teardown_test_env
}

EXAMPLES=(
    "config/failover.conf.example"
    "config/examples/dual-wan-dsl-lte.conf"
)

# A config written for v0.13.0: guard-form defaults and trailing comments.
write_legacy_config() {
    cat > "$FAILOVER_CONF_PATH" <<'EOF'
DNS_TEST_METHOD="${DNS_TEST_METHOD:-doh}"
ROUTE_GUARDIAN_CHECK_INTERVAL=10  # seconds between route enforcement passes
LOG_DIR="${LOG_DIR:-/var/log/linux-dual-wan-failover}"
STATE_DIR="${STATE_DIR:-/var/lib/linux-dual-wan-failover}"
RUNTIME_DIR="${RUNTIME_DIR:-/run/linux-dual-wan-failover}"
EOF
}

# --- Format of the example configs -------------------------------------------

@test "example configs: every assignment reads the same under EnvironmentFile= and bash" {
    # The quota-provider units still load the file via EnvironmentFile=, which
    # keeps $-expressions, backticks, trailing comments and "export" verbatim.
    local file line bad=""
    for file in "${EXAMPLES[@]}"; do
        while IFS= read -r line; do
            [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
            if [[ "$line" =~ ^[[:space:]]*export[[:space:]] ]] ||
               [[ "$line" == *'$'* || "$line" == *'`'* ]] ||
               [[ "$line" =~ ^[A-Za-z_][A-Za-z_0-9]*=[^#]*[[:space:]]# ]]; then
                bad+="${file}: ${line}"$'\n'
            fi
        done < "${TEST_REPO_ROOT}/${file}"
    done
    [ -z "$bad" ] || { echo "$bad"; false; }
}

@test "example configs: the fixed path variables are not set" {
    run grep -nE '^[[:space:]]*(STATE_DIR|RUNTIME_DIR|LOG_DIR)=' \
        "${TEST_REPO_ROOT}/config/failover.conf.example" \
        "${TEST_REPO_ROOT}/config/examples/dual-wan-dsl-lte.conf"
    [ "$status" -eq 1 ]
}

@test "example configs: bash can source both" {
    local file
    for file in "${EXAMPLES[@]}"; do
        run bash -c 'set -u; source "$1"' _ "${TEST_REPO_ROOT}/${file}"
        [ "$status" -eq 0 ]
        [ -z "$output" ]
    done
}

# --- load_failover_config ------------------------------------------------------

@test "load_failover_config: a v0.13.0 config yields the values it meant" {
    write_legacy_config
    unset DNS_TEST_METHOD ROUTE_GUARDIAN_CHECK_INTERVAL
    source "${SRC_DIR}/lib/config.sh"
    load_failover_config 2>/dev/null
    [ "$DNS_TEST_METHOD" = "doh" ]
    [ "$ROUTE_GUARDIAN_CHECK_INTERVAL" = "10" ]
}

@test "load_failover_config: path variables from the config are discarded, environment values kept" {
    write_legacy_config
    local env_state="$STATE_DIR" env_log="$LOG_DIR"
    unset RUNTIME_DIR
    source "${SRC_DIR}/lib/config.sh"
    run load_failover_config
    [ "$status" -eq 0 ]
    [[ "$output" == *"WARNING: RUNTIME_DIR is not configurable"* ]]

    load_failover_config 2>/dev/null
    [ "$STATE_DIR" = "$env_state" ]
    [ "$LOG_DIR" = "$env_log" ]
    [ -z "${RUNTIME_DIR+x}" ]
}

@test "load_failover_config: an unchanged environment value draws no warning" {
    echo "STATE_DIR=${STATE_DIR}" > "$FAILOVER_CONF_PATH"
    source "${SRC_DIR}/lib/config.sh"
    run load_failover_config
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

@test "load_failover_config: the override file wins, --no-overrides skips it" {
    echo "MANUAL_ACTION_COOLDOWN=60" > "$FAILOVER_CONF_PATH"
    echo "MANUAL_ACTION_COOLDOWN=120" > "$FAILOVER_OVERRIDES_PATH"
    source "${SRC_DIR}/lib/config.sh"
    load_failover_config
    [ "$MANUAL_ACTION_COOLDOWN" = "120" ]
    load_failover_config --no-overrides
    [ "$MANUAL_ACTION_COOLDOWN" = "60" ]
}

@test "load_failover_config: arrays from the config are global" {
    printf 'CHECK_IPS=("192.0.2.7" "192.0.2.8")\n' > "$FAILOVER_CONF_PATH"
    unset CHECK_IPS
    source "${SRC_DIR}/lib/config.sh"
    load_failover_config
    [ "${#CHECK_IPS[@]}" -eq 2 ]
    [ "${CHECK_IPS[1]}" = "192.0.2.8" ]
}

@test "load_failover_config: a missing config is not an error" {
    rm -f "$FAILOVER_CONF_PATH" "$FAILOVER_OVERRIDES_PATH"
    source "${SRC_DIR}/lib/config.sh"
    run load_failover_config
    [ "$status" -eq 0 ]
    [ -z "$output" ]
}

# --- Shared state directory ----------------------------------------------------

@test "state dir: writers default to the directory the readers use" {
    run env -u STATE_DIR -u RUNTIME_DIR -u FAILOVER_EVENT_STATE_DIR bash -c '
        source "$1/lib/common.sh" 2>/dev/null
        source "$1/lib/event-id.sh"
        init_state_paths
        echo "$STATE_FILE|$METRICS_FILE|$FAILOVER_EVENT_STATE_DIR"' _ "$SRC_DIR"
    [ "$status" -eq 0 ]
    local wan_state="/run/linux-dual-wan-failover/wan-state"
    [ "$output" = "${wan_state}/active_wan|${wan_state}/connection_metrics|${wan_state}" ]

    # Readers with the path built in.
    grep -qF "${wan_state}/active_wan" "${SRC_DIR}/services/route-guardian.sh"
    grep -qF "Path(\"${wan_state}/connection_metrics\")" "${SRC_DIR}/services/failover-metrics-collector.py"
    grep -qF "Path(\"${wan_state}/active_wan\")" "${SRC_DIR}/services/failover-metrics-collector.py"
    grep -qF "FAILOVER_WEB_STATE_DIR=${wan_state}\"" "${TEST_REPO_ROOT}/systemd/failover-web.service"
}

@test "state dir: event-id follows STATE_DIR from the environment" {
    run env -u FAILOVER_EVENT_STATE_DIR STATE_DIR="$TMPROOT/state" bash -c '
        source "$1/lib/event-id.sh"; echo "$FAILOVER_EVENT_STATE_DIR"' _ "$SRC_DIR"
    [ "$output" = "$TMPROOT/state" ]
}

@test "pid file: the monitor writes where the health check and nmcli-failover-monitor read" {
    local pid=/run/failover-monitor.pid
    grep -qF "PID_FILE=\"\${PID_FILE:-${pid}}\"" "${SRC_DIR}/services/failover-monitor.sh"
    grep -qF "PID_FILE=\"\${PID_FILE:-${pid}}\"" "${SRC_DIR}/services/failover-monitor-health-check.sh"
    grep -qF "pid_file=\"${pid}\"" "${SRC_DIR}/services/nmcli-failover-monitor.sh"
}

# --- Units ---------------------------------------------------------------------

@test "units: the core services do not load failover.conf via EnvironmentFile=" {
    run grep -l '^EnvironmentFile=' \
        "${TEST_REPO_ROOT}"/systemd/failover-monitor.service \
        "${TEST_REPO_ROOT}"/systemd/failover-monitor-health-check.service \
        "${TEST_REPO_ROOT}"/systemd/failover-metrics-collector.service \
        "${TEST_REPO_ROOT}"/systemd/nmcli-failover-monitor.service \
        "${TEST_REPO_ROOT}"/systemd/route-guardian.service
    [ "$status" -eq 1 ]
}

@test "units: only failover-monitor owns the runtime directory" {
    # systemd removes a RuntimeDirectory= when any unit declaring it stops.
    run grep -l '^RuntimeDirectory=linux-dual-wan-failover' "${TEST_REPO_ROOT}"/systemd/*.service
    [ "$output" = "${TEST_REPO_ROOT}/systemd/failover-monitor.service" ]
}

@test "units: a non-root unit never shares the root services' LogsDirectory=" {
    # systemd hands a LogsDirectory= recursively to the starting unit's user;
    # shared between root and another user, every log file flips owner.
    local unit bad=""
    for unit in "${TEST_REPO_ROOT}"/systemd/*.service; do
        grep -qE '^User=' "$unit" || continue
        grep -qE '^User=root$' "$unit" && continue
        grep -qE '^LogsDirectory=linux-dual-wan-failover$' "$unit" && bad+="${unit##*/} "
    done
    [ -z "$bad" ] || { echo "shares the log directory: $bad"; false; }
}

@test "units: the health check does not Require= the orchestrator" {
    # A restart of a required unit propagates back into the check.
    run grep -E '^(Requires|BindsTo|PartOf)=.*failover-monitor\.service' \
        "${TEST_REPO_ROOT}/systemd/failover-monitor-health-check.service"
    [ "$status" -eq 1 ]
}

# --- route-guardian start-up ---------------------------------------------------

@test "route-guardian: loading it raises no readonly-variable error" {
    # The error only shows with LOG_FILE unset, and then the guardian falls
    # back to its /var/log path; as root that would write to the host.
    [[ $EUID -ne 0 ]] || skip "needs a non-root user (falls back to /var/log)"
    unset LOG_FILE
    export ROUTE_GUARDIAN_LIB_MODE=1
    export ROUTE_GUARDIAN_STATE_DIR="$STATE_DIR/route-guardian"
    write_legacy_config
    # LC_ALL=C: under another locale bash words the error differently and the
    # check below would pass whatever happens.
    run env LC_ALL=C bash -c 'source "$1/services/route-guardian.sh"' _ "$SRC_DIR"
    [[ "$output" != *"readonly variable"* ]]
}

@test "metrics collector: warns when it cannot read failover.conf" {
    # Since v0.14.0 the collector runs unprivileged. A root:root 0600 config
    # made it fall back to the default interfaces without a word.
    [[ $EUID -ne 0 ]] || skip "root reads any file"
    echo "BACKUP_IFACE=wlan0" > "$FAILOVER_CONF_PATH"
    chmod 000 "$FAILOVER_CONF_PATH"
    run env -u BACKUP_IFACE LOGS_DIRECTORY="$LOG_DIR" FAILOVER_CONFIG="$FAILOVER_CONF_PATH" \
        python3 -I -c '
import importlib.util, sys
spec = importlib.util.spec_from_file_location("collector", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
print("warned" if mod._warn_if_config_unreadable() else "silent", mod.BACKUP_IFACE)
' "${SRC_DIR}/services/failover-metrics-collector.py"
    [[ "$output" == *"Cannot read ${FAILOVER_CONF_PATH}"* ]]
    [[ "$output" == *"warned lte0"* ]]
}

@test "metrics collector: no warning for a readable failover.conf" {
    echo "BACKUP_IFACE=wlan0" > "$FAILOVER_CONF_PATH"
    run env -u BACKUP_IFACE LOGS_DIRECTORY="$LOG_DIR" FAILOVER_CONFIG="$FAILOVER_CONF_PATH" \
        python3 -I -c '
import importlib.util, sys
spec = importlib.util.spec_from_file_location("collector", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
print("warned" if mod._warn_if_config_unreadable() else "silent", mod.BACKUP_IFACE)
' "${SRC_DIR}/services/failover-metrics-collector.py"
    [[ "$output" == *"silent wlan0"* ]]
}

@test "install.sh: makes an unreadable config readable for the collector's group" {
    grep -q '^ensure_config_readable_by_collector() {' "${TEST_REPO_ROOT}/install.sh"
    run sed -n '/^install_config() {/,/^}/p' "${TEST_REPO_ROOT}/install.sh"
    [[ "$output" == *"ensure_config_readable_by_collector"* ]]
    run sed -n '/^ensure_config_readable_by_collector() {/,/^}/p' "${TEST_REPO_ROOT}/install.sh"
    [[ "$output" == *'chgrp linux-dual-wan-failover "$conf" && chmod g+r "$conf"'* ]]
}

@test "failover-monitor: a legacy RUNTIME_DIR line raises no readonly error and changes nothing" {
    # Until v0.14.0 RUNTIME_DIR was readonly before the config was loaded, so
    # the legacy line produced a bash error instead of config.sh's warning.
    write_legacy_config
    export FAILOVER_MONITOR_LIB_MODE=1
    export PID_FILE="$RUNTIME_DIR/failover-monitor.pid"
    local runtime="$RUNTIME_DIR"
    run env LC_ALL=C bash -c 'source "$1/services/failover-monitor.sh"; echo "runtime=$RUNTIME_DIR"' _ "$SRC_DIR"
    [[ "$output" != *"readonly variable"* ]]
    [[ "$output" == *"runtime=${runtime}"* ]]
}

@test "route-guardian: the check interval comes from the config, comment and all" {
    write_legacy_config
    export ROUTE_GUARDIAN_LIB_MODE=1
    export ROUTE_GUARDIAN_STATE_DIR="$STATE_DIR/route-guardian"
    unset ROUTE_GUARDIAN_CHECK_INTERVAL
    run bash -c 'source "$1/services/route-guardian.sh" 2>/dev/null; echo "interval=$CHECK_INTERVAL"' _ "$SRC_DIR"
    [[ "$output" == *"interval=10" ]]
}
