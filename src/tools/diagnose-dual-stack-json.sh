#!/usr/bin/env bash
# SPDX-License-Identifier: MIT

set -uo pipefail

lookup_interface() {
    local family="$1"
    local target="$2"
    local result

    if result=$(ip -j "-$family" route get "$target" 2>/dev/null); then
        jq -c '
            if type == "array" then
                .[0].dev // null
            else
                null
            end
        ' <<< "$result"
    else
        echo null
    fi
}

main() {
    local ipv4 ipv6

    for dependency in ip jq; do
        if ! command -v "$dependency" >/dev/null; then
            echo "Missing dependency: $dependency" >&2
            return 1
        fi
    done

    ipv4=$(lookup_interface 4 1.1.1.1) || return 1
    ipv6=$(lookup_interface 6 2606:4700:4700::1111) || return 1

    jq -n \
        --argjson ipv4 "$ipv4" \
        --argjson ipv6 "$ipv6" \
        '{
            schema_version: 1,
            ipv4_selected_interface: $ipv4,
            ipv6_selected_interface: $ipv6,
            ipv4_route_available: ($ipv4 != null),
            ipv6_route_available: ($ipv6 != null),
            divergent_interfaces: (
                if $ipv4 == null or $ipv6 == null
                then null
                else $ipv4 != $ipv6
                end
            ),
            active_probes_performed: false
        }'
}

main "$@"
