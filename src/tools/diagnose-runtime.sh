#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# Read-only consistency and redundancy diagnostics.

set -uo pipefail

STATE_DIR="${STATE_DIR:-/run/linux-dual-wan-failover/wan-state}"

main() {
    local active selected metrics primary backup
    local primary_score backup_score route
    local consistency="unknown"
    local readiness="unknown"

    if ! command -v jq >/dev/null 2>&1; then
        echo "Missing dependency: jq" >&2
        return 1
    fi

    active=$(cat "$STATE_DIR/active_wan" 2>/dev/null || true)
    metrics=$(cat "$STATE_DIR/connection_metrics" 2>/dev/null || true)

    route=$(ip -4 route get 1.1.1.1 2>/dev/null || true)

    selected=$(awk '{
        for (i = 1; i < NF; i++) {
            if ($i == "dev") {
                print $(i + 1)
                exit
            }
        }
    }' <<< "$route")

    if [[ -n "$active" && -n "$selected" ]]; then
        if [[ "$active" == "$selected" ]]; then
            consistency="consistent"
        else
            consistency="mismatch"
        fi
    fi

    primary=$(jq -er '
        .primary_interface | strings
    ' <<< "$metrics" 2>/dev/null || true)

    backup=$(jq -er '
        .backup_interface | strings
    ' <<< "$metrics" 2>/dev/null || true)

    primary_score=$(jq -er '
        .primary_score |
        numbers |
        select(. >= 0 and . <= 100)
    ' <<< "$metrics" 2>/dev/null || true)

    backup_score=$(jq -er '
        .backup_score |
        numbers |
        select(. >= 0 and . <= 100)
    ' <<< "$metrics" 2>/dev/null || true)

    if [[ "$primary_score" =~ ^[0-9]+$ &&
          "$backup_score" =~ ^[0-9]+$ ]]; then
        if (( primary_score == 0 && backup_score == 0 )); then
            readiness="unavailable"
        elif (( primary_score == 0 || backup_score == 0 )); then
            readiness="degraded"
        else
            readiness="both-links-scored"
        fi
    fi

    echo "Runtime WAN diagnostics (read-only)"
    echo "Recorded WAN: ${active:-unknown}"
    echo "Selected IPv4 WAN: ${selected:-unknown}"
    echo "Routing consistency: $consistency"
    echo "Primary interface: ${primary:-unknown}"
    echo "Primary score: ${primary_score:-unknown}"
    echo "Backup interface: ${backup:-unknown}"
    echo "Backup score: ${backup_score:-unknown}"
    echo "Reported redundancy: $readiness"
    echo
    echo "Results are point-in-time observations."
    echo "Scores may be stale or affected by quota policies."
    echo "A non-zero score does not guarantee reachability."

    return 0
}

main "$@"
