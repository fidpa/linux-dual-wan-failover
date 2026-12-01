#!/usr/bin/env bats
# SPDX-License-Identifier: MIT

setup() {
    TOOL="$BATS_TEST_DIRNAME/../../src/tools/diagnose-service-health.sh"

    mkdir -p "$BATS_TEST_TMPDIR/bin"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"

    export MOCK_MODE="healthy"

    cat > "$BATS_TEST_TMPDIR/bin/systemctl" <<'MOCK'
#!/usr/bin/env bash

[[ "$1" == "show" ]] || exit 2

if [[ "$MOCK_MODE" == "unknown" ]]; then
    exit 1
fi

if [[ "$MOCK_MODE" == "failed" &&
      "$2" == "route-guardian.service" ]]; then
    printf '%s\n' \
        LoadState=loaded \
        ActiveState=failed \
        SubState=failed \
        Result=exit-code \
        NRestarts=3
else
    printf '%s\n' \
        LoadState=loaded \
        ActiveState=active \
        SubState=running \
        Result=success \
        NRestarts=0
fi
MOCK

    chmod +x "$BATS_TEST_TMPDIR/bin/systemctl"
}

@test "reports all four core services" {
    run bash "$TOOL"
    [ "$status" -eq 0 ]
    jq -e '.expected_services == 4' <<< "$output"
}

@test "reports healthy service availability" {
    run bash "$TOOL"
    jq -e '
        .status == "all-running" and
        .running_services == 4
    ' <<< "$output"
}

@test "detects failed guardian service" {
    export MOCK_MODE="failed"
    run bash "$TOOL"
    jq -e '
        .status == "degraded" and
        .running_services == 3
    ' <<< "$output"
}

@test "preserves restart counts" {
    export MOCK_MODE="failed"
    run bash "$TOOL"
    jq -e '
        .services[] |
        select(.unit == "route-guardian.service") |
        .restart_count == 3
    ' <<< "$output"
}

@test "distinguishes unavailable systemd information" {
    export MOCK_MODE="unknown"
    run bash "$TOOL"
    jq -e '
        .status == "unknown" and
        .unknown_services == 4
    ' <<< "$output"
}
