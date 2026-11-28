#!/usr/bin/env bats
# SPDX-License-Identifier: MIT
#
# Tests for route-guardian's default-route handling:
#
#   - Duplicate cleanup keeps the metric the current state expects. Until
#     v0.14.0 it kept the lowest metric, so during a failover it deleted the
#     demoted primary route (500) and put the failed WAN (50) back in front of
#     the backup (200). Reported in PR #4 by ChristophKomenda.
#   - Gateways come from the config or are looked up per cycle. Until v0.14.0
#     an empty PRIMARY_GATEWAY / BACKUP_GATEWAY became 192.0.2.1 / 192.0.2.10,
#     so the guardian never recognised the real routes (PR #3).
#   - The primary repair checks its rate limit before deleting routes. Until
#     v0.14.0 it deleted first, and the rate-limited re-add then left the
#     primary with no default route.
#
# The routing table is a file; `ip` is a shell function that reads and edits
# it. Lock, failover marker and active_wan are mocked: their paths are fixed
# under /run, which a test must not touch.

load '../helpers'

setup() {
    setup_test_env
    unset PRIMARY_GATEWAY BACKUP_GATEWAY
    export BACKUP_IFACE=wlan0
    export ROUTE_GUARDIAN_LIB_MODE=1
    export ROUTE_GUARDIAN_STATE_DIR="$STATE_DIR/route-guardian"
    # shellcheck source=/dev/null
    source "${SRC_DIR}/services/route-guardian.sh" 2>/dev/null

    ROUTES="$TMPROOT/routes"
    EVENTS="$TMPROOT/events"
    : > "$ROUTES"
    : > "$EVENTS"
    EXPECTED_PRIMARY=50
    LOCK_BUSY=false
    MARKER_FRESH=false
    MOCK_DHCP_ROUTER=""
    _install_mocks
}

teardown() {
    teardown_test_env
}

# ---- mocks -------------------------------------------------------------------

# Defined after sourcing route-guardian.sh, which would replace them otherwise.
_install_mocks() {
    get_expected_primary_metric() { echo "$EXPECTED_PRIMARY"; }

    _acquire_route_lock() {
        [[ "$LOCK_BUSY" == false ]] || return 1
        echo "lock" >> "$EVENTS"
    }

    _release_route_lock() { echo "unlock" >> "$EVENTS"; }

    _failover_marker_fresh() { [[ "$MARKER_FRESH" == true ]]; }

    rg_alert() { echo "alert $1" >> "$EVENTS"; }

    rg_recovery_alert() { :; }
}

nmcli() {
    case "$2" in
        DHCP4.OPTION) [[ -n "$MOCK_DHCP_ROUTER" ]] && echo "ip_address = 172.20.10.3 | routers = $MOCK_DHCP_ROUTER" ;;
        *) echo "" ;;
    esac
}

# Routes are stored as "default via GW dev IF metric N" (no metric field = 0).
_route_metric() {
    local line="$1"
    if [[ "$line" =~ metric\ ([0-9]+) ]]; then echo "${BASH_REMATCH[1]}"; else echo 0; fi
}

