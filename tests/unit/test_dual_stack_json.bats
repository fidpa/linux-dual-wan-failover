#!/usr/bin/env bats
# SPDX-License-Identifier: MIT

setup() {
    TOOL="$BATS_TEST_DIRNAME/../../src/tools/diagnose-dual-stack-json.sh"

    mkdir -p "$BATS_TEST_TMPDIR/bin"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"

    export MOCK_IPV4="eth0"
    export MOCK_IPV6="wlan0"

    cat > "$BATS_TEST_TMPDIR/bin/ip" <<'MOCK'
#!/usr/bin/env bash

case "$*" in
    "-j -4 route get "*)
        dev="$MOCK_IPV4"
        ;;
    "-j -6 route get "*)
        dev="$MOCK_IPV6"
        ;;
    *)
        exit 2
        ;;
esac

[[ -n "$dev" ]] || exit 2

printf '[{"dev":"%s"}]\n' "$dev"
MOCK

    chmod +x "$BATS_TEST_TMPDIR/bin/ip"
}

@test "returns valid versioned JSON" {
    run bash "$TOOL"
    [ "$status" -eq 0 ]
    jq -e '.schema_version == 1' <<< "$output"
}

@test "reports divergent IPv4 and IPv6 routes" {
    run bash "$TOOL"
    jq -e '.divergent_interfaces == true' <<< "$output"
}

@test "reports matching selected interfaces" {
    export MOCK_IPV6="eth0"
    run bash "$TOOL"
    jq -e '.divergent_interfaces == false' <<< "$output"
}

@test "represents missing IPv6 routes as null" {
    export MOCK_IPV6=""
    run bash "$TOOL"
    jq -e '
        .ipv6_selected_interface == null and
        .ipv6_route_available == false and
        .divergent_interfaces == null
    ' <<< "$output"
}

@test "represents missing routes in both families" {
    export MOCK_IPV4=""
    export MOCK_IPV6=""
    run bash "$TOOL"
    jq -e '
        .ipv4_route_available == false and
        .ipv6_route_available == false
    ' <<< "$output"
}

@test "does not claim active connectivity testing" {
    run bash "$TOOL"
    jq -e '.active_probes_performed == false' <<< "$output"
}
