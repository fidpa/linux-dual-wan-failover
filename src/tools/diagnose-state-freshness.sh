#!/usr/bin/env bash
# SPDX-License-Identifier: MIT

set -uo pipefail

STATE_DIR="${STATE_DIR:-/run/linux-dual-wan-failover/wan-state}"
MAX_AGE="${MAX_AGE:-60}"

main() {
    local timestamp now age metrics status

    if ! command -v jq >/dev/null; then
        echo "Missing dependency: jq" >&2
        return 1
    fi

    if [[ ! "$MAX_AGE" =~ ^[1-9][0-9]{0,8}$ ]]; then
        echo "Invalid MAX_AGE" >&2
        return 1
    fi

    status="missing"
    age="null"
    timestamp="null"

    if [[ -f "$STATE_DIR/connection_metrics" ]]; then
        if metrics=$(cat "$STATE_DIR/connection_metrics" 2>/dev/null); then
            if timestamp=$(jq -er '
                .timestamp |
                numbers |
                select(
                    . >= 0 and
                    . <= 9999999999 and
                    . == floor
                )
            ' <<< "$metrics" 2>/dev/null); then
                now=$(date +%s)
                age=$((now - timestamp))

                if (( age < 0 )); then
                    status="future-timestamp"
                elif (( age > MAX_AGE )); then
                    status="stale"
                else
                    status="fresh"
                fi
            else
                timestamp="null"
                status="invalid"
            fi
        else
            status="unreadable"
        fi
    fi

    jq -n \
        --arg status "$status" \
        --argjson timestamp "$timestamp" \
        --argjson age "$age" \
        --argjson max_age "$MAX_AGE" \
        '{
            schema_version: 1,
            source: "connection_metrics",
            status: $status,
            timestamp: $timestamp,
            age_seconds: $age,
            max_age_seconds: $max_age
        }'
}

main "$@"
