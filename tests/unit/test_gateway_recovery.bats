#!/usr/bin/env bats
# SPDX-License-Identifier: MIT
#
# Tests for emergency_restore_any_route() in src/lib/routing.sh. Until v0.14.0
# it read DSL_GATEWAY / LTE_GATEWAY, which failover-monitor never sets, and
# fell back to the documentation addresses 192.0.2.1 and 192.0.2.10: the
# emergency path could never restore a real route.
#
# The function is loaded on its own (routing.sh has side effects when sourced:
# readonly lock settings, state variables). Its collaborators are mocked below.
#
# Based on the tests in PR #3 by ChristophKomenda.

load '../helpers'

setup() {
    export PRIMARY_IFACE=eth0
    export BACKUP_IFACE=wlan0
    export PRIMARY_GATEWAY=""
    export BACKUP_GATEWAY=""
    export PRIMARY_METRIC_NORMAL=50
    export BACKUP_METRIC=200

    export MOCK_PRIMARY_GW="192.168.178.1"
    export MOCK_BACKUP_GW="172.20.10.1"
    export MOCK_PRIMARY_UP=1
    export MOCK_BACKUP_UP=1

    eval "$(sed -n '/^emergency_restore_any_route() {/,/^}/p' "${SRC_DIR}/lib/routing.sh")"
}

log() { :; }

send_notification() { :; }

_interface_link_up() {
    case "$1" in
        eth0) [[ "$MOCK_PRIMARY_UP" == 1 ]] ;;
        wlan0) [[ "$MOCK_BACKUP_UP" == 1 ]] ;;
        *) return 1 ;;
    esac
}

get_gateway_for_interface() {
    case "$1" in
        eth0)
            [[ -n "$MOCK_PRIMARY_GW" ]] || return 1
            printf '%s\n' "$MOCK_PRIMARY_GW"
            ;;
        wlan0)
            [[ -n "$MOCK_BACKUP_GW" ]] || return 1
            printf '%s\n' "$MOCK_BACKUP_GW"
            ;;
        *)
            return 1
            ;;
    esac
}

# Prints every call instead of changing routes.
ip() {
    printf '%s\n' "$*"
    return 0
}

@test "recovery: discovers the primary gateway" {
    run emergency_restore_any_route

    [ "$status" -eq 0 ]
    [[ "$output" == *"via 192.168.178.1 dev eth0 metric 50"* ]]
}

@test "recovery: discovers the backup gateway when the primary is down" {
    MOCK_PRIMARY_UP=0

    run emergency_restore_any_route

    [ "$status" -eq 0 ]
    [[ "$output" == *"via 172.20.10.1 dev wlan0 metric 200"* ]]
}

@test "recovery: falls back to the backup when the primary gateway is unknown" {
    MOCK_PRIMARY_GW=""

    run emergency_restore_any_route

    [ "$status" -eq 0 ]
    [[ "$output" == *"via 172.20.10.1 dev wlan0"* ]]
    [[ "$output" != *"dev eth0"* ]]
}

@test "recovery: a configured gateway wins over discovery" {
    PRIMARY_GATEWAY="10.0.0.1"

    run emergency_restore_any_route

    [ "$status" -eq 0 ]
    [[ "$output" == *"via 10.0.0.1 dev eth0"* ]]
}

@test "recovery: uses BACKUP_METRIC for the backup route" {
    MOCK_PRIMARY_UP=0
    BACKUP_METRIC=350

    run emergency_restore_any_route

    [ "$status" -eq 0 ]
    [[ "$output" == *"dev wlan0 metric 350"* ]]
}

@test "recovery: adds no route without a known gateway" {
    MOCK_PRIMARY_GW=""
    MOCK_BACKUP_GW=""

    run emergency_restore_any_route

    [ "$status" -ne 0 ]
    [ -z "$output" ]
}

# --- Intermittent backup connectivity --------------------

@test "recovery: unavailable backup becomes eligible after reconnect" {
    MOCK_PRIMARY_UP=0
    MOCK_BACKUP_UP=0

    run emergency_restore_any_route
    [ "$status" -ne 0 ]
    [ -z "$output" ]

    MOCK_BACKUP_UP=1

    run emergency_restore_any_route
    [ "$status" -eq 0 ]
    [[ "$output" == *"via 172.20.10.1 dev wlan0 metric 200"* ]]
}

@test "recovery: backup without a gateway becomes eligible after DHCP" {
    MOCK_PRIMARY_UP=0
    MOCK_BACKUP_GW=""

    run emergency_restore_any_route
    [ "$status" -ne 0 ]
    [ -z "$output" ]

    MOCK_BACKUP_GW="198.51.100.1"

    run emergency_restore_any_route
    [ "$status" -eq 0 ]
    [[ "$output" == *"via 198.51.100.1 dev wlan0 metric 200"* ]]
}

@test "recovery: disconnected backup is not used despite a known gateway" {
    MOCK_PRIMARY_UP=0
    MOCK_BACKUP_UP=0
    MOCK_BACKUP_GW="198.51.100.1"

    run emergency_restore_any_route
    [ "$status" -ne 0 ]
    [ -z "$output" ]
}

@test "recovery: primary remains preferred while both links are available" {
    MOCK_PRIMARY_UP=1
    MOCK_BACKUP_UP=1

    run emergency_restore_any_route
    [ "$status" -eq 0 ]
    [[ "$output" == *"dev eth0 metric 50"* ]]
    [[ "$output" != *"dev wlan0"* ]]
}

@test "recovery: observes a new backup gateway after reconnect" {
    MOCK_PRIMARY_UP=0
    MOCK_BACKUP_GW="192.0.2.1"

    run emergency_restore_any_route
    [ "$status" -eq 0 ]
    [[ "$output" == *"via 192.0.2.1 dev wlan0"* ]]

    MOCK_BACKUP_GW="198.51.100.1"

    run emergency_restore_any_route
    [ "$status" -eq 0 ]
    [[ "$output" == *"via 198.51.100.1 dev wlan0"* ]]
    [[ "$output" != *"192.0.2.1"* ]]
}
