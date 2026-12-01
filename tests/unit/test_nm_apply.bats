#!/usr/bin/env bats
# SPDX-License-Identifier: MIT
#
# NetworkManager settings that reach the running connection, and the primary
# metric swap built on them. Until v0.15.2 _swap_primary_metric changed only
# the profile (`nmcli connection modify`): the connection active on eth0 kept
# metric 50, and NetworkManager put its DHCP default route back at 50 on each
# renewal while failed over, in front of the backup (issue #6). It also read
# NM_PRIMARY_CONNECTION, while the config documents PRIMARY_NM_CONNECTION.

load '../helpers'

setup() {
    setup_test_env
    CALLS="$TMPROOT/calls"
    ROUTES="$TMPROOT/routes"
    : > "$CALLS"
    : > "$ROUTES"
    export MOCK_ACTIVE_ID="WAN-Primary"
    export MOCK_ACTIVE_UUID="00000000-0000-0000-0000-000000000001"
    export MOCK_CONN_RC=0
    export MOCK_DEV_RC=0
    source "${SRC_DIR}/lib/nm-apply.sh"
}

teardown() {
    teardown_test_env
}

log() { printf 'LOG %s %s\n' "$1" "$2" >> "$CALLS"; }

nmcli() {
    case "$*" in
        "connection modify "*)
            printf 'nmcli %s\n' "$*" >> "$CALLS"
            return "$MOCK_CONN_RC"
            ;;
        "device modify "*)
            printf 'nmcli %s\n' "$*" >> "$CALLS"
            return "$MOCK_DEV_RC"
            ;;
        *"GENERAL.CONNECTION,GENERAL.CON-UUID device show"*)
            # Two lines, both empty when nothing is active (NetworkManager 1.52).
            printf '%s\n%s\n' "$MOCK_ACTIVE_ID" "$MOCK_ACTIVE_UUID"
            ;;
        *) return 0 ;;
    esac
}

# --- nm_set_property ------------------------------------------------------------

@test "nm_set_property: changes the profile and the running connection" {
    run nm_set_property WAN-Primary eth0 ipv4.route-metric 500
    [ "$status" -eq 0 ]
    grep -qx 'nmcli connection modify WAN-Primary ipv4.route-metric 500' "$CALLS"
    grep -qx 'nmcli device modify eth0 ipv4.route-metric 500' "$CALLS"
}

@test "nm_set_property: a connection configured by UUID counts as active" {
    run nm_set_property 00000000-0000-0000-0000-000000000001 eth0 ipv4.route-metric 500
    [ "$status" -eq 0 ]
    grep -qx 'nmcli device modify eth0 ipv4.route-metric 500' "$CALLS"
}

@test "nm_set_property: leaves the device alone when another connection runs on it" {
    MOCK_ACTIVE_ID="Other"
    MOCK_ACTIVE_UUID="00000000-0000-0000-0000-000000000009"
    run nm_set_property WAN-Primary eth0 ipv4.route-metric 500
    [ "$status" -eq 0 ]
    grep -q 'connection modify' "$CALLS"
    ! grep -q 'device modify' "$CALLS"
}

@test "nm_set_property: leaves the device alone when nothing runs on it" {
    MOCK_ACTIVE_ID=""
    MOCK_ACTIVE_UUID=""
    run nm_set_property WAN-Primary eth0 ipv4.route-metric 500
    [ "$status" -eq 0 ]
    ! grep -q 'device modify' "$CALLS"
}

@test "nm_set_property: fails when the profile cannot be changed" {
    MOCK_CONN_RC=10
    run nm_set_property WAN-Primary eth0 ipv4.route-metric 500
    [ "$status" -eq 1 ]
    ! grep -q 'device modify' "$CALLS"
}

@test "nm_set_property: a failed device modify warns and still succeeds" {
    MOCK_DEV_RC=10
    run nm_set_property WAN-Primary eth0 ipv4.route-metric 500
    [ "$status" -eq 0 ]
    grep -q '^LOG WARNING NetworkManager did not apply ipv4.route-metric=500' "$CALLS"
}

# --- _swap_primary_metric -------------------------------------------------------

# Default routes in $ROUTES, one per line as `ip -4 route show default` prints
# them. With MOCK_NM_READD=1, NetworkManager puts its metric-500 route back
# once, right after a delete found nothing left on the interface: the moment
# between the old delete-all loop and its `ip route add`.
nm_readd() {
    if [[ "${MOCK_NM_READD:-0}" == 1 ]]; then
        MOCK_NM_READD=0
        echo "default via 198.51.100.1 dev eth0 proto dhcp src 198.51.100.58 metric 500" >> "$ROUTES"
    fi
}

