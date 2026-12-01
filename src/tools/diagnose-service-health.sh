#!/usr/bin/env bash
# SPDX-License-Identifier: MIT

set -uo pipefail

inspect_service() {
    local unit="$1"
    local output key value
    local active="unknown"
    local substate="unknown"
    local result="unknown"
    local load="unknown"
    local restarts="null"

    if output=$(systemctl show "$unit" \
        -p LoadState \
        -p ActiveState \
        -p SubState \
        -p Result \
        -p NRestarts 2>/dev/null); then

        while IFS='=' read -r key value; do
            case "$key" in
                LoadState) load="$value" ;;
                ActiveState) active="$value" ;;
                SubState) substate="$value" ;;
                Result) result="$value" ;;
                NRestarts)
                    if [[ "$value" =~ ^(0|[1-9][0-9]{0,8})$ ]]; then
                        restarts="$value"
                    fi
                    ;;
            esac
        done <<< "$output"
    fi

    jq -n \
        --arg unit "$unit" \
        --arg load "$load" \
        --arg active "$active" \
        --arg substate "$substate" \
        --arg result "$result" \
        --argjson restarts "$restarts" \
        '{
            unit: $unit,
            load_state: $load,
            active_state: $active,
            sub_state: $substate,
            result: $result,
            restart_count: $restarts,
            running: (
                if $load == "unknown" or $active == "unknown"
                then null
                else (
                    $load == "loaded" and
                    $active == "active" and
                    $substate == "running"
                )
                end
            )
        }'
}

main() {
    local unit
    local -a units=(
        failover-monitor.service
        nmcli-failover-monitor.service
        route-guardian.service
        failover-metrics-collector.service
    )

    for dependency in systemctl jq; do
        if ! command -v "$dependency" >/dev/null; then
            echo "Missing dependency: $dependency" >&2
            return 1
        fi
    done

    {
        for unit in "${units[@]}"; do
            inspect_service "$unit" || return 1
        done
    } | jq -s '{
        schema_version: 1,
        expected_services: length,
        running_services: (
            map(select(.running == true)) | length
        ),
        unknown_services: (
            map(select(.running == null)) | length
        ),
        status: (
            if any(.[]; .running == false) then
                "degraded"
            elif any(.[]; .running == null) then
                "unknown"
            else
                "all-running"
            end
        ),
        services: .
    }'
}

main "$@"
