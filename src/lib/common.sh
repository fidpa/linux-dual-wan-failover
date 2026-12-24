#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# common.sh — shared utilities for linux-dual-wan-failover
#
# Provides logging wrappers, state management, error handling, signal
# handling, and the alerting-plugin loader used by send_notification().
#
# This file is meant to be sourced, not executed.

set -uo pipefail

# ============================================================================
# LOGGING SETUP
# ============================================================================
#
# linux-dual-wan-failover uses the bash-production-toolkit's logging.sh for
# journal-aware, levelled logging plus the service log files. The toolkit
# can be installed via:
#
#   - System-wide: /usr/local/lib/bash-production-toolkit/foundation/logging.sh
#                  (recommended; install via the toolkit's install.sh)
#   - Submodule:   <this-repo>/vendor/bash-production-toolkit/src/foundation/logging.sh
#                  (override TOOLKIT_LIB to point at the submodule path)
#   - Custom:      set TOOLKIT_LIB to any directory containing logging.sh
#
# If the toolkit is not installed, common.sh falls back to a minimal local
# log() implementation so the failover services still run.

SCRIPT_NAME="${SCRIPT_NAME:-failover-monitor}"

SCRIPT_DIR_COMMON=""
if ! SCRIPT_DIR_COMMON="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"; then
    echo "FATAL: Failed to determine common module directory" >&2
    exit 1
fi
readonly SCRIPT_DIR_COMMON

