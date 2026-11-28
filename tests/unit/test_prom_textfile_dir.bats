#!/usr/bin/env bats
# SPDX-License-Identifier: MIT
#
# node_exporter textfile directory. failover-metrics-collector writes
# wan_quality.prom there, and failover-monitor reads it for the end-to-end
# penalty and the emergency failback. Until v0.15.1 install.sh did not create
# the directory, the collector's unit could not (ProtectSystem=strict), and the
# collector logged a traceback on every export instead of saying what was
# missing.

load '../helpers'

setup() {
    setup_test_env
    COLLECTOR="${SRC_DIR}/services/failover-metrics-collector.py"
}

teardown() {
    teardown_test_env
}

# Load the collector, point PROM_TEXTFILE_DIR at $1 and run the Python in $2.
run_collector() {
    run env LOGS_DIRECTORY="$LOG_DIR" FAILOVER_CONFIG="$FAILOVER_CONF_PATH" \
        python3 -I -c '
import importlib.util, sys, types
from pathlib import Path
spec = importlib.util.spec_from_file_location("collector", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
mod.PROM_TEXTFILE_DIR = Path(sys.argv[2])
fake = types.SimpleNamespace(_interface_role=lambda iface: "primary")
data = {"eth0": {"latency_ms": 12.5, "overall_score": 90}}
exec(sys.argv[3])
' "$COLLECTOR" "$1" "$2"
}

# --- Collector ----------------------------------------------------------------

@test "collector: a missing textfile directory warns once, without a traceback" {
    run_collector "$TMPROOT/missing/textfile_collector" '
for _ in range(3):
    mod.FailoverMetricsCollector.export_wan_quality_prometheus(fake, data)
    mod.FailoverMetricsCollector.export_dns_detailed_prometheus(fake, {"eth0": {}})
print("done")
'
    [ "$status" -eq 0 ]
    [[ "$output" == *"done"* ]]
    [ "$(grep -c "Cannot write to $TMPROOT/missing/textfile_collector" <<< "$output")" -eq 1 ]
    [[ "$output" == *"(missing)"* ]]
    [[ "$output" == *"emergency failback stays off"* ]]
    [[ "$output" != *"Traceback"* ]]
    [ ! -e "$TMPROOT/missing" ]
}

@test "collector: a read-only textfile directory warns as not writable" {
    [[ $EUID -ne 0 ]] || skip "root writes anywhere"
    mkdir -p "$TMPROOT/ro"
    chmod 555 "$TMPROOT/ro"
    run_collector "$TMPROOT/ro" '
mod.FailoverMetricsCollector.export_wan_quality_prometheus(fake, data)
'
    chmod 755 "$TMPROOT/ro"
    [[ "$output" == *"Cannot write to $TMPROOT/ro"* ]]
    [[ "$output" == *"(not writable)"* ]]
    [[ "$output" != *"Traceback"* ]]
}

@test "collector: a writable textfile directory gets wan_quality.prom" {
    mkdir -p "$TMPROOT/textfile"
    run_collector "$TMPROOT/textfile" '
mod.FailoverMetricsCollector.export_wan_quality_prometheus(fake, data)
'
    [ "$status" -eq 0 ]
    [[ "$output" != *"Cannot write to"* ]]
    grep -q '^wan_latency_milliseconds{interface="eth0",type="primary"} 12.5$' "$TMPROOT/textfile/wan_quality.prom"
}

@test "collector: the directory turning writable is logged once" {
    run_collector "$TMPROOT/later" '
mod._writable_textfile_dir()
Path(sys.argv[2]).mkdir()
print("dir:", mod._writable_textfile_dir())
mod._writable_textfile_dir()
'
    [[ "$output" == *"dir: $TMPROOT/later"* ]]
    [ "$(grep -c "is writable again" <<< "$output")" -eq 1 ]
}

# --- install.sh ---------------------------------------------------------------

# Source ensure_textfile_dir() from install.sh with TEXTFILE_DIR at $1 and
# install/runuser replaced by recorders; runuser exits with $2.
run_ensure_textfile_dir() {
    local fn
    fn=$(sed -n '/^ensure_textfile_dir() {/,/^}/p' "${TEST_REPO_ROOT}/install.sh")
    run bash -c '
        TEXTFILE_DIR="$1"
        RUNUSER_RC="$2"
        install() { echo "install $*"; mkdir -p "${@: -1}"; }
        runuser() { echo "runuser $*"; return "$RUNUSER_RC"; }
        eval "$3"
        ensure_textfile_dir
    ' _ "$1" "$2" "$fn"
}

@test "install.sh: calls ensure_textfile_dir once the collector user exists" {
    run sed -n '/^main() {/,/^}/p' "${TEST_REPO_ROOT}/install.sh"
    [[ "$output" == *"ensure_collector_user"$'\n'"    ensure_textfile_dir"* ]]
}

@test "install.sh: creates a missing textfile directory for the collector's group" {
    run_ensure_textfile_dir "$TMPROOT/var/node_exporter/textfile_collector" 0
    [ "$status" -eq 0 ]
    [[ "$output" == *"install -d -m 755 $TMPROOT/var/node_exporter"* ]]
    [[ "$output" == *"install -d -m 2775 -o root -g linux-dual-wan-failover $TMPROOT/var/node_exporter/textfile_collector"* ]]
    [[ "$output" == *"Created $TMPROOT/var/node_exporter/textfile_collector"* ]]
    [[ "$output" != *"runuser"* ]]
}

@test "install.sh: leaves an existing parent directory alone" {
    mkdir -p "$TMPROOT/var/node_exporter"
    run_ensure_textfile_dir "$TMPROOT/var/node_exporter/textfile_collector" 0
    [[ "$output" != *"install -d -m 755"* ]]
    [[ "$output" == *"install -d -m 2775"* ]]
}

@test "install.sh: an existing directory the collector can write to stays as it is" {
    mkdir -p "$TMPROOT/textfile"
    run_ensure_textfile_dir "$TMPROOT/textfile" 0
    [ "$status" -eq 0 ]
    [[ "$output" == *"runuser -u linux-dual-wan-failover -- test -w $TMPROOT/textfile -a -x $TMPROOT/textfile"* ]]
    [[ "$output" != *"install "* ]]
    [[ "$output" != *"WARNING"* ]]
}

@test "install.sh: warns when the collector cannot write to an existing directory" {
    mkdir -p "$TMPROOT/textfile"
    run_ensure_textfile_dir "$TMPROOT/textfile" 1
    [ "$status" -eq 0 ]
    [[ "$output" != *"install "* ]]
    [[ "$output" == *"WARNING: the metrics collector cannot write to $TMPROOT/textfile"* ]]
}

@test "install.sh: warns about missing runtime commands such as bc" {
    # Without bc, test_wan_quality() printed an empty overall_score, the
    # collector rejected the JSON and wan_quality.prom was never written.
    local fn bin="$TMPROOT/bin"
    fn=$(sed -n '/^RUNTIME_COMMANDS=/p; /^warn_missing_commands() {/,/^}/p' "${TEST_REPO_ROOT}/install.sh")
    mkdir -p "$bin"
    for cmd in ip ping dig curl python3; do
        printf '#!/bin/sh\n' > "$bin/$cmd"
        chmod +x "$bin/$cmd"
    done
    run env PATH="$bin" "$BASH" -c 'eval "$1"; warn_missing_commands' _ "$fn"
    [ "$status" -eq 0 ]
    [[ "$output" == *"WARNING: not found: bc jq."* ]]

    for cmd in bc jq; do
        printf '#!/bin/sh\n' > "$bin/$cmd"
        chmod +x "$bin/$cmd"
    done
    run env PATH="$bin" "$BASH" -c 'eval "$1"; warn_missing_commands' _ "$fn"
    [ -z "$output" ]
    run sed -n '/^main() {/,/^}/p' "${TEST_REPO_ROOT}/install.sh"
    [[ "$output" == *"warn_missing_commands"* ]]
}

# --- failover-monitor log lines -----------------------------------------------

@test "failover-monitor: log lines name the configured interfaces, not eth0/lte0" {
    # The scores were labelled eth0= and lte0= whatever PRIMARY_IFACE and
    # BACKUP_IFACE said, so a wlan0 backup showed up in the journal as lte0.
    run grep -nE '(^|[^_a-z])(eth0|lte0)(=|: )\$' "${SRC_DIR}/services/failover-monitor.sh"
    [ "$status" -eq 1 ]
}
