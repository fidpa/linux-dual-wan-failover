#!/usr/bin/env bats
# SPDX-License-Identifier: MIT

setup() {
    TOOL="$BATS_TEST_DIRNAME/../../src/tools/diagnose-runtime.sh"

    export STATE_DIR="$BATS_TEST_TMPDIR/state"
    export MOCK_SELECTED_WAN="eth0"

    mkdir -p "$STATE_DIR" "$BATS_TEST_TMPDIR/bin"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"

    cat > "$BATS_TEST_TMPDIR/bin/ip" <<'MOCK'
#!/usr/bin/env bash
if [[ -n "$MOCK_SELECTED_WAN" ]]; then
    echo "1.1.1.1 dev $MOCK_SELECTED_WAN"
else
    exit 2
fi
MOCK

    chmod +x "$BATS_TEST_TMPDIR/bin/ip"

    printf 'eth0' > "$STATE_DIR/active_wan"

    write_metrics 100 0
}

write_metrics() {
    printf \
        '{"primary_interface":"eth0","backup_interface":"wlan0","primary_score":%s,"backup_score":%s}\n' \
        "$1" "$2" > "$STATE_DIR/connection_metrics"
}

@test "reports matching runtime and kernel WAN" {
    run bash "$TOOL"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Routing consistency: consistent"* ]]
}

@test "reports runtime routing mismatch" {
    export MOCK_SELECTED_WAN="wlan0"
    run bash "$TOOL"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Routing consistency: mismatch"* ]]
}

@test "reports degraded redundancy when backup scores zero" {
    run bash "$TOOL"
    [[ "$output" == *"Reported redundancy: degraded"* ]]
}

@test "reports degraded redundancy when primary scores zero" {
    write_metrics 0 100
    run bash "$TOOL"
    [[ "$output" == *"Reported redundancy: degraded"* ]]
}

@test "reports both links scored without claiming reachability" {
    write_metrics 100 80
    run bash "$TOOL"
    [[ "$output" == *"Reported redundancy: both-links-scored"* ]]
}

@test "reports unavailable when both scores are zero" {
    write_metrics 0 0
    run bash "$TOOL"
    [[ "$output" == *"Reported redundancy: unavailable"* ]]
}

@test "handles missing runtime files" {
    rm -f "$STATE_DIR/active_wan"
    rm -f "$STATE_DIR/connection_metrics"
    run bash "$TOOL"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Routing consistency: unknown"* ]]
    [[ "$output" == *"Reported redundancy: unknown"* ]]
}

@test "handles malformed metrics" {
    echo 'invalid' > "$STATE_DIR/connection_metrics"
    run bash "$TOOL"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Reported redundancy: unknown"* ]]
}

@test "handles unavailable kernel route" {
    export MOCK_SELECTED_WAN=""
    run bash "$TOOL"
    [[ "$output" == *"Routing consistency: unknown"* ]]
}

@test "rejects invalid score ranges" {
    write_metrics 101 -1
    run bash "$TOOL"
    [[ "$output" == *"Reported redundancy: unknown"* ]]
}
