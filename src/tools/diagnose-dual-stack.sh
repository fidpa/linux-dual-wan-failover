#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# diagnose-dual-stack.sh: read-only IPv4/IPv6 diagnostics for both WANs
#
# Failover moves IPv4 default routes only. IPv6 traffic keeps whatever route
# the kernel has, so a host can fail over cleanly for IPv4 while IPv6 still
# leaves through the demoted primary, or has no default route at all. This
# tool shows that per interface: default routes, global-unicast and
# unique-local addresses, NetworkManager's ipv6.never-default, the interface
# the kernel selects for a representative IPv4 and IPv6 destination, and
# optionally an interface-bound ICMP probe per address family.
#
# It does not modify routes, NetworkManager profiles, failover state or
# service configuration, and it does not implement IPv6 failover.
#
# Usage:
#   diagnose-dual-stack.sh [--probe]                       # PRIMARY_IFACE and BACKUP_IFACE from failover.conf
#   diagnose-dual-stack.sh [--probe] PRIMARY_IF BACKUP_IF  # explicit interfaces
#
# The config is read through load_failover_config() (src/lib/config.sh), so
# FAILOVER_CONF_PATH overrides its location. QUOTA_HARD_BLOCK_STATE_DIR comes
# from the same file: while the quota hard block is active, nftables drops
# everything leaving BACKUP_IFACE except QUOTA_HARD_BLOCK_ALLOW, and the
# backup probes are skipped instead of reported as unreachable.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
LIB_DIR="${LIB_DIR:-${SCRIPT_DIR}/../lib}"

PROBE4="1.1.1.1"
PROBE6="2606:4700:4700::1111"

QUOTA_BLOCK_ACTIVE=0

usage() {
    echo "Usage: $0 [--probe] [PRIMARY_INTERFACE BACKUP_INTERFACE]"
    echo "  Without interfaces, PRIMARY_IFACE and BACKUP_IFACE are read from"
    echo "  ${FAILOVER_CONF_PATH:-/etc/linux-dual-wan-failover/failover.conf}."
    echo "  --probe  Run bounded, interface-bound ICMP checks."
}

route_device() {
    awk '{
        for (i = 1; i < NF; i++) {
            if ($i == "dev") {
                print $(i + 1)
                exit
            }
        }
    }'
}

inspect_interface() {
    local iface="$1"
    local routes4 routes6 addresses profile policy
    local has_global=0

    echo
    echo "=== Interface: $iface ==="

    if ! ip link show dev "$iface" >/dev/null 2>&1; then
        echo "Interface unavailable"
        return 0
    fi

    if ! routes4=$(ip -4 route show default dev "$iface"); then
        echo "IPv4 route inspection failed"
        routes4=""
    elif [[ -n "$routes4" ]]; then
        echo "IPv4 default route: present"
        printf '%s\n' "$routes4"
    else
        echo "IPv4 default route: absent"
    fi

    if ! routes6=$(ip -6 route show default dev "$iface"); then
        echo "IPv6 route inspection failed"
        routes6=""
    elif [[ -n "$routes6" ]]; then
        echo "IPv6 default route: present"
        printf '%s\n' "$routes6"
    else
        echo "IPv6 default route: absent"
    fi

    if addresses=$(ip -6 -o addr show dev "$iface" scope global); then
        if grep -Eq 'inet6 [23][0-9a-fA-F]{3}:' <<< "$addresses"; then
            echo "IPv6 global-unicast candidate: present"
            has_global=1
        else
            echo "IPv6 global-unicast candidate: absent"
        fi

        if grep -Eiq 'inet6 f[cd][0-9a-f]{2}:' <<< "$addresses"; then
            echo "IPv6 unique-local address: present"
        fi

        # Unique-local addresses never reach the Internet, so an interface
        # that only has those is expected to lack an IPv6 default route.
        if [[ "$has_global" -eq 1 && -z "$routes6" ]]; then
            echo "NOTICE: global IPv6 address without IPv6 default route"
        fi
    else
        echo "IPv6 address inspection failed"
    fi

    if command -v nmcli >/dev/null 2>&1; then
        profile=$(nmcli -e no -g GENERAL.CONNECTION \
            device show "$iface" 2>/dev/null || true)

        if [[ -n "$profile" && "$profile" != "--" ]]; then
            policy=$(nmcli -g ipv6.never-default \
                connection show id "$profile" 2>/dev/null || true)

            echo "NetworkManager ipv6.never-default: ${policy:-unknown}"

            if [[ "$policy" == "yes" ]]; then
                echo "NOTICE: IPv6 default route suppressed by profile"
            fi
        else
            echo "NetworkManager profile: unavailable"
        fi
    else
        echo "NetworkManager: unavailable"
    fi

    if [[ "$has_global" -eq 1 && -n "$routes6" ]]; then
        echo "IPv6 address and default route detected"
        echo "Internet reachability requires an active probe"
    fi
}

