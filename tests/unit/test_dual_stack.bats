#!/usr/bin/env bats
# SPDX-License-Identifier: MIT

setup() {
    TOOL="$BATS_TEST_DIRNAME/../../src/tools/diagnose-dual-stack.sh"

    mkdir -p "$BATS_TEST_TMPDIR/bin"
    export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
    export TEST_SCENARIO="missing"

    cat > "$BATS_TEST_TMPDIR/bin/ip" <<'MOCK'
#!/usr/bin/env bash

case "$*" in
    "link show dev missing0")
        exit 1
        ;;
    "link show dev "*)
        exit 0
        ;;
    "-4 route show default dev eth0")
        echo "default via 192.0.2.1 dev eth0 metric 50"
        ;;
    "-4 route show default dev wlan0")
        echo "default via 192.0.2.2 dev wlan0 metric 200"
        ;;
    "-6 route show default dev eth0")
        if [[ "$TEST_SCENARIO" == "healthy" ]]; then
            echo "default via fe80::1 dev eth0 metric 50"
        fi
        ;;
    "-6 route show default dev wlan0")
        if [[ "$TEST_SCENARIO" == "divergent" ]]; then
            echo "default via fe80::2 dev wlan0 metric 200"
        fi
        ;;
    "-6 -o addr show dev eth0 scope global")
        echo "2: eth0 inet6 fd00::10/64 scope global"
        ;;
    "-6 -o addr show dev wlan0 scope global")
        echo "3: wlan0 inet6 2001:db8::20/64 scope global"
        ;;
    "-4 route get 1.1.1.1")
        echo "1.1.1.1 via 192.0.2.1 dev eth0"
        ;;
    "-6 route get 2606:4700:4700::1111")
        case "$TEST_SCENARIO" in
            healthy)
                echo "2606:4700:4700::1111 dev eth0"
                ;;
            divergent)
                echo "2606:4700:4700::1111 dev wlan0"
                ;;
            *)
                exit 2
                ;;
        esac
        ;;
    *)
        exit 2
        ;;
esac
MOCK

    cat > "$BATS_TEST_TMPDIR/bin/nmcli" <<'MOCK'
#!/usr/bin/env bash

case "$*" in
    *"device show eth0")
        echo "primary"
        ;;
    *"device show wlan0")
        echo "backup"
        ;;
    *"connection show id primary")
        echo "no"
        ;;
    *"connection show id backup")
        echo "yes"
        ;;
    *)
        exit 1
        ;;
esac
MOCK

    cat > "$BATS_TEST_TMPDIR/bin/ping" <<'MOCK'
#!/usr/bin/env bash

case "$1" in
    -4) exit 0 ;;
    -6) exit 1 ;;
    *) exit 2 ;;
esac
MOCK

    chmod +x "$BATS_TEST_TMPDIR/bin/"*
}

@test "detects IPv6 addresses without default routes" {
    run bash "$TOOL" eth0 wlan0
    [ "$status" -eq 0 ]
    [[ "$output" == *"IPv6 address without IPv6 default route"* ]]
    [[ "$output" == *"IPv6 route lookup: unavailable"* ]]
}

@test "recognises unique-local and global-unicast candidates" {
    run bash "$TOOL" eth0 wlan0
    [ "$status" -eq 0 ]
    [[ "$output" == *"IPv6 unique-local address: present"* ]]
    [[ "$output" == *"IPv6 global-unicast candidate: present"* ]]
}

@test "reports NetworkManager never-default policy" {
    run bash "$TOOL" eth0 wlan0
    [ "$status" -eq 0 ]
    [[ "$output" == *"IPv6 default route suppressed by profile"* ]]
}

@test "detects divergent IPv4 and IPv6 WAN selection" {
    export TEST_SCENARIO="divergent"
    run bash "$TOOL" eth0 wlan0
    [ "$status" -eq 0 ]
    [[ "$output" == *"IPv4 selected interface: eth0"* ]]
    [[ "$output" == *"IPv6 selected interface: wlan0"* ]]
    [[ "$output" == *"IPv4 and IPv6 select different interfaces"* ]]
}

@test "does not report divergent routing for matching WAN paths" {
    export TEST_SCENARIO="healthy"
    run bash "$TOOL" eth0 wlan0
    [ "$status" -eq 0 ]
    [[ "$output" != *"IPv4 and IPv6 select different interfaces"* ]]
}

@test "reports bounded IPv4 and IPv6 ICMP probes separately" {
    run bash "$TOOL" --probe eth0 wlan0
    [ "$status" -eq 0 ]
    [[ "$output" == *"IPv4 ICMP (eth0): reachable"* ]]
    [[ "$output" == *"IPv6 ICMP (eth0): no reply"* ]]
}

@test "does not perform active probes by default" {
    run bash "$TOOL" eth0 wlan0
    [ "$status" -eq 0 ]
    [[ "$output" != *"Interface-bound ICMP probes"* ]]
}

@test "handles unavailable interfaces gracefully" {
    run bash "$TOOL" eth0 missing0
    [ "$status" -eq 0 ]
    [[ "$output" == *"Interface unavailable"* ]]
}

@test "rejects duplicate interfaces" {
    run bash "$TOOL" eth0 eth0
    [ "$status" -eq 1 ]
}
