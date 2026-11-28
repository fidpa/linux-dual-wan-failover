#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# gateway.sh -- find the IPv4 gateway of a WAN interface
#
# Shared by routing.sh (failover-monitor), route-guardian and
# nmcli-failover-monitor, so all three agree on which gateway an interface
# has when PRIMARY_GATEWAY / BACKUP_GATEWAY are left empty.
#
# Lookup order:
#   1. the interface's default route in the main table
#   2. NetworkManager's IP4.GATEWAY for the device
#   3. the DHCP "routers" option NetworkManager keeps for the device
#
# Step 3 matters for the backup WAN: route-guardian sets ipv4.never-default=yes
# on it, and with that setting NetworkManager reports no IP4.GATEWAY at all,
# while the DHCP lease still carries the router.
#
# Needs log() from common.sh, which every service sources first.
# This file is meant to be sourced, not executed.

# Print $1 if it is a usable IPv4 gateway (dotted quad, every octet 0-255,
# not 0.0.0.0), return 1 otherwise. The pattern is local so the function also
# works where routing.sh exports it to a child shell.
_gateway_valid() {
    local gateway="$1"
    local octet='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
    local ipv4_re="^(${octet}\\.){3}${octet}\$"
    [[ "$gateway" =~ $ipv4_re ]] || return 1
    [[ "$gateway" != "0.0.0.0" ]] || return 1
    printf '%s\n' "$gateway"
}

# Gateway from NetworkManager device state: IP4.GATEWAY, else the DHCP
# routers option. Prints nothing and returns 1 when neither is usable.
get_gateway_from_nm() {
    local interface="$1"
    local gateway

    gateway=$(LC_ALL=C nmcli -g IP4.GATEWAY device show "$interface" 2>/dev/null | head -1) || gateway=""

    if [[ -z "$gateway" || "$gateway" == "--" || "$gateway" == "0.0.0.0" ]]; then
        # nmcli -g joins the options with " | "; some versions print one
        # option per line instead. Both reach awk as one option per line.
        gateway=$(LC_ALL=C nmcli -g DHCP4.OPTION device show "$interface" 2>/dev/null |
            tr '|' '\n' |
            awk '$1 == "routers" && $2 == "=" { print $3; exit }') || gateway=""
    fi

    _gateway_valid "$gateway"
}

# Gateway for an interface: default route first, then NetworkManager.
# Silent; for callers that run every few seconds and log changes themselves.
find_gateway() {
    local interface="$1"
    local gateway

    gateway=$(ip route show default dev "$interface" 2>/dev/null |
        awk '$1 == "default" && $2 == "via" { print $3; exit }')

    _gateway_valid "$gateway" || get_gateway_from_nm "$interface"
}

# find_gateway with a log line, for the rare paths (route change, emergency).
get_gateway_for_interface() {
    local interface="$1"
    local gateway

    if gateway=$(find_gateway "$interface"); then
        log "DEBUG" "Gateway for $interface: $gateway"
        echo "$gateway"
        return 0
    fi

    log "WARNING" "No gateway found for interface: $interface"
    return 1
}
