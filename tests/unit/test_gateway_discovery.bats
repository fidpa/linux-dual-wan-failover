#!/usr/bin/env bats
# SPDX-License-Identifier: MIT
#
# Tests for src/lib/gateway.sh. A backup WAN with ipv4.never-default=yes (which
# route-guardian enforces) has no IP4.GATEWAY in NetworkManager and no default
# route of its own, yet its DHCP lease carries the router. Until v0.14.0 only
# IP4.GATEWAY was asked, so the gateway stayed unknown.
#
# Based on the tests in PR #3 by ChristophKomenda.

load '../helpers'

setup() {
    export MOCK_GATEWAY=""
    export MOCK_DHCP=""
    export MOCK_NM_FAILURE=0
    export MOCK_ROUTE=""

    log() { :; }
    # shellcheck source=/dev/null
    source "${SRC_DIR}/lib/gateway.sh"
}

nmcli() {
    [[ "$MOCK_NM_FAILURE" == "1" ]] && return 1
    case "$2" in
        IP4.GATEWAY) printf '%s\n' "$MOCK_GATEWAY" ;;
        DHCP4.OPTION) printf '%s\n' "$MOCK_DHCP" ;;
        *) return 1 ;;
    esac
}

ip() {
    # Only "ip route show default dev <iface>" is expected here.
    [[ "$1 $2 $3" == "route show default" ]] || return 1
    [[ -n "$MOCK_ROUTE" ]] && printf '%s\n' "$MOCK_ROUTE"
    return 0
}

@test "gateway: prefers NetworkManager IPv4 gateway" {
    MOCK_GATEWAY="192.168.178.1"
    MOCK_DHCP="routers = 172.20.10.1"

    run get_gateway_from_nm eth0

    [ "$status" -eq 0 ]
    [ "$output" = "192.168.178.1" ]
}

@test "gateway: reads the router from pipe-separated DHCP options" {
    MOCK_DHCP="ip_address = 172.20.10.3 | requested_routers = 1 | routers = 172.20.10.1 | subnet_mask = 255.255.255.240"

    run get_gateway_from_nm wlan0

    [ "$status" -eq 0 ]
    [ "$output" = "172.20.10.1" ]
}

@test "gateway: reads the router from multiline DHCP options" {
    MOCK_GATEWAY="--"
    MOCK_DHCP=$'ip_address = 172.20.10.3\nrouters = 172.20.10.1'

    run get_gateway_from_nm wlan0

    [ "$status" -eq 0 ]
    [ "$output" = "172.20.10.1" ]
}

@test "gateway: rejects missing router option" {
    MOCK_DHCP="requested_routers = 1"

    run get_gateway_from_nm wlan0

    [ "$status" -ne 0 ]
    [ -z "$output" ]
}

@test "gateway: rejects invalid IPv4 address" {
    MOCK_DHCP="routers = 999.20.10.1"

    run get_gateway_from_nm wlan0

    [ "$status" -ne 0 ]
    [ -z "$output" ]
}

@test "gateway: handles unavailable NetworkManager data" {
    MOCK_NM_FAILURE=1

    run get_gateway_from_nm wlan0

    [ "$status" -ne 0 ]
    [ -z "$output" ]
}

@test "gateway: default route wins over NetworkManager" {
    MOCK_ROUTE="default via 10.0.0.1 proto dhcp src 10.0.0.5 metric 50"
    MOCK_GATEWAY="192.168.178.1"

    run get_gateway_for_interface eth0

    [ "$status" -eq 0 ]
    [ "$output" = "10.0.0.1" ]
}

@test "gateway: never-default backup without route falls back to the DHCP router" {
    MOCK_DHCP="ip_address = 172.20.10.3 | routers = 172.20.10.1"

    run get_gateway_for_interface wlan0

    [ "$status" -eq 0 ]
    [ "$output" = "172.20.10.1" ]
}

@test "gateway: unknown gateway fails instead of guessing" {
    run get_gateway_for_interface wlan0

    [ "$status" -ne 0 ]
    [ -z "$output" ]
}

# --- Dynamic gateway rediscovery --------------------------

@test "gateway: observes changed NetworkManager gateway data" {
    MOCK_GATEWAY="192.0.2.1"

    run get_gateway_for_interface wlan0
    [ "$status" -eq 0 ]
    [ "$output" = "192.0.2.1" ]

    MOCK_GATEWAY="198.51.100.1"

    run get_gateway_for_interface wlan0
    [ "$status" -eq 0 ]
    [ "$output" = "198.51.100.1" ]
}

@test "gateway: observes changed DHCP router options" {
    MOCK_DHCP="routers = 192.0.2.1"

    run get_gateway_for_interface wlan0
    [ "$status" -eq 0 ]
    [ "$output" = "192.0.2.1" ]

    MOCK_DHCP="routers = 198.51.100.1"

    run get_gateway_for_interface wlan0
    [ "$status" -eq 0 ]
    [ "$output" = "198.51.100.1" ]
}

@test "gateway: no stale gateway is returned after lease information disappears" {
    MOCK_DHCP="routers = 192.0.2.1"

    run get_gateway_for_interface wlan0
    [ "$status" -eq 0 ]

    MOCK_DHCP=""

    run get_gateway_for_interface wlan0
    [ "$status" -ne 0 ]
    [ -z "$output" ]
}

@test "gateway: discovery recovers after temporary NetworkManager failure" {
    MOCK_NM_FAILURE=1

    run get_gateway_for_interface wlan0
    [ "$status" -ne 0 ]

    MOCK_NM_FAILURE=0
    MOCK_DHCP="routers = 198.51.100.1"

    run get_gateway_for_interface wlan0
    [ "$status" -eq 0 ]
    [ "$output" = "198.51.100.1" ]
}

@test "gateway: rejects the unspecified IPv4 address" {
    MOCK_DHCP="routers = 0.0.0.0"

    run get_gateway_for_interface wlan0
    [ "$status" -ne 0 ]
    [ -z "$output" ]
}

@test "gateway: falls back to DHCP when NetworkManager reports zero" {
    MOCK_GATEWAY="0.0.0.0"
    MOCK_DHCP="routers = 198.51.100.1"

    run get_gateway_for_interface wlan0
    [ "$status" -eq 0 ]
    [ "$output" = "198.51.100.1" ]
}