inspect_effective_routes() {
    local route4 route6 dev4="" dev6=""

    echo
    echo "=== Effective routing ==="

    if route4=$(ip -4 route get "$PROBE4" 2>/dev/null); then
        dev4=$(route_device <<< "$route4")
        echo "IPv4 selected interface: ${dev4:-unknown}"
    else
        echo "IPv4 route lookup: unavailable"
    fi

    if route6=$(ip -6 route get "$PROBE6" 2>/dev/null); then
        dev6=$(route_device <<< "$route6")
        echo "IPv6 selected interface: ${dev6:-unknown}"
    else
        echo "IPv6 route lookup: unavailable"
    fi

    if [[ -n "$dev4" && -n "$dev6" && "$dev4" != "$dev6" ]]; then
        echo "NOTICE: IPv4 and IPv6 select different interfaces"
        echo "IPv6 traffic may not follow IPv4 failover decisions"
    fi
}

probe_interface() {
    local iface="$1" family="$2" target="$3"

    if [[ "$QUOTA_BLOCK_ACTIVE" -eq 1 && "$iface" == "${BACKUP_IFACE:-}" ]]; then
        echo "IPv${family} ICMP ($iface): skipped (quota hard block active)"
        return 0
    fi

    if ! command -v ping >/dev/null 2>&1; then
        echo "IPv${family} ICMP ($iface): skipped (ping unavailable)"
        return 0
    fi

    if ping "-$family" -I "$iface" -c 1 -W 2 -w 4 \
        "$target" >/dev/null 2>&1; then
        echo "IPv${family} ICMP ($iface): reachable"
    else
        echo "IPv${family} ICMP ($iface): no reply or probe unavailable"
    fi
}

main() {
    local probe=0 iface
    local -a ifaces

    case "${1:-}" in
        -h|--help)
            usage
            return 0
            ;;
        --probe)
            probe=1
            shift
            ;;
    esac

    if [[ -f "${LIB_DIR}/config.sh" ]]; then
        # shellcheck source=../lib/config.sh
        source "${LIB_DIR}/config.sh"
        load_failover_config --no-overrides
    fi

    case "$#" in
        0)
            if [[ -z "${PRIMARY_IFACE:-}" || -z "${BACKUP_IFACE:-}" ]]; then
                echo "PRIMARY_IFACE and BACKUP_IFACE not found in the config; pass both interfaces" >&2
                usage >&2
                return 1
            fi
            ifaces=("$PRIMARY_IFACE" "$BACKUP_IFACE")
            ;;
        2)
            ifaces=("$1" "$2")
            ;;
        *)
            usage >&2
            return 1
            ;;
    esac

    if [[ "${ifaces[0]}" == "${ifaces[1]}" ]]; then
        usage >&2
        return 1
    fi

    for iface in "${ifaces[@]}"; do
        if [[ ! "$iface" =~ ^[a-zA-Z0-9_.-]+$ || "$iface" == -* ]]; then
            echo "Invalid interface name: $iface" >&2
            return 1
        fi
    done

    if ! command -v ip >/dev/null 2>&1; then
        echo "Missing dependency: iproute2" >&2
        return 1
    fi

    echo "Dual-stack WAN diagnostics (read-only)"

    # Same check as _backup_quota_blocked() in src/lib/performance.sh: the
    # state file quota-hard-block.sh writes and nftables loads.
    if [[ -f "${QUOTA_HARD_BLOCK_STATE_DIR:-/var/lib/linux-dual-wan-failover-quota-block}/quota-block.nft" ]]; then
        QUOTA_BLOCK_ACTIVE=1
        echo "Quota hard block: active on ${BACKUP_IFACE:-the backup interface}" \
            "(traffic dropped except QUOTA_HARD_BLOCK_ALLOW)"
    fi

    inspect_interface "${ifaces[0]}"
    inspect_interface "${ifaces[1]}"
    inspect_effective_routes

    if [[ "$probe" -eq 1 ]]; then
        echo
        echo "=== Interface-bound ICMP probes ==="

        for iface in "${ifaces[@]}"; do
            if ip link show dev "$iface" >/dev/null 2>&1; then
                probe_interface "$iface" 4 "$PROBE4"
                probe_interface "$iface" 6 "$PROBE6"
            fi
        done

        echo "ICMP failure alone does not establish an Internet outage."
    fi

    return 0
}

main "$@"