# Delete the first route matching gateway (or any), device and metric (or any).
_route_delete() {
    local gw="$1" dev="$2" metric="$3" line done=false
    local kept=()
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        if [[ "$done" == false && "$line" == *" dev $dev"* ]] \
           && { [[ -z "$gw" ]] || [[ "$line" == "default via $gw "* ]]; } \
           && { [[ -z "$metric" ]] || [[ "$(_route_metric "$line")" == "$metric" ]]; }; then
            done=true
            continue
        fi
        kept+=("$line")
    done < "$ROUTES"
    if [[ ${#kept[@]} -gt 0 ]]; then printf '%s\n' "${kept[@]}" > "$ROUTES"; else : > "$ROUTES"; fi
    [[ "$done" == true ]]
}

ip() {
    local a=("$@")
    [[ "${a[0]}" == "-4" ]] && a=("${a[@]:1}")
    case "${a[*]}" in
        "route show")
            cat "$ROUTES"
            ;;
        "route show default dev "*" proto "*)
            grep " dev ${a[4]}\( \|$\)" "$ROUTES" | grep " proto ${a[6]}\( \|$\)" | sed "s/ dev ${a[4]}//"
            return 0
            ;;
        "route show default dev "*)
            grep " dev ${a[4]}\( \|$\)" "$ROUTES" | sed "s/ dev ${a[4]}//"
            return 0
            ;;
        "route del default via "*)
            # route del default via GW dev IF [metric N]
            _route_delete "${a[4]}" "${a[6]}" "${a[8]:-}"
            ;;
        "route del default dev "*)
            _route_delete "" "${a[4]}" ""
            ;;
        "route add default via "*)
            echo "default via ${a[4]} dev ${a[6]} metric ${a[8]}" >> "$ROUTES"
            ;;
        *)
            return 0
            ;;
    esac
}

_set_routes() { printf '%s\n' "$@" > "$ROUTES"; }

# ---- duplicate cleanup ---------------------------------------------------------

@test "duplicates: normal operation keeps metric 50 on the primary" {
    _set_routes "default via 192.168.178.1 dev eth0 metric 50" \
                "default via 192.168.178.1 dev eth0 metric 500"

    cleanup_interface_duplicate_routes eth0

    run cat "$ROUTES"
    [ "$output" = "default via 192.168.178.1 dev eth0 metric 50" ]
}

@test "duplicates: failed over to the backup keeps the demoted metric 500" {
    EXPECTED_PRIMARY=500
    _set_routes "default via 192.168.178.1 dev eth0 metric 50" \
                "default via 192.168.178.1 dev eth0 metric 500"

    cleanup_interface_duplicate_routes eth0

    run cat "$ROUTES"
    [ "$output" = "default via 192.168.178.1 dev eth0 metric 500" ]
}

@test "duplicates: nothing deleted while the expected route is missing" {
    EXPECTED_PRIMARY=500
    _set_routes "default via 192.168.178.1 dev eth0 metric 50" \
                "default via 192.168.178.1 dev eth0 metric 300"

    cleanup_interface_duplicate_routes eth0

    run cat "$ROUTES"
    [ "${#lines[@]}" -eq 2 ]
}

@test "duplicates: route without metric field counts as metric 0" {
    _set_routes "default via 192.168.178.1 dev eth0" \
                "default via 192.168.178.1 dev eth0 metric 50"

    cleanup_interface_duplicate_routes eth0

    run cat "$ROUTES"
    [ "$output" = "default via 192.168.178.1 dev eth0 metric 50" ]
}

@test "duplicates: backup keeps BACKUP_METRIC" {
    BACKUP_METRIC=200
    _set_routes "default via 172.20.10.1 dev wlan0 metric 100" \
                "default via 172.20.10.1 dev wlan0 metric 200"

    cleanup_interface_duplicate_routes wlan0

    run cat "$ROUTES"
    [ "$output" = "default via 172.20.10.1 dev wlan0 metric 200" ]
}

@test "duplicates: same metric via a second gateway is removed too" {
    _set_routes "default via 192.168.178.1 dev eth0 metric 50" \
                "default via 192.168.178.254 dev eth0 metric 50"

    cleanup_interface_duplicate_routes eth0

    run cat "$ROUTES"
    [ "$output" = "default via 192.168.178.1 dev eth0 metric 50" ]
}

@test "duplicates: at equal metric the route via the known gateway stays" {
    # v0.15.0 kept the first one; the repair then replaced it and set the
    # repair rate limit.
    DSL_GATEWAY="192.168.178.1"
    _set_routes "default via 192.168.178.99 dev eth0 metric 50" \
                "default via 192.168.178.1 dev eth0 metric 50"

    cleanup_interface_duplicate_routes eth0

    run cat "$ROUTES"
    [ "$output" = "default via 192.168.178.1 dev eth0 metric 50" ]
}