# ============================================================================
# PROJECT VERSION
# ============================================================================
#
# The version lives in exactly one place: the VERSION file at the repo root.
# Everything that reports a version reads it from here. Until v0.7.0 the
# orchestrator carried its own `SCRIPT_VERSION="0.1.1"` literal, which nobody
# bumped for six releases — the daemon announced 0.1.1 on every start while
# the tag said 0.7.0. A second place to maintain a number is a place that
# drifts.
#
# Two candidate paths because the repo layout and the installed layout differ
# in depth: <repo>/src/lib/common.sh vs. ${LIB_DIR}/lib/common.sh.
_resolve_project_version() {
    local candidates=(
        "${SCRIPT_DIR_COMMON}/../../VERSION"   # repo:      src/lib/ -> <root>
        "${SCRIPT_DIR_COMMON}/../VERSION"      # installed: lib/     -> ${LIB_DIR}
    )
    local c version
    for c in "${candidates[@]}"; do
        if [[ -r "$c" ]]; then
            read -r version < "$c" || continue
            # Guard against a truncated or garbage file: only x.y.z counts.
            if [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                echo "$version"
                return 0
            fi
        fi
    done
    return 1
}

if ! PROJECT_VERSION="$(_resolve_project_version)"; then
    # Not fatal: a missing VERSION file must never keep the failover daemon
    # from starting. It only costs an accurate version in the logs.
    PROJECT_VERSION="unknown"
fi
# shellcheck disable=SC2034 # consumed by sourcing services (SCRIPT_VERSION)
readonly PROJECT_VERSION

# Logging defaults — set BEFORE sourcing the toolkit. Its logging.sh fixes
# LOG_LEVEL and LOG_PERFORMANCE at source time; LOG_FILE, LOG_TO_FILE and
# LOG_TO_STDOUT are read on every call (measured against v3.0.0), but the
# toolkit documents "before sourcing" for all of them, so this is where they go.
#
# Where a log line goes, by logger:
#   toolkit v3.x  under systemd, stderr is the journal: one entry per line with
#                 its real priority (journalctl -p warning works). In a
#                 terminal, stderr while LOG_TO_STDOUT=true. LOG_FILE is only
#                 written with LOG_TO_FILE=true, or by a terminal run with
#                 LOG_TO_STDOUT=false. stdout is never used.
#   toolkit v2.x  LOG_FILE always, plus stdout while LOG_TO_STDOUT=true (the
#                 units send stdout to the journal). LOG_TO_FILE is ignored.
#   fallback      stderr only (below), so the journal under systemd. No file.
#
# LOG_TO_FILE defaults to true because the project promises service log
# files under /var/log/linux-dual-wan-failover/ (docs/how-to/trace-failover.md);
# toolkit v2 wrote them unconditionally, v3 only on request. Under v3 and the
# fallback the journal holds the same lines, which is how trace-failover.sh
# also covers installs without the toolkit. Set LOG_TO_FILE=false in
# failover.conf to keep the journal only (toolkit v3).
#
# Note for callers: with toolkit v2.x a log call inside `$(...)` lands in the
# captured value unless it logs with `>&2`. v3 and the fallback use stderr.
LOG_FILE="${LOG_FILE:-/var/log/linux-dual-wan-failover/failover.log}"
LOG_TO_FILE="${LOG_TO_FILE:-true}"
LOG_TO_STDOUT="${LOG_TO_STDOUT:-true}"

# Resolve the toolkit library directory.
# Order: TOOLKIT_LIB env > system path > vendor/ submodule > none.
_resolve_toolkit_lib() {
    local candidates=(
        "${TOOLKIT_LIB:-}"
        "/usr/local/lib/bash-production-toolkit/foundation"
        "${SCRIPT_DIR_COMMON}/../../vendor/bash-production-toolkit/src/foundation"
    )
    local c
    for c in "${candidates[@]}"; do
        [[ -n "$c" && -f "$c/logging.sh" ]] && { echo "$c"; return 0; }
    done
    return 1
}

if TOOLKIT_LIB_RESOLVED="$(_resolve_toolkit_lib)"; then
    # shellcheck source=/dev/null
    if source "${TOOLKIT_LIB_RESOLVED}/logging.sh" && declare -F log_info &>/dev/null; then
        readonly TOOLKIT_LIB="$TOOLKIT_LIB_RESOLVED"
    else
        echo "WARN: Failed to load toolkit logging.sh from $TOOLKIT_LIB_RESOLVED — falling back to minimal logger" >&2
    fi
fi

# Minimal fallback logger if the toolkit is not available.
# It writes to stderr only, which systemd sends to the journal (at priority 6
# for every level). LOG_FILE and LOG_TO_FILE are toolkit features and have no
# effect here; trace-failover.sh reads the journal for exactly this case.
if ! declare -F log_info &>/dev/null; then
    log_info()    { printf '%s [INFO] %s\n'    "$(date -u +%FT%TZ)" "$*" >&2; }
    log_warning() { printf '%s [WARN] %s\n'    "$(date -u +%FT%TZ)" "$*" >&2; }
    log_error()   { printf '%s [ERROR] %s\n'   "$(date -u +%FT%TZ)" "$*" >&2; }
    # Status 0 also when DEBUG is off: `[[ ]] && printf` returned 1 there,
    # which ended set -e callers and turned `log_debug ... || x` into x.
    log_debug()   { [[ "${DEBUG:-0}" == 1 ]] || return 0; printf '%s [DEBUG] %s\n' "$(date -u +%FT%TZ)" "$*" >&2; }
fi

# The services also call levels and structured variants that only the toolkit
# provides. Without them every such call was "command not found" (exit 127):
# the log line was lost, and under `set -e` (bats) the caller aborted. Defined
# one by one, so a toolkit that lacks a single function is covered too.
# Structured signature: <message> [KEY=VALUE ...] — fields are appended.
if ! declare -F log_notice &>/dev/null; then
    log_notice()   { printf '%s [NOTICE] %s\n'   "$(date -u +%FT%TZ)" "$*" >&2; }
fi
if ! declare -F log_critical &>/dev/null; then
    log_critical() { printf '%s [CRITICAL] %s\n' "$(date -u +%FT%TZ)" "$*" >&2; }
fi
_log_structured_fallback() {
    local level="$1" message="${2:-}"
    shift
    [[ $# -gt 0 ]] && shift
    printf '%s [%s] %s%s\n' "$(date -u +%FT%TZ)" "$level" "$message" "${*:+ | $*}" >&2
}
if ! declare -F log_info_structured &>/dev/null; then
    log_info_structured()     { _log_structured_fallback INFO "$@"; }
fi
if ! declare -F log_warning_structured &>/dev/null; then
    log_warning_structured()  { _log_structured_fallback WARN "$@"; }
fi
if ! declare -F log_error_structured &>/dev/null; then
    log_error_structured()    { _log_structured_fallback ERROR "$@"; }
fi
if ! declare -F log_critical_structured &>/dev/null; then
    log_critical_structured() { _log_structured_fallback CRITICAL "$@"; }
fi

# ============================================================================
# ATOMIC FILE WRITES
# ============================================================================
#
# sfu_write_file CONTENT TARGET [MODE] comes from the toolkit's
# secure-file-utils.sh (logging.sh loads it when it sits next to it). Without
# the toolkit a minimal local version takes its place. Until v0.11.0 that
# fallback lived in routing.sh, which only failover-monitor loads: without the
# toolkit, route-guardian had no sfu_write_file at all, so its preventive-alert
# cooldown, repair counters and LTE state file were never written.
if [[ -n "${TOOLKIT_LIB:-}" && -f "${TOOLKIT_LIB}/secure-file-utils.sh" ]] \
        && ! declare -F sfu_write_file >/dev/null 2>&1; then
    # shellcheck source=/dev/null
    source "${TOOLKIT_LIB}/secure-file-utils.sh"
fi
if ! declare -F sfu_write_file >/dev/null 2>&1; then
    # Atomic write via mktemp + install. No locking.
    sfu_write_file() {
        local content="$1"
        local target="$2"
        local mode="${3:-644}"
        local tmp
        tmp="$(mktemp "${target}.XXXXXX")" || return 1
        printf '%s' "$content" > "$tmp" || { rm -f "$tmp"; return 1; }
        install -m "$mode" "$tmp" "$target" && rm -f "$tmp"
    }
fi

# ============================================================================
# CONFIGURATION CONSTANTS
# ============================================================================

# ============================================================================
# MODULE MAP
# ============================================================================
#
# 1. LOGGING — Hybrid Wrapper Pattern (→ Zeile 109)
#    log()                      Legacy-Wrapper über logging.sh (2-Parameter-Signatur)
#
# 2. STATE MANAGEMENT — Pfade, Init, Persistenz (→ Zeile 144)
#    init_state_paths()         State-File-Pfade nach Config-Load setzen
#    init_state_files()         State-Directory + Dateien mit Defaults initialisieren
#    save_state()               Atomic Write eines Key-Value-Paares
#    load_state()               State-Wert lesen mit Default-Fallback
#
# 3. ERROR HANDLING — Abbruch und Traps (→ Zeile 220)
#    die()                      Critical Error → Log + Exit 1
#    setup_error_handling()     INT/TERM/ERR Traps registrieren
#
# 4. VALIDATION — Umgebungsprüfung (→ Zeile 236)
#    validate_environment()     Root-Check, Commands, Interface-Config
#
# 5. UTILITY — Hilfsfunktionen (→ Zeile 351)
#    is_numeric()               Integer/Float-Validierung
#    get_timestamp()            Unix-Timestamp (Sekunden)
#    get_timestamp_ms()         Unix-Timestamp (Millisekunden)
#    get_human_time()           Timestamp → YYYY-MM-DD HH:MM:SS
#    file_older_than()          Datei-Alter gegen Max-Age prüfen
#
# 6. ALERT DELIVERY: plugin call, delivery result, queue with retries
#    send_notification()        Log and send once, returns the delivery result
#    init_alert_outbox()        Queue directory of this service
#    queue_notification()       Log and store until delivered
#    flush_alert_outbox()       Send the stored alerts that are due
#
# ============================================================================

# Default configuration
# (Unused DEFAULT_CHECK_INTERVAL/_FAILURE_THRESHOLD/_RECOVERY_THRESHOLD/
# _LOG_FILE constants removed — values were stale 2025 numbers and the real
# defaults live in the monitor service; only the state dir is consumed here.)
# Shared state lives in the wan-state/ subdirectory of the runtime directory,
# where route-guardian, the metrics collector and the Web-UI read it (see
# docs/explanation/state-file-ownership.md). Not configurable through
# failover.conf (see config.sh); STATE_DIR in the environment still wins.
readonly DEFAULT_STATE_DIR="${RUNTIME_DIR:-/run/linux-dual-wan-failover}/wan-state"

# State management paths (will be set after config load)
STATE_FILE=""
METRICS_FILE=""
LAST_FAILOVER_FILE=""

# Initialize state file paths after config is loaded
init_state_paths() {
    local state_dir="${STATE_DIR:-$DEFAULT_STATE_DIR}"
    STATE_FILE="$state_dir/active_wan"
    METRICS_FILE="$state_dir/connection_metrics"
    LAST_FAILOVER_FILE="$state_dir/last_failover"
    LAST_FAILOVER_TO_BACKUP_FILE="$state_dir/last_failover_to_backup"  # v4.3.0: MIN_BACKUP_TIME tracking

    # Export for use in modules
    export STATE_FILE METRICS_FILE LAST_FAILOVER_FILE LAST_FAILOVER_TO_BACKUP_FILE
}

# ============================================================================
# LOGGING FUNCTIONS (HYBRID WRAPPER PATTERN)
# ============================================================================

# Hybrid wrapper: log() function wraps logging.sh for backward compatibility
# This preserves the existing 2-parameter signature used in all 282 log calls
# across 9 files (main + 8 modules) without requiring any code changes
log() {
    local level="$1"
    shift
    local message="$*"

    # Map legacy log levels to logging.sh functions
    case "$level" in
        INFO)
            log_info "$message"
            ;;
        DEBUG)
            log_debug "$message"
            ;;
        WARNING|WARN)
            log_warning "$message"
            ;;
        ERROR)
            log_error "$message"
            ;;
        CRITICAL)
            # Map CRITICAL to ERROR (logging.sh has no separate CRITICAL level)
            log_error "[CRITICAL] $message"
            ;;
        *)
            # Unknown level - log as info
            log_info "[$level] $message"
            ;;
    esac
}

