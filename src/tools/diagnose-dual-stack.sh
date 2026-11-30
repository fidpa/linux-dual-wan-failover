#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# Read-only IPv4/IPv6 WAN diagnostics.
# Does not modify routes, configuration, or failover state.

set -uo pipefail

PROBE4="1.1.1.1"
PROBE6="2606:4700:4700::1111"

usage() {
    echo "Usage: $0 [--probe] PRIMARY_INTERFACE BACKUP_INTERFACE"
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

        if [[ -n "$addresses" && -z "$routes6" ]]; then
            echo "NOTICE: IPv6 address without IPv6 default route"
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

    if [[ "$#" -ne 2 || "$1" == "$2" ]]; then
        usage >&2
        return 1
    fi

    for iface in "$@"; do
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

    inspect_interface "$1"
    inspect_interface "$2"
    inspect_effective_routes

    if [[ "$probe" -eq 1 ]]; then
        echo
        echo "=== Interface-bound ICMP probes ==="

        for iface in "$@"; do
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