@test "duplicates: expected metric is read after the lock is taken" {
    # A failover completes while the cleanup waits for the lock.
    _acquire_route_lock() { EXPECTED_PRIMARY=500; echo "lock" >> "$EVENTS"; }
    _set_routes "default via 192.168.178.1 dev eth0 metric 50" \
                "default via 192.168.178.1 dev eth0 metric 500"

    cleanup_interface_duplicate_routes eth0

    run cat "$ROUTES"
    [ "$output" = "default via 192.168.178.1 dev eth0 metric 500" ]
}

@test "duplicates: busy route lock leaves the routes alone" {
    LOCK_BUSY=true
    _set_routes "default via 192.168.178.1 dev eth0 metric 50" \
                "default via 192.168.178.1 dev eth0 metric 500"

    cleanup_interface_duplicate_routes eth0

    run cat "$ROUTES"
    [ "${#lines[@]}" -eq 2 ]
}

@test "duplicates: failover marker seen under the lock leaves the routes alone" {
    MARKER_FRESH=true
    _set_routes "default via 192.168.178.1 dev eth0 metric 50" \
                "default via 192.168.178.1 dev eth0 metric 500"

    cleanup_interface_duplicate_routes eth0

    run cat "$ROUTES"
    [ "${#lines[@]}" -eq 2 ]
    run cat "$EVENTS"
    [ "${lines[0]}" = "lock" ]
    [ "${lines[1]}" = "unlock" ]
}

@test "duplicates: single route takes no lock" {
    _set_routes "default via 192.168.178.1 dev eth0 metric 50"

    cleanup_interface_duplicate_routes eth0

    [ ! -s "$EVENTS" ]
}

@test "duplicates: ROUTE_CLEANUP alert fires once, after the lock is released" {
    _set_routes "default via 192.168.178.1 dev eth0 metric 50" \
                "default via 192.168.178.1 dev eth0 metric 500" \
                "default via 192.168.178.1 dev eth0 metric 700"

    cleanup_interface_duplicate_routes eth0

    run cat "$EVENTS"
    [ "${#lines[@]}" -eq 3 ]
    [ "${lines[0]}" = "lock" ]
    [ "${lines[1]}" = "unlock" ]
    [ "${lines[2]}" = "alert ROUTE_CLEANUP" ]
}

# ---- gateways ------------------------------------------------------------------

@test "gateways: no documentation-address fallback when unset" {
    _rg_refresh_gateways 2>/dev/null || true

    [[ "$DSL_GATEWAY" != 192.0.2.* ]]
    [[ "$LTE_GATEWAY" != 192.0.2.* ]]
}

@test "gateways: existing backup route is recognised without BACKUP_GATEWAY" {
    _set_routes "default via 10.0.0.64 dev wlan0 metric 200"

    _rg_refresh_gateways 2>/dev/null || true

    check_route_exists "$LTE_INTERFACE" "$LTE_GATEWAY"
}

@test "gateways: never-default backup gets its gateway from the DHCP routers option" {
    MOCK_DHCP_ROUTER="172.20.10.1"

    _rg_refresh_gateways 2>/dev/null || true

    [ "$LTE_GATEWAY" = "172.20.10.1" ]
}

@test "gateways: a configured gateway wins over discovery" {
    BACKUP_GATEWAY="10.0.0.99"
    _set_routes "default via 10.0.0.64 dev wlan0 metric 200"

    _rg_refresh_gateways

    [ "$LTE_GATEWAY" = "10.0.0.99" ]
}

@test "gateways: unknown gateway means any default route on the interface counts" {
    _set_routes "default via 10.0.0.64 dev wlan0 metric 200"

    check_route_exists wlan0 ""
    run check_route_exists eth0 ""
    [ "$status" -ne 0 ]
}