# ============================================================================
# STATE MANAGEMENT
# ============================================================================

# Initialize state directory
init_state_files() {
    local state_dir="${STATE_DIR:-$DEFAULT_STATE_DIR}"

    # Create state directory if it doesn't exist
    if [[ ! -d "$state_dir" ]]; then
        mkdir -p "$state_dir" || {
            log "ERROR" "Failed to create state directory: $state_dir"
            return 1
        }
    fi

    # Fail loudly if any required path variable was not initialised by the caller.
    : "${STATE_FILE:?init_state_files: STATE_FILE is not set - aborting init}"
    : "${METRICS_FILE:?init_state_files: METRICS_FILE is not set - aborting init}"
    : "${LAST_FAILOVER_FILE:?init_state_files: LAST_FAILOVER_FILE is not set - aborting init}"

    # Initialize state files with defaults using secure-file-utils
    # sfu_write_file now supports optional third parameter for permissions (644)
    if [[ ! -f "$STATE_FILE" ]]; then
        sfu_write_file "primary" "$STATE_FILE" "644" || {
            log "ERROR" "Failed to initialize $STATE_FILE"
            return 1
        }
    fi
    if [[ ! -f "$METRICS_FILE" ]]; then
        sfu_write_file "{}" "$METRICS_FILE" "644" || {
            log "ERROR" "Failed to initialize $METRICS_FILE"
            return 1
        }
    fi
    if [[ ! -f "$LAST_FAILOVER_FILE" ]]; then
        sfu_write_file "0" "$LAST_FAILOVER_FILE" "644" || {
            log "ERROR" "Failed to initialize $LAST_FAILOVER_FILE"
            return 1
        }
    fi

    log "DEBUG" "State files initialized in $state_dir (permissions: 644)"
}