ip() {
    printf 'ip %s\n' "$*" >> "$CALLS"
    local args="$*"
    case "$args" in
        "route show default dev "* | "-4 route show default dev "*)
            grep " dev ${args##* } " "$ROUTES" || true
            ;;
        "route del default dev "*" metric "*)
            local m="${args##* }"
            if [[ "$m" == 0 ]]; then
                # The kernel's metric 0 is a route printed without a metric field.
                grep -qv ' metric [0-9]*$' "$ROUTES" || return 2
                sed -i '/ metric [0-9]*$/!d' "$ROUTES"
            else
                grep -q " metric ${m}\$" "$ROUTES" || return 2
                sed -i "/ metric ${m}\$/d" "$ROUTES"
            fi
            ;;
        "route del default dev "*)
            local first
            first=$(grep -m1 " dev ${args##* } " "$ROUTES") || { nm_readd; return 2; }
            sed -i "\\|^${first}\$|d" "$ROUTES"
            ;;
        "route add default via "*)
            local m="${args##* }"
            ! grep -q " metric ${m}\$" "$ROUTES" || return 2
            echo "default via ${args#route add default via }" >> "$ROUTES"
            ;;
        "route replace default via "*)
            local m="${args##* }"
            [[ "$m" != "${MOCK_REPLACE_FAIL_METRIC:-}" ]] || return 2
            sed -i "/ metric ${m}\$/d" "$ROUTES"
            echo "default via ${args#route replace default via }" >> "$ROUTES"
            ;;
        *) return 0 ;;
    esac
}