# ---- optional subnets ------------------------------------------------------------

# LAN_SUBNET and MGMT_SUBNET are readonly once route-guardian is loaded, so
# these load it in a child shell with the values in its environment. The
# routing table there is empty and every repair is recorded instead of run.
_subnet_check() {
    env LAN_SUBNET="$1" LAN_INTERFACE="$2" MGMT_SUBNET="$3" MGMT_INTERFACE="$4" bash -c '
        source "$1/services/route-guardian.sh" 2>/dev/null
        ip() { :; }
        repair_local_route() { echo "repair [$1] [$2]"; }
        check_local_subnet_routes 2>/dev/null
    ' _ "$SRC_DIR"
}

@test "subnets: empty LAN and MGMT settings disable the subnet check" {
    run _subnet_check "" "" "" ""

    [ "$status" -eq 0 ]
    [[ "$output" != *"repair"* ]]
}

@test "subnets: a configured LAN subnet is still checked" {
    run _subnet_check "192.168.10.0/24" "eth1" "" ""

    [ "$status" -eq 0 ]
    [ "$output" = "repair [192.168.10.0/24] [eth1]" ]
}

# ---- primary repair and rate limit ------------------------------------------------

_primary_repair_setup() {
    LTE_AVAILABLE=false
    DSL_GATEWAY="192.168.178.1"
    check_interface_status() { return 0; }
    test_gateway_reachable() { return 0; }
    _set_routes "default via 192.168.178.1 dev eth0 metric 500"
}

@test "repair: rate limit leaves the primary route in place" {
    _primary_repair_setup
    touch "$(_repair_marker eth0)"

    monitor_default_routes

    run cat "$ROUTES"
    [ "$output" = "default via 192.168.178.1 dev eth0 metric 500" ]
}

@test "repair: failed over and rate-limited, a primary route ahead of the backup is removed" {
    # v0.15.0 left the 50 in place until the limit expired: the failed primary
    # stayed in front of the backup (200).
    _primary_repair_setup
    EXPECTED_PRIMARY=500
    _set_routes "default via 192.168.178.1 dev eth0 metric 50" \
                "default via 172.20.10.1 dev wlan0 metric 200"
    touch "$(_repair_marker eth0)"

    monitor_default_routes

    run cat "$ROUTES"
    [ "$output" = "default via 172.20.10.1 dev wlan0 metric 200" ]
}

@test "repair: failed over and rate-limited, a primary route behind the backup stays" {
    _primary_repair_setup
    EXPECTED_PRIMARY=500
    _set_routes "default via 192.168.178.1 dev eth0 metric 300" \
                "default via 172.20.10.1 dev wlan0 metric 200"
    touch "$(_repair_marker eth0)"

    monitor_default_routes

    run cat "$ROUTES"
    [ "${#lines[@]}" -eq 2 ]
}

@test "repair: a failback while waiting for the lock keeps the primary route" {
    _primary_repair_setup
    EXPECTED_PRIMARY=500
    # The failback completes while the guardian waits for the lock.
    _acquire_route_lock() { EXPECTED_PRIMARY=50; echo "lock" >> "$EVENTS"; }
    _set_routes "default via 192.168.178.1 dev eth0 metric 50"
    touch "$(_repair_marker eth0)"

    monitor_default_routes

    run cat "$ROUTES"
    [ "$output" = "default via 192.168.178.1 dev eth0 metric 50" ]
}

@test "repair: without rate limit the primary gets the expected metric" {
    _primary_repair_setup

    monitor_default_routes

    run cat "$ROUTES"
    [ "$output" = "default via 192.168.178.1 dev eth0 metric 50" ]
}