# Save state safely with atomic write
save_state() {
    local key="$1"
    local value="$2"
    local state_dir="${STATE_DIR:-$DEFAULT_STATE_DIR}"
    local target_file="$state_dir/$key"

    # Atomic write using secure-file-utils with 644 permissions
    # (644 = world-readable, needed for failover-metrics-collector running as admin user)
    if sfu_write_file "$value" "$target_file" "644"; then
        log "DEBUG" "Saved state: $key = $value (permissions: 644)"
        return 0
    else
        log "ERROR" "Failed to save state: $key"
        return 1
    fi
}

# Load state with default fallback
load_state() {
    local key="$1"
    local default="${2:-}"
    local state_dir="${STATE_DIR:-$DEFAULT_STATE_DIR}"
    local state_file="$state_dir/$key"

    if [[ -r "$state_file" ]]; then
        cat "$state_file" 2>/dev/null || echo "$default"
    else
        echo "$default"
    fi
}

# ============================================================================
# ERROR HANDLING
# ============================================================================

# Die with critical error
die() {
    log "CRITICAL" "$*"
    exit 1
}

# Setup error traps
setup_error_handling() {
    trap 'log "ERROR" "Script interrupted by signal"' INT TERM
    trap 'log "ERROR" "Script failed on line $LINENO"' ERR
}

