#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# nm-apply.sh -- change a NetworkManager connection setting so that it also
# takes effect on the running connection
#
# `nmcli connection modify` only changes the stored profile. The connection
# that is active on the device keeps running with the settings it was
# activated with, and NetworkManager re-adds its own routes from those
# settings whenever it re-commits them (on a DHCP renewal, for instance). A
# primary demoted to metric 500 in the profile therefore came back with its
# DHCP default route at metric 50 while failed over, in front of the backup.
#
# `nmcli device modify` changes the running settings without touching the
# profile. NetworkManager then moves its own routes (measured with
# NetworkManager 1.52: the new route is added before the old one is removed,
# the address and the lease stay). The reapply also removes routes on the
# device that NetworkManager did not configure, such as one added with
# `ip route add`; routes in the profile's ipv4.routes are kept
# (docs/how-to/preserve-modem-management.md).
#
# Needs log() from common.sh, which every service sources first.
# This file is meant to be sourced, not executed.

# Set property $3 (for example ipv4.route-metric) to $4 on connection $1, in
# the profile and, when $1 is the connection active on interface $2, in the
# running settings as well.
# Returns 1 when the profile could not be changed. A failure on the running
# connection is logged and returns 0: the profile applies from the next
# activation.
nm_set_property() {
    local conn="$1"
    local iface="$2"
    local prop="$3"
    local value="$4"

    nmcli connection modify "$conn" "$prop" "$value" 2>/dev/null || return 1

    # The configured name may be the connection's id or its UUID. One line
    # each; both lines are empty when nothing is active on the device.
    local active_id="" active_uuid=""
    {
        IFS= read -r active_id
        IFS= read -r active_uuid
    } <<< "$(LC_ALL=C nmcli -g GENERAL.CONNECTION,GENERAL.CON-UUID device show "$iface" 2>/dev/null)"
    if [[ -z "$active_id" || ( "$conn" != "$active_id" && "$conn" != "$active_uuid" ) ]]; then
        log "DEBUG" "$conn is not active on $iface (active: ${active_id:-none}), $prop=$value applies on activation"
        return 0
    fi

    if ! nmcli device modify "$iface" "$prop" "$value" >/dev/null 2>&1; then
        log "WARNING" "NetworkManager did not apply $prop=$value to the running $conn on $iface; it applies on the next activation"
    fi
    return 0
}