# ---- running NetworkManager connection -------------------------------------------
#
# NetworkManager installs its DHCP route from the running connection, which
# `nmcli connection show` does not report. A `proto dhcp` route on the primary
# with another metric than the state expects is the visible trace of a running
# connection that differs from its profile (issue #6).

_running_metric_setup() {
    nm_set_property() { echo "nm_set_property $*" >> "$EVENTS"; return "${MOCK_NM_RC:-0}"; }
}

@test "running metric: a DHCP route at 50 while failed over sets the running connection to 500" {
    _running_metric_setup
    EXPECTED_PRIMARY=500
    _set_routes "default via 192.168.178.1 dev eth0 proto dhcp src 192.168.178.50 metric 50" \
                "default via 192.168.178.1 dev eth0 metric 500"

    run _rg_sync_running_primary_metric
    [ "$status" -eq 0 ]
    grep -qx 'nm_set_property eth0 eth0 ipv4.route-metric 500' "$EVENTS"
    # Under the route lock.
    [ "$(sed -n '1p' "$EVENTS")" = "lock" ]
    [ "$(sed -n '3p' "$EVENTS")" = "unlock" ]
}

@test "running metric: a DHCP route at the expected metric changes nothing" {
    _running_metric_setup
    _set_routes "default via 192.168.178.1 dev eth0 proto dhcp src 192.168.178.50 metric 50"

    run _rg_sync_running_primary_metric
    [ "$status" -eq 0 ]
    [ ! -s "$EVENTS" ]
}

@test "running metric: the guardian's own routes are not NetworkManager's" {
    _running_metric_setup
    EXPECTED_PRIMARY=500
    _set_routes "default via 192.168.178.1 dev eth0 metric 50"

    run _rg_sync_running_primary_metric
    [ "$status" -eq 0 ]
    [ ! -s "$EVENTS" ]
}

@test "running metric: one attempt per pair of metrics" {
    _running_metric_setup
    EXPECTED_PRIMARY=500
    MOCK_NM_RC=1
    _set_routes "default via 192.168.178.1 dev eth0 proto dhcp src 192.168.178.50 metric 50"

    _rg_sync_running_primary_metric
    _rg_sync_running_primary_metric
    [ "$(grep -c '^nm_set_property' "$EVENTS")" -eq 1 ]

    # Matching once resets it, the next deviation is tried again.
    EXPECTED_PRIMARY=50
    _rg_sync_running_primary_metric
    EXPECTED_PRIMARY=500
    _rg_sync_running_primary_metric
    [ "$(grep -c '^nm_set_property' "$EVENTS")" -eq 2 ]
}

@test "running metric: a failover marker or a state change under the lock stops it" {
    _running_metric_setup
    EXPECTED_PRIMARY=500
    MARKER_FRESH=true
    _set_routes "default via 192.168.178.1 dev eth0 proto dhcp src 192.168.178.50 metric 50"

    run _rg_sync_running_primary_metric
    [ "$status" -eq 0 ]
    ! grep -q '^nm_set_property' "$EVENTS"

    MARKER_FRESH=false
    : > "$EVENTS"
    _acquire_route_lock() { EXPECTED_PRIMARY=50; echo "lock" >> "$EVENTS"; }
    run _rg_sync_running_primary_metric
    [ "$status" -eq 0 ]
    ! grep -q '^nm_set_property' "$EVENTS"
}

@test "running metric: the check runs before the duplicate cleanup" {
    local body sync_line cleanup_line
    body=$(sed -n '/^comprehensive_route_health_check() {/,/^}/p' "${SRC_DIR}/services/route-guardian.sh")
    sync_line=$(grep -n '^    _rg_sync_running_primary_metric$' <<< "$body" | cut -d: -f1)
    cleanup_line=$(grep -n 'cleanup_interface_duplicate_routes "\$DSL_INTERFACE"' <<< "$body" | cut -d: -f1)
    [ -n "$sync_line" ]
    [ "$sync_line" -lt "$cleanup_line" ]
}