# ============================================================================
# VALIDATION FUNCTIONS
# ============================================================================

# Validate environment and dependencies
validate_environment() {
    local errors=0

    # Check if running as root
    if [[ $EUID -ne 0 ]]; then
        log "ERROR" "Must run as root for route manipulation"
        ((errors++))
    fi

    # Check required commands
    local required_commands=("ip" "ping" "bc" "curl")
    for cmd in "${required_commands[@]}"; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            log "ERROR" "Required command not found: $cmd"
            ((errors++)) || true
        fi
    done

    # Optional hardware-monitoring backend (Raspberry Pi `vcgencmd`).
    # Failover does not depend on hardware sensors — this is informational.
    # Future versions will support pluggable HARDWARE_TEMP_BACKEND with a
    # `thermal_zone0` reader as the cross-platform default.
    if [[ "${HARDWARE_TEMP_BACKEND:-none}" == "vcgencmd" ]] \
        && ! command -v vcgencmd >/dev/null 2>&1; then
        log "WARNING" "HARDWARE_TEMP_BACKEND=vcgencmd but binary not found — hardware monitoring disabled"
    fi

    # Validate configuration
    if [[ -z "${PRIMARY_IFACE:-}" ]] || [[ -z "${BACKUP_IFACE:-}" ]]; then
        log "ERROR" "PRIMARY_IFACE and BACKUP_IFACE must be configured"
        ((errors++))
    fi

    if [[ $errors -gt 0 ]]; then
        die "Environment validation failed with $errors errors"
    fi

    log "INFO" "Environment validation passed"
}

# ============================================================================
# SIGNAL HANDLING & LIFECYCLE
# ============================================================================
# setup_signal_handlers/handle_event_signal/graceful_shutdown/
# cleanup_temp_files removed: dead code that exclusively referenced functions
# of the long-removed events module (handle_instant_failover_event etc.).
# The monitor service registers its own traps (handle_instant_failover,
# handle_shutdown).

# ============================================================================
# UTILITY
# ============================================================================

# Check if value is numeric (integer or float, trailing dot accepted)
# SSOT — network.sh nutzt diese Definition via export -f (keine eigene Kopie mehr)
is_numeric() {
    [[ "$1" =~ ^[0-9]+\.?[0-9]*$ ]]
}

# Get current timestamp
get_timestamp() {
    date +%s
}

# Get timestamp with millisecond precision (Best Practices 2025)
get_timestamp_ms() {
    date +%s%3N
}

# v3.3.0: Get monotonic time (seconds since boot) - immune to NTP clock skew
# Use for anti-flapping and cooldown timers where wall clock jumps would cause issues
get_monotonic_time() {
    awk '{print int($1)}' /proc/uptime
}

# Get human readable time
get_human_time() {
    local timestamp="${1:-$(get_timestamp)}"
    date -d "@$timestamp" '+%Y-%m-%d %H:%M:%S'
}

