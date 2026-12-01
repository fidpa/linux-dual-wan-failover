#!/usr/bin/env bats
# SPDX-License-Identifier: MIT

setup() {
    TOOL="$BATS_TEST_DIRNAME/../../src/tools/diagnose-state-freshness.sh"

    export STATE_DIR="$BATS_TEST_TMPDIR/state"
    export MAX_AGE=60

    mkdir -p "$STATE_DIR" "$BATS_TEST_TMPDIR/bin"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"

    cat > "$BATS_TEST_TMPDIR/bin/date" <<'MOCK'
#!/usr/bin/env bash
echo 1000
MOCK

    chmod +x "$BATS_TEST_TMPDIR/bin/date"
}

write_timestamp() {
    printf '{"timestamp":%s}\n' "$1" \
        > "$STATE_DIR/connection_metrics"
}

@test "recognises fresh telemetry" {
    write_timestamp 990
    run bash "$TOOL"
    jq -e '.status == "fresh" and .age_seconds == 10' <<< "$output"
}

@test "recognises stale telemetry" {
    write_timestamp 900
    run bash "$TOOL"
    jq -e '.status == "stale"' <<< "$output"
}

@test "handles exact freshness threshold" {
    write_timestamp 940
    run bash "$TOOL"
    jq -e '.status == "fresh"' <<< "$output"
}

@test "reports missing telemetry" {
    run bash "$TOOL"
    jq -e '.status == "missing" and .age_seconds == null' <<< "$output"
}

@test "reports malformed telemetry" {
    echo 'invalid' > "$STATE_DIR/connection_metrics"
    run bash "$TOOL"
    jq -e '.status == "invalid"' <<< "$output"
}

@test "reports timestamps in the future" {
    write_timestamp 1100
    run bash "$TOOL"
    jq -e '.status == "future-timestamp"' <<< "$output"
}

@test "rejects fractional timestamps" {
    write_timestamp 990.5
    run bash "$TOOL"
    jq -e '.status == "invalid"' <<< "$output"
}

@test "rejects invalid freshness thresholds" {
    export MAX_AGE=invalid
    run bash "$TOOL"
    [ "$status" -eq 1 ]
}