cat() {
    if [[ "$1" == /sys/class/net/*/carrier ]]; then
        echo "${MOCK_CARRIER:-1}"
    else
        command cat "$@"
    fi
}

load_swap() {
    eval "$(sed -n '/^_swap_primary_metric() {/,/^}/p' "${SRC_DIR}/lib/routing.sh")"
}

@test "swap: demotes the primary in the profile and the running connection" {
    load_swap
    export PRIMARY_IFACE=eth0 PRIMARY_NM_CONNECTION=WAN-Primary
    echo "default via 198.51.100.1 dev eth0 proto dhcp src 198.51.100.58 metric 50" > "$ROUTES"
    run _swap_primary_metric 50 500
    [ "$status" -eq 0 ]
    grep -qx 'nmcli connection modify WAN-Primary ipv4.route-metric 500' "$CALLS"
    grep -qx 'nmcli device modify eth0 ipv4.route-metric 500' "$CALLS"
    grep -qx 'default via 198.51.100.1 dev eth0 metric 500' "$ROUTES"
    ! grep -q ' metric 50$' "$ROUTES"
}

@test "swap: a route NetworkManager re-adds at the target metric does not trigger the restore" {
    load_swap
    export PRIMARY_IFACE=eth0 PRIMARY_NM_CONNECTION=WAN-Primary
    export MOCK_NM_READD=1
    printf '%s\n' "default via 198.51.100.1 dev eth0 metric 50" \
        "default via 198.51.100.1 dev eth0 proto dhcp src 198.51.100.58 metric 500" > "$ROUTES"
    run _swap_primary_metric 50 500
    [ "$status" -eq 0 ]
    ! grep -q 'restoring metric' "$CALLS"
    ! grep -q ' metric 50$' "$ROUTES"
    [ "$(grep -c ' metric 500$' "$ROUTES")" -eq 1 ]
}

@test "swap: a primary route without a metric field is removed" {
    load_swap
    export PRIMARY_IFACE=eth0 PRIMARY_NM_CONNECTION=WAN-Primary
    printf '%s\n' "default via 198.51.100.1 dev eth0 proto static" \
        "default via 198.51.100.1 dev eth0 metric 50" > "$ROUTES"
    run _swap_primary_metric 50 500
    [ "$status" -eq 0 ]
    run cat "$ROUTES"
    [ "$output" = "default via 198.51.100.1 dev eth0 metric 500" ]
}

@test "swap: without carrier only NetworkManager changes and the primary's routes go" {
    load_swap
    export PRIMARY_IFACE=eth0 PRIMARY_NM_CONNECTION=WAN-Primary
    export MOCK_CARRIER=0
    echo "default via 198.51.100.1 dev eth0 metric 50" > "$ROUTES"
    run _swap_primary_metric 50 500
    [ "$status" -eq 0 ]
    grep -qx 'nmcli connection modify WAN-Primary ipv4.route-metric 500' "$CALLS"
    [ ! -s "$ROUTES" ]
    ! grep -q 'route replace' "$CALLS"
}

@test "swap: a failed swap puts NetworkManager back to the old metric too" {
    load_swap
    export PRIMARY_IFACE=eth0 PRIMARY_NM_CONNECTION=WAN-Primary
    export MOCK_REPLACE_FAIL_METRIC=500
    echo "default via 198.51.100.1 dev eth0 metric 50" > "$ROUTES"
    run _swap_primary_metric 50 500
    [ "$status" -eq 1 ]
    grep -qx 'default via 198.51.100.1 dev eth0 metric 50' "$ROUTES"
    # Forward to 500, then back to 50, in profile and running connection.
    [ "$(grep -c '^nmcli connection modify WAN-Primary ipv4.route-metric' "$CALLS")" -eq 2 ]
    [ "$(grep '^nmcli connection modify WAN-Primary' "$CALLS" | tail -1)" = 'nmcli connection modify WAN-Primary ipv4.route-metric 50' ]
    [ "$(grep '^nmcli device modify eth0' "$CALLS" | tail -1)" = 'nmcli device modify eth0 ipv4.route-metric 50' ]
}

@test "swap: without PRIMARY_NM_CONNECTION the interface name is the connection" {
    load_swap
    export PRIMARY_IFACE=eth0
    unset PRIMARY_NM_CONNECTION NM_PRIMARY_CONNECTION
    MOCK_ACTIVE_ID="eth0"
    echo "default via 198.51.100.1 dev eth0 metric 50" > "$ROUTES"
    run _swap_primary_metric 50 500
    grep -qx 'nmcli connection modify eth0 ipv4.route-metric 500' "$CALLS"
}

# --- route-guardian repairs --------------------------------------------------------

@test "route-guardian: NetworkManager repairs go through nm_set_property" {
    # The metric and never-default repairs changed only the profile as well.
    run grep -nE 'nmcli connection modify "\$connection" ipv4\.(route-metric|never-default yes)' \
        "${SRC_DIR}/services/route-guardian.sh"
    [ "$status" -eq 1 ]
    grep -q 'nm_set_property "$connection" "$nm_iface" ipv4.route-metric "$expected_metric"' "${SRC_DIR}/services/route-guardian.sh"
    grep -q 'nm_set_property "$connection" "$LTE_INTERFACE" ipv4.never-default yes' "${SRC_DIR}/services/route-guardian.sh"
}

# --- Connection recovery and reactivation -----------------

@test "recovery: applies the metric after the configured connection becomes active" {
    MOCK_ACTIVE_ID=""
    MOCK_ACTIVE_UUID=""

    run nm_set_property WAN-Primary eth0 ipv4.route-metric 500

    [ "$status" -eq 0 ]
    ! grep -q '^nmcli device modify' "$CALLS"

    MOCK_ACTIVE_ID="WAN-Primary"
    MOCK_ACTIVE_UUID="00000000-0000-0000-0000-000000000001"

    run nm_set_property WAN-Primary eth0 ipv4.route-metric 500

    [ "$status" -eq 0 ]
    grep -qx 'nmcli device modify eth0 ipv4.route-metric 500' "$CALLS"
}

@test "recovery: restores the normal metric on the active connection" {
    run nm_set_property WAN-Primary eth0 ipv4.route-metric 500
    [ "$status" -eq 0 ]

    run nm_set_property WAN-Primary eth0 ipv4.route-metric 50
    [ "$status" -eq 0 ]

    [ "$(grep '^nmcli device modify' "$CALLS" | tail -1)" = \
        "nmcli device modify eth0 ipv4.route-metric 50" ]
}

@test "recovery: repeated application keeps the requested metric" {
    run nm_set_property WAN-Primary eth0 ipv4.route-metric 500
    [ "$status" -eq 0 ]

    run nm_set_property WAN-Primary eth0 ipv4.route-metric 500
    [ "$status" -eq 0 ]

    [ "$(grep -c '^nmcli device modify eth0 ipv4.route-metric 500$' "$CALLS")" -eq 2 ]
}

@test "recovery: a temporary device modification failure can recover" {
    MOCK_DEV_RC=10

    run nm_set_property WAN-Primary eth0 ipv4.route-metric 500
    [ "$status" -eq 0 ]

    MOCK_DEV_RC=0

    run nm_set_property WAN-Primary eth0 ipv4.route-metric 500
    [ "$status" -eq 0 ]

    [ "$(grep -c '^nmcli device modify eth0 ipv4.route-metric 500$' "$CALLS")" -eq 2 ]
}