# Check if file is older than N seconds
file_older_than() {
    local file="$1"
    local max_age="$2"

    if [[ ! -f "$file" ]]; then
        return 0  # Non-existent files are considered "old"
    fi

    local file_time
    file_time=$(stat -c %Y "$file" 2>/dev/null || echo 0)
    local current_time
    current_time=$(get_timestamp)
    local age
    age=$(( ${current_time:-0} - ${file_time:-0} ))

    [[ $age -gt $max_age ]]
}

# ============================================================================
# ALERT DELIVERY
# ============================================================================
#
# An alert counts as delivered once the plugin's send_alert returns 0. The
# result travels up:
#   0                 delivered (or ALERTING_BACKEND=none: nothing to deliver)
#   ALERT_RC_CONFIG   cannot be delivered with this configuration (no webhook
#                     URL, no plugin file): one journal warning, no retry
#   1                 not delivered
#
# send_notification   sends once, now, and returns the result.
# queue_notification  stores the alert first; flush_alert_outbox removes it
#                     after delivery and otherwise tries again. For callers
#                     that remember "alerted" and do not raise the alert again.
#
# Plugin contract: plugins/alerting/README.md

readonly ALERT_RC_CONFIG=78        # EX_CONFIG from sysexits.h
readonly ALERT_RETRY_INTERVAL=60   # seconds between two attempts for one alert

_log_notification() {
    local message="$1" level="$2"
    case "$level" in
        critical|error)  log "ERROR" "[NOTIFICATION] $message" ;;
        warning|warn)    log "WARNING" "[NOTIFICATION] $message" ;;
        *)               log "INFO" "[NOTIFICATION] $message" ;;
    esac
}

# One warning per service start. The flag file next to the queue covers the
# background jobs, whose variables are lost; init_alert_outbox removes it.
_alert_config_warned=false
_warn_alert_config() {
    local flag="${ALERT_OUTBOX_DIR:-}/.config-warned"
    if [[ "$_alert_config_warned" == "true" ]]; then
        return 0
    fi
    _alert_config_warned=true
    if [[ -d "${ALERT_OUTBOX_DIR:-}" ]]; then
        if [[ -e "$flag" ]]; then
            return 0
        fi
        : 2>/dev/null > "$flag" || true
    fi
    log "WARNING" "Alerts are not delivered: $1 (ALERTING_BACKEND=${ALERTING_BACKEND:-none}). Fix the configuration and restart the service"
}

# Load the plugin once per process. Resolution order matches the contract
# documented in plugins/alerting/README.md:
#   1. ALERTING_PLUGIN_PATH        (custom plugins outside the dir)
#   2. ALERTING_PLUGIN_DIR/<backend>.sh
#   3. <repo>/plugins/alerting/<backend>.sh   (dev / bats tests)
_load_alerting_plugin() {
    local backend="${ALERTING_BACKEND:-none}"
    if declare -F send_alert >/dev/null 2>&1; then
        return 0
    fi

    # Reject unsafe backend names early (path traversal, shell metacharacters).
    if [[ ! "$backend" =~ ^[a-zA-Z0-9_-]+$ ]]; then
        _warn_alert_config "invalid backend name"
        return "$ALERT_RC_CONFIG"
    fi

    local plugin=""
    if [[ -n "${ALERTING_PLUGIN_PATH:-}" ]]; then
        if [[ -f "$ALERTING_PLUGIN_PATH" ]]; then
            plugin="$ALERTING_PLUGIN_PATH"
        else
            log "WARNING" "ALERTING_PLUGIN_PATH set but file not found: $ALERTING_PLUGIN_PATH"
        fi
    fi
    if [[ -z "$plugin" ]]; then
        local plugin_dir="${ALERTING_PLUGIN_DIR:-/usr/local/lib/linux-dual-wan-failover/plugins/alerting}"
        if [[ -f "${plugin_dir}/${backend}.sh" ]]; then
            plugin="${plugin_dir}/${backend}.sh"
        fi
    fi
    if [[ -z "$plugin" ]]; then
        # Fallback: repository-relative path (dev / bats tests)
        local repo_plugin
        repo_plugin="$(readlink -f "$(dirname "${BASH_SOURCE[0]}")/../../plugins/alerting/${backend}.sh" 2>/dev/null || true)"
        [[ -f "$repo_plugin" ]] && plugin="$repo_plugin"
    fi
    if [[ -z "$plugin" ]]; then
        _warn_alert_config "plugin file not found"
        return "$ALERT_RC_CONFIG"
    fi

    # shellcheck source=/dev/null
    source "$plugin" 2>/dev/null || true
    if ! declare -F send_alert >/dev/null 2>&1; then
        _warn_alert_config "$plugin defines no send_alert"
        return "$ALERT_RC_CONFIG"
    fi
    return 0
}

