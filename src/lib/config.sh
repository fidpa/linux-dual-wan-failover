#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# config.sh -- load the operator configuration
#
# Every bash service reads failover.conf through load_failover_config()
# instead of a systemd EnvironmentFile=. systemd does not parse shell syntax:
# it passes ${VAR:-default}, arrays and trailing comments through verbatim,
# so `X=10  # seconds` arrives as the value "10  # seconds". Bash reads the
# same file as intended, which also keeps configs written for older releases
# working without an edit.
#
# STATE_DIR, RUNTIME_DIR and LOG_DIR are not configurable. Every reader has
# the path compiled in (route-guardian, the metrics collector, the Web-UI
# unit), so a different value in the config file would only split writers
# from readers. A value set by the config file is discarded with a warning on
# stderr (the journal under systemd). A value from the environment is kept:
# that is how the test harness redirects state into a temp directory.
#
# Overridable for tests and non-standard installs:
#   FAILOVER_CONF_PATH       default /etc/linux-dual-wan-failover/failover.conf
#   FAILOVER_OVERRIDES_PATH  default /etc/linux-dual-wan-failover/failover-overrides.conf
#
# This file is meant to be sourced, not executed.

# Variables the config file must not change (see above).
_FAILOVER_FIXED_PATH_VARS=(STATE_DIR RUNTIME_DIR LOG_DIR)

# Source the base config, then the Web-UI override file (integer tunables
# only, root-validated by install-failover-conf; sourced last so it wins).
# Usage: load_failover_config [--no-overrides]
# Always returns 0: a missing or partly broken config must not stop a
# service, the code defaults apply instead.
load_failover_config() {
    local conf="${FAILOVER_CONF_PATH:-/etc/linux-dual-wan-failover/failover.conf}"
    local overrides="${FAILOVER_OVERRIDES_PATH:-/etc/linux-dual-wan-failover/failover-overrides.conf}"
    local var
    local -A _was_set=() _before=()

    for var in "${_FAILOVER_FIXED_PATH_VARS[@]}"; do
        if [[ -n "${!var+x}" ]]; then
            _was_set[$var]=1
            _before[$var]="${!var}"
        fi
    done

    if [[ -f "$conf" ]]; then
        # shellcheck source=/dev/null
        source "$conf" || echo "WARNING: errors while loading ${conf}, code defaults apply where it failed" >&2
    fi
    if [[ "${1:-}" != "--no-overrides" && -f "$overrides" ]]; then
        # shellcheck source=/dev/null
        source "$overrides" || echo "WARNING: errors while loading ${overrides}" >&2
    fi

    for var in "${_FAILOVER_FIXED_PATH_VARS[@]}"; do
        if [[ -n "${_was_set[$var]:-}" ]]; then
            [[ "${!var-}" == "${_before[$var]}" ]] && continue
            echo "WARNING: ${var} is not configurable, ignoring '${!var-}' from the config file (remove the line)" >&2
            printf -v "$var" '%s' "${_before[$var]}" 2>/dev/null || true
        elif [[ -n "${!var+x}" ]]; then
            echo "WARNING: ${var} is not configurable, ignoring '${!var}' from the config file (remove the line)" >&2
            unset "$var" 2>/dev/null || true
        fi
    done
    return 0
}