# One delivery attempt. Returns 0, ALERT_RC_CONFIG or 1.
_deliver_alert() {
    local message="$1" level="$2"
    local alert_type="INFO_FAILOVER"
    case "$level" in
        critical|error)  alert_type="CRIT_FAILOVER" ;;
        warning|warn)    alert_type="WARN_FAILOVER" ;;
    esac

    _load_alerting_plugin || return

    local rc=0
    send_alert "$alert_type" "$message" >/dev/null 2>&1 || rc=$?
    case "$rc" in
        0)
            return 0
            ;;
        "$ALERT_RC_CONFIG")
            _warn_alert_config "the plugin is not configured, for example without a webhook URL"
            return "$ALERT_RC_CONFIG"
            ;;
        *)
            log "DEBUG" "send_alert returned $rc"
            return 1
            ;;
    esac
}

# Usage: send_notification "message" ["level"]
# Levels: info (default) | warning|warn | critical|error
# Always logs. Returns the delivery result, see the section header.
send_notification() {
    local message="${1:-}"
    local level="${2:-info}"

    [[ -n "$message" ]] || {
        log "ERROR" "send_notification: Message cannot be empty"
        return 1
    }
    _log_notification "$message" "$level"
    if [[ "${ALERTING_BACKEND:-none}" == "none" ]]; then
        return 0
    fi

    local rc=0
    _deliver_alert "$message" "$level" || rc=$?
    if [[ $rc -eq 1 ]]; then
        log "WARNING" "Alert not delivered: ${message%%$'\n'*}"
    fi
    return "$rc"
}

# Usage: init_alert_outbox DIR, once per service start. DIR has to survive a
# restart of the service and belong to it alone.
init_alert_outbox() {
    ALERT_OUTBOX_DIR="$1"
    rm -f "${ALERT_OUTBOX_DIR}/.config-warned" 2>/dev/null || true
}

# Usage: queue_notification KEY "message" ["level"]
# KEY names the kind of alert, RECOVERY_<KEY> is its all-clear. The queue holds
# one alert per KEY, so an outage of the webhook cannot fill the disk: while
# one waits, later ones of the same KEY are only logged, because the first
# carries the start of the fault. Leaves no process behind, so it may run while
# the caller holds a lock; flush_alert_outbox does the sending.
# File: created (epoch), level, message. Its mtime: last attempt, 0 = none yet.
queue_notification() {
    local key="${1:-}" message="${2:-}" level="${3:-info}"
    local dir="${ALERT_OUTBOX_DIR:-}"

    if [[ ! "$key" =~ ^[A-Za-z0-9_]+$ ]]; then
        log "ERROR" "queue_notification: invalid key '$key'"
        return 1
    fi
    if [[ -z "$dir" || -z "$message" || "${ALERTING_BACKEND:-none}" == "none" ]]; then
        send_notification "$message" "$level"
        return
    fi

    local file="$dir/${key}.msg" tmp=""
    if [[ -e "$file" ]]; then
        _log_notification "$message" "$level"
        log "INFO" "Alert $key not queued again, an earlier one is still undelivered"
    elif mkdir -p "$dir" 2>/dev/null \
        && tmp=$(mktemp "$dir/.${key}.XXXXXX" 2>/dev/null) \
        && printf '%s\n%s\n%s\n' "$(date +%s)" "$level" "$message" > "$tmp" \
        && touch -d @0 "$tmp" \
        && mv -f "$tmp" "$file"; then
        _log_notification "$message" "$level"
    else
        [[ -z "$tmp" ]] || rm -f "$tmp"
        log "WARNING" "Cannot store alerts in $dir, sending $key once without a retry"
        send_notification "$message" "$level"
        return
    fi
    # The fault is back: an all-clear nobody has received yet is outdated.
    # Has to come after the write above, see _requeue_alert.
    rm -f "$dir/RECOVERY_${key}.msg"
    return 0
}

# Put an alert back after a failed or interrupted attempt. An all-clear is
# dropped if its alert was raised again during the attempt.
_requeue_alert() {
    local sending="$1"
    local file="${sending%.sending}.msg"
    local name="${file##*/}"
    mv -f "$sending" "$file"
    if [[ "$name" == RECOVERY_* && -e "${file%/*}/${name#RECOVERY_}" ]]; then
        rm -f "$file"
    fi
}

# One attempt for one queue file, if it is due. The caller holds the queue lock.
_send_queued_alert() {
    local file="$1"
    local key="${file##*/}"
    key="${key%.msg}"
    local now last
    now=$(date +%s)
    last=$(stat -c %Y "$file" 2>/dev/null) || return 0
    # last > now: the clock was set back; waiting for it could take years
    if (( last != 0 && last <= now && now - last < ALERT_RETRY_INTERVAL )); then
        return 0
    fi

    # Renamed during the attempt, so an alert queued meanwhile is not removed
    # together with this one.
    local sending="${file%.msg}.sending"
    touch "$file"
    mv -f "$file" "$sending" || return 0

    local created level message delayed=false
    { read -r created; read -r level; message=$(cat); } < "$sending"
    [[ "$created" =~ ^[0-9]+$ ]] || created=$now
    if (( now - created >= ALERT_RETRY_INTERVAL )); then
        delayed=true
        message+=$'\n\n'"Delayed delivery, this message is from $(date -d "@$created" '+%Y-%m-%d %H:%M:%S')."
    fi

    # 9>&-: a process the plugin leaves behind must not keep the queue lock
    local rc=0
    _deliver_alert "$message" "$level" 9>&- || rc=$?
    if [[ $rc -eq 1 ]]; then
        _requeue_alert "$sending"
        if [[ $last -eq 0 ]]; then
            log "WARNING" "Alert $key not delivered, next attempt in ${ALERT_RETRY_INTERVAL}s at the earliest"
        fi
        return 0
    fi
    rm -f "$sending"
    if [[ $rc -eq 0 && "$delayed" == "true" ]]; then
        log "INFO" "Alert $key delivered $(( now - created ))s late"
    fi
    return 0
}

# Send every queued alert that is due. Call it in each cycle of a service: in
# the background where a slow webhook must not hold up the loop, and never
# while holding a lock, which a background job would inherit. Of two calls at
# the same time the second waits for the first.
flush_alert_outbox() {
    local dir="${ALERT_OUTBOX_DIR:-}"
    if [[ -z "$dir" || "${ALERTING_BACKEND:-none}" == "none" ]]; then
        return 0
    fi
    if ! compgen -G "$dir/*.msg" >/dev/null && ! compgen -G "$dir/*.sending" >/dev/null; then
        return 0
    fi

    (
        flock -w 30 9 || exit 0
        # With the lock held nobody else is sending: these were interrupted
        for file in "$dir"/*.sending; do
            [[ ! -e "$file" ]] || _requeue_alert "$file"
        done
        for file in "$dir"/*.msg; do
            [[ "${file##*/}" == RECOVERY_* ]] || _send_queued_alert "$file"
        done
        # An all-clear goes out only after its alert
        for file in "$dir"/RECOVERY_*.msg; do
            [[ -e "$dir/${file##*/RECOVERY_}" ]] || _send_queued_alert "$file"
        done
        exit 0
    ) 9>"$dir/.lock" || log "WARNING" "Sending queued alerts was aborted, they stay queued"
    return 0
}

# Export functions for use by other modules
export -f log save_state load_state die validate_environment
export -f is_numeric get_timestamp get_timestamp_ms get_monotonic_time get_human_time file_older_than
