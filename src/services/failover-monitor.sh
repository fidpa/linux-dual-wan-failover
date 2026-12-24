#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# failover-monitor — main orchestrator daemon for linux-dual-wan-failover
#
# Periodically scores both WAN interfaces, evaluates anti-flap and hysteresis
# rules, and switches the default route when the backup outscores the
# primary. Also handles SIGUSR1 from `nmcli-failover-monitor`: the signal is
# picked up at the start of the next loop iteration and triggers an immediate
# re-score, so a link loss skips the failure counter.
#
# Configured via /etc/linux-dual-wan-failover/failover.conf (overridable
# via FAILOVER_CONF_PATH).
#
set -o pipefail

# ---- Paths ------------------------------------------------------------------

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
readonly SCRIPT_DIR

# Allow LIB_DIR override for testing / non-standard install paths.
LIB_DIR="${LIB_DIR:-${SCRIPT_DIR}/../lib}"
readonly LIB_DIR

readonly PID_FILE="${PID_FILE:-/run/failover-monitor.pid}"

# ---- Manual-action handshake (optional Web-UI) ----------------------------
#
# The Web-UI deposits an atomic JSON file in the runtime directory; we poll
# it once per main-loop iteration. The web app cannot mutate the routing
# table directly — every manual action funnels through this handshake so
# the daemon stays the single owner of state.
#
# Default paths align with the systemd RuntimeDirectory of failover-monitor.
# Not configurable through failover.conf (see config.sh): route-guardian,
# the metrics collector and the Web-UI unit have the same paths built in.
# Made readonly only after load_failover_config: a RUNTIME_DIR line from an
# older config would otherwise hit a readonly variable (a bash error in the
# journal) instead of being discarded with config.sh's warning.
RUNTIME_DIR="${RUNTIME_DIR:-/run/linux-dual-wan-failover}"
readonly WAN_STATE_DIR="${WAN_STATE_DIR:-${RUNTIME_DIR}/wan-state}"
readonly MANUAL_ACTION_FILE="${MANUAL_ACTION_FILE:-${WAN_STATE_DIR}/manual_action.json}"
readonly MANUAL_ACTION_PROCESSED_IDS_FILE="${MANUAL_ACTION_PROCESSED_IDS_FILE:-${WAN_STATE_DIR}/manual_action_processed_ids}"
readonly MANUAL_ACTION_MAX_AGE_SECONDS=30
readonly MANUAL_ACTION_PROCESSED_IDS_MAX=100

# ---- Library imports --------------------------------------------------------

if [[ ! -f "${LIB_DIR}/common.sh" ]]; then
    echo "FATAL: common.sh library not found at ${LIB_DIR}/common.sh" >&2
    exit 1
fi
# shellcheck source=../lib/common.sh
source "${LIB_DIR}/common.sh" || exit 1

# Single source of truth: the VERSION file, resolved by common.sh. Declared
# here (not above) because it depends on common.sh having been sourced.
readonly SCRIPT_VERSION="${PROJECT_VERSION}"

# shellcheck source=../lib/performance.sh
source "${LIB_DIR}/performance.sh" || {
    log_error "Failed to load performance.sh"
    exit 1
}

# shellcheck source=../lib/network.sh
source "${LIB_DIR}/network.sh" || {
    log_error "Failed to load network.sh"
    exit 1
}

# shellcheck source=../lib/routing.sh
source "${LIB_DIR}/routing.sh" || {
    log_error "Failed to load routing.sh"
    exit 1
}

# Optional: detect code changes and trigger a clean restart on next loop.
# shellcheck source=../lib/script-watch.sh
source "${LIB_DIR}/script-watch.sh" 2>/dev/null || \
    log_warning "script-watch.sh not loaded — automatic restart on code update disabled"

# Now enable strict mode (after all libraries loaded safely).
set -u

# ============================================================================
# CONFIGURATION
# ============================================================================

# Base config, then the Web-UI override file (integer tunables only, sourced
# last so overrides win). See config.sh for why this replaces EnvironmentFile=.
# shellcheck source=../lib/config.sh
source "${LIB_DIR}/config.sh" || exit 1
load_failover_config
readonly RUNTIME_DIR

# Initialize state paths
init_state_paths

# Interface configuration
PRIMARY_IFACE="${PRIMARY_IFACE:-eth0}"
BACKUP_IFACE="${BACKUP_IFACE:-lte0}"

# Network test targets (required by performance.sh)
# Default guard instead of unconditional assignment — values from
# failover.conf were previously overwritten right after the config load.
# shellcheck disable=SC2034 # consumed by sourced lib/performance.sh
if [[ -z "${CHECK_IPS[*]:-}" ]]; then
    CHECK_IPS=("8.8.8.8" "1.1.1.1" "9.9.9.9" "208.67.222.222")
fi
# shellcheck disable=SC2034 # consumed by sourced lib/performance.sh
if [[ -z "${DNS_SERVERS[*]:-}" ]]; then
    DNS_SERVERS=("8.8.8.8" "1.1.1.1")
fi

# Monitoring intervals
# Defaults synchronized with failover.conf (production-tuned values).
# These activate only if failover.conf is missing or unloadable.
CHECK_INTERVAL="${CHECK_INTERVAL:-15}"  # Check every 15 seconds (failover.conf override)
METRICS_EXPORT_INTERVAL="${METRICS_EXPORT_INTERVAL:-5}"  # Export metrics every 5s

# Failover thresholds (synchronized with failover.conf)
FAILURE_THRESHOLD="${FAILURE_THRESHOLD:-5}"  # 5 consecutive failures (v4.7.1: 3→5 false-positive fix)
RECOVERY_THRESHOLD="${RECOVERY_THRESHOLD:-20}"  # 20 consecutive successes
EMERGENCY_THRESHOLD="${EMERGENCY_THRESHOLD:-15}"  # Score < 15 = emergency

# Degraded threshold, configurable (was hardcoded 60 in three places).
# Used by update_interface_counters() + is_standard_failover_needed();
# editable via the web UI config editor (the field existed there already
# but had no effect).
FAILOVER_THRESHOLD_DOWN="${FAILOVER_THRESHOLD_DOWN:-60}"

# Anti-flapping protection (synchronized with failover.conf)
ANTI_FLAPPING_DELAY="${ANTI_FLAPPING_DELAY:-600}"  # 10 minutes between failovers
ANTI_FLAPPING_DELAY_INSTANT="${ANTI_FLAPPING_DELAY_INSTANT:-60}"  # 60s for instant_event (v4.1.1 #4)
# Manual actions from the Web-UI (manual_failback, manual_failover_force) are a
# deliberate operator decision. The full ANTI_FLAPPING_DELAY only locked the
# operator out: the automatic path back to the backup (emergency, critical
# packet loss) has no cooldown anyway. 60 s catch a click right after a switch;
# the Web-UI rate limit covers repeated clicks.
MANUAL_ACTION_COOLDOWN="${MANUAL_ACTION_COOLDOWN:-60}"

# v4.4.0: Minimum time on backup WAN after failover
MIN_BACKUP_TIME="${MIN_BACKUP_TIME:-3600}"  # 60 minutes in seconds (default: 3600s = 60min)

# v4.7.1: Minimum continuous stability duration for primary interface (reduced from 3600s)
# Schadensdauer pro False-Positive 65→20min, Flapping-Schutz weiter via MIN_BACKUP_TIME + ANTI_FLAPPING_DELAY
MIN_STABLE_DURATION="${MIN_STABLE_DURATION:-900}"  # 15 minutes in seconds (synchronized with failover.conf)

# v4.1.7: Both-interfaces-degraded threshold (triggers alert, not failover)
BOTH_DEGRADED_THRESHOLD="${BOTH_DEGRADED_THRESHOLD:-25}"

# One both-degraded situation gets one alert, then at most one reminder per
# interval. It closes with an all-clear once a full interval has passed without
# both scores at or below the threshold, so a score oscillating around the
# threshold keeps one situation open instead of opening a new one per swing.
BOTH_DEGRADED_ALERT_COOLDOWN="${BOTH_DEGRADED_ALERT_COOLDOWN:-3600}"

# A value that is no whole number ("3600s") breaks the comparisons, so the
# situation would never close and later situations would stay silent. Values
# below 60 turn every check into an all-clear plus a new alert. Both fall back
# to 3600 with a warning; leading zeros are read as decimal.
_normalize_both_degraded_cooldown() {
    if [[ ! "$BOTH_DEGRADED_ALERT_COOLDOWN" =~ ^[0-9]+$ ]] \
        || [[ $((10#$BOTH_DEGRADED_ALERT_COOLDOWN)) -lt 60 ]]; then
        log_warning "BOTH_DEGRADED_ALERT_COOLDOWN='$BOTH_DEGRADED_ALERT_COOLDOWN' is not a whole number of seconds >= 60, using 3600"
        BOTH_DEGRADED_ALERT_COOLDOWN=3600
    else
        BOTH_DEGRADED_ALERT_COOLDOWN=$((10#$BOTH_DEGRADED_ALERT_COOLDOWN))
    fi
    return 0
}
_normalize_both_degraded_cooldown

# v4.5.0: Critical packet loss threshold (bypasses score-based logic)
CRITICAL_PACKET_LOSS="${CRITICAL_PACKET_LOSS:-50}"  # 50% packet loss = critical

# v4.7.0: Minimum primary score for failback after stability requirements met
MIN_FAILBACK_SCORE="${MIN_FAILBACK_SCORE:-60}"  # 60 = matches stability window threshold

# Stability-window reset threshold (anti-flap).
# See failover.conf for full rationale. Must be <= FAILOVER_THRESHOLD_DOWN.
STABILITY_RESET_THRESHOLD="${STABILITY_RESET_THRESHOLD:-50}"

# Emergency-failback thresholds: trigger failback when the backup is UP but
# end-to-end measurements (DNS time) indicate the link is unusable.
EMERGENCY_FAILBACK_DNS_THRESHOLD_MS="${EMERGENCY_FAILBACK_DNS_THRESHOLD_MS:-800}"
EMERGENCY_FAILBACK_DEGRADED_CHECKS="${EMERGENCY_FAILBACK_DEGRADED_CHECKS:-6}"
EMERGENCY_FAILBACK_MIN_PRIMARY_SCORE="${EMERGENCY_FAILBACK_MIN_PRIMARY_SCORE:-60}"
EMERGENCY_FAILBACK_MIN_BACKUP_TIME="${EMERGENCY_FAILBACK_MIN_BACKUP_TIME:-1800}"
EMERGENCY_FAILBACK_COOLDOWN="${EMERGENCY_FAILBACK_COOLDOWN:-3600}"
WAN_QUALITY_PROM_MAX_AGE="${WAN_QUALITY_PROM_MAX_AGE:-300}"

# v4.8.0: Runtime state for emergency failback (not persisted — resets on restart)
backup_degraded_streak=0            # Consecutive FRESH readings with backup DNS > threshold
backup_degraded_last_mtime=0        # mtime of the last counted wan_quality.prom (prevents double counting)
last_emergency_failback_mono=0      # Monotonic timestamp of last emergency failback

# Rate limit for the "failover blocked by quota hard block" notification
QUOTA_BLOCK_NOTIFY_INTERVAL="${QUOTA_BLOCK_NOTIFY_INTERVAL:-3600}"
last_quota_block_notify_mono=0
# Carrier read path; tests point it at a fixture (CI runners have no WAN NICs)
SYS_CLASS_NET="${SYS_CLASS_NET:-/sys/class/net}"

# v4.7.0: Prolonged backup time alert thresholds
PROLONGED_BACKUP_ALERT_TIME="${PROLONGED_BACKUP_ALERT_TIME:-7200}"  # 2 hours on backup = alert
PROLONGED_BACKUP_ALERT_INTERVAL="${PROLONGED_BACKUP_ALERT_INTERVAL:-14400}"  # Rate limit: 1 per 4h

# Rate limit for the prolonged-backup alert (prevent alert spam)
last_prolonged_backup_alert=0

# Both-degraded situation. Intervals use the monotonic clock, so an NTP step
# after boot neither closes nor stretches a situation; the wall-clock values
# are for the alert text only.
both_degraded_since=0            # wall clock: start of the open situation, 0 = none open
both_degraded_last_seen=0        # wall clock: last check with both scores <= BOTH_DEGRADED_THRESHOLD
both_degraded_last_seen_mono=0   # monotonic: same moment
last_degraded_alert_mono=0       # monotonic: last alert or reminder

# State variables
declare -gA connection_scores
# shellcheck disable=SC2034 # legacy state, kept for compat with debug dumps
declare -gA failure_counts
# shellcheck disable=SC2034 # legacy state, kept for compat with debug dumps
declare -gA recovery_counts
declare -gA consecutive_failures  # NEW: Track consecutive failures for FAILURE_THRESHOLD
declare -gA consecutive_recoveries  # NEW: Track consecutive recoveries for RECOVERY_THRESHOLD

current_wan="primary"
last_failover_time=0
last_failover_mono=0  # v4.6.1 FIX M3: Monotonic timestamp for anti-flapping (NTP-safe)
last_metrics_export=0
instant_event_pending=0  # NEW (v4.1.1): Flag for signal handler safety
both_interfaces_down=0  # NEW (v4.1.1 #5): State machine for both-down scenario
last_primary_recovery_time=0  # NEW (v4.3.1): Timestamp when PRIMARY last became healthy (for MIN_STABLE_DURATION)

# ============================================================================
# MODULE MAP — 20 Funktionen in 6 Gruppen
# ============================================================================
#
# 1. STATE ACCESSORS — set -u sichere Getter für assoziative Arrays (→ Zeile 313)
#    get_connection_score()                Score eines Interface auslesen
#    get_consecutive_failures()            Konsekutive Fehler eines Interface
#    get_consecutive_recoveries()          Konsekutive Erfolge eines Interface
#
# 2. SIGNAL HANDLERS — USR1 Instant-Failover, TERM Graceful Shutdown (→ Zeile 335)
#    handle_instant_failover()             USR1-Flag setzen (POSIX-konform, kein I/O)
#    handle_shutdown()                     Metriken exportieren, PID-File aufräumen
#
# 3. FAILOVER EVALUATION — Counter-Updates, Schwellenwerte, Degraded-Handling (→ Zeile 365)
#    update_interface_counters()           Consecutive-Counter für beide Interfaces aktualisieren
#    is_emergency_failover_needed()        Score < EMERGENCY_THRESHOLD + Backup viable
#    is_standard_failover_needed()         FAILURE_THRESHOLD + Score < 60 + Delta > 20
#    is_severely_degraded_failover_needed() eth0 ≤ 30 + 3 Failures (Bypass MIN_QUALITY_DELTA)
#    is_failback_needed()                  Recovery + MIN_BACKUP_TIME + MIN_STABLE_DURATION + Hysterese
#    process_instant_failover_request()    USR1-Verarbeitung mit frischen Scores (Cache invalidiert)
#    refresh_interface_scores()            Zentraler Score-Refresh für beide Interfaces
#    handle_both_interfaces_down()         Beide Scores = 0 → Degraded Mode, Counter-Reset
#    handle_both_interfaces_degraded()     Both ≤ 25 → one alert per situation, reminders, stabilization
#    resolve_both_degraded_if_quiet()      All-clear after BOTH_DEGRADED_ALERT_COOLDOWN without a finding
#
# 4. FAILOVER EXECUTION — Route-Wechsel, Packet-Loss-Bypass, Orchestrierung (→ Zeile 635)
#    perform_failover()                    Anti-Flapping + safe_route_change + State-Update
#    is_critical_packet_loss()             Packet Loss > 50% → Bypass Score-Logik
#    check_failover_conditions()           Haupt-Orchestrator: Decision Tree aller Bedingungen
#
# 5. METRICS EXPORT — JSON für failover-metrics-collector.py (→ Zeile 856)
#    export_current_metrics()              Scores als JSON nach /run/linux-dual-wan-failover/wan-state/ exportieren
#
# 6. MONITORING LOOP — Hauptschleife mit Fixed-Rate Timing (→ Zeile 869)
#    main()                                Init + While-Loop (30s Intervall, Cache-Cleanup, Stats)
#
# ============================================================================

# ============================================================================
# STATE ACCESSORS
# ============================================================================

# Safe getter for connection scores (prevents set -u crashes on missing keys)
get_connection_score() {
    local iface="$1"
    echo "${connection_scores[$iface]:-0}"
}

# Safe getter for consecutive failures
get_consecutive_failures() {
    local iface="$1"
    echo "${consecutive_failures[$iface]:-0}"
}

# Safe getter for consecutive recoveries
get_consecutive_recoveries() {
    local iface="$1"
    echo "${consecutive_recoveries[$iface]:-0}"
}

# ============================================================================
# SIGNAL HANDLERS
# ============================================================================

# USR1: Instant failover trigger (from nmcli-failover-monitor.sh)
# v4.2.0 ARCHITECTURE REVIEW FIX #4: POSIX-compliant signal handler (no I/O operations)
# Signal handlers must be kept minimal - logging moved to main loop
handle_instant_failover() {
    instant_event_pending=1  # Only flag assignment - no logging (not signal-safe)
    return 0
}

# TERM: Graceful shutdown
handle_shutdown() {
    log_info "SIGTERM received - shutting down gracefully"

    # Export final metrics (no timeout - bash function not available in subshell)
    # v4.1.3 FIX: Removed timeout wrapper (caused "command not found" error)
    export_current_metrics || log_warning "Failed to export final metrics"

    # Cleanup PID file
    rm -f "$PID_FILE"

    log_info "Failover Monitor v${SCRIPT_VERSION} stopped"
    exit 0
}

trap handle_instant_failover USR1
trap handle_shutdown SIGTERM SIGINT

# ============================================================================
# FAILOVER EVALUATION
# ============================================================================

# Update consecutive counters for interfaces (no side effects)
update_interface_counters() {
    local eth0_score="$1"
    local lte0_score="$2"

    # Update PRIMARY interface counters
    if [[ $eth0_score -lt $FAILOVER_THRESHOLD_DOWN ]]; then
        # Primary is degraded — counts toward FAILURE_THRESHOLD (failover pathway)
        consecutive_failures[$PRIMARY_IFACE]=$((${consecutive_failures[$PRIMARY_IFACE]:-0} + 1))
        consecutive_recoveries[$PRIMARY_IFACE]=0

        # Stability-window reset uses a separate threshold, intended to let
        # scores in [STABILITY_RESET_THRESHOLD .. 59] keep the window open
        # while only a real degradation resets it.
        #
        # NOTE: this reset is effectively redundant. consecutive_recoveries is
        # zeroed unconditionally above, and that is gate 1 of
        # is_failback_needed() — so last_primary_recovery_time is never read
        # while the primary is degraded. Once the primary recovers,
        # prev_recoveries == 0 restarts the window anyway (see below). The
        # threshold therefore affects the log line, not the failback timing.
        # Left as-is deliberately: making the window genuinely survive a dip
        # would *loosen* failback gating, which is the wrong direction.
        if [[ $last_primary_recovery_time -gt 0 ]] && [[ $eth0_score -lt $STABILITY_RESET_THRESHOLD ]]; then
            log_warning "PRIMARY stability window reset (${PRIMARY_IFACE}=$eth0_score < STABILITY_RESET_THRESHOLD=$STABILITY_RESET_THRESHOLD, was stable since $(date -d "@$last_primary_recovery_time" '+%H:%M:%S'))"
            last_primary_recovery_time=0
        fi

        log_debug "Primary degraded: ${PRIMARY_IFACE}=$eth0_score (consecutive failures: ${consecutive_failures[$PRIMARY_IFACE]}/$FAILURE_THRESHOLD, reset_warning=$([[ $eth0_score -lt $STABILITY_RESET_THRESHOLD ]] && echo yes || echo no))"
    else
        # Primary is healthy
        consecutive_failures[$PRIMARY_IFACE]=0
        local prev_recoveries=${consecutive_recoveries[$PRIMARY_IFACE]:-0}
        consecutive_recoveries[$PRIMARY_IFACE]=$((prev_recoveries + 1))

        # v4.3.1: Track stability window start (when counter goes 0→1 after degradation)
        if [[ $prev_recoveries -eq 0 ]]; then
            last_primary_recovery_time=$(date +%s)
            log_info "PRIMARY stability window started (${PRIMARY_IFACE}=$eth0_score, recovery from degradation)"
        fi

        log_debug "Primary healthy: ${PRIMARY_IFACE}=$eth0_score (consecutive recoveries: ${consecutive_recoveries[$PRIMARY_IFACE]}/$RECOVERY_THRESHOLD)"
    fi

    # Update BACKUP interface counters (for diagnostics)
    if [[ $lte0_score -lt $FAILOVER_THRESHOLD_DOWN ]]; then
        consecutive_failures[$BACKUP_IFACE]=$((${consecutive_failures[$BACKUP_IFACE]:-0} + 1))
        consecutive_recoveries[$BACKUP_IFACE]=0
    else
        consecutive_failures[$BACKUP_IFACE]=0
        consecutive_recoveries[$BACKUP_IFACE]=$((${consecutive_recoveries[$BACKUP_IFACE]:-0} + 1))
    fi
    return 0
}

# Detect if emergency failover is needed (returns 0=yes, 1=no)
is_emergency_failover_needed() {
    local eth0_score="$1"
    local lte0_score="$2"

    # v4.6.1 FIX: Skip if already on backup (prevent redundant failovers)
    [[ "$current_wan" == "primary" ]] \
        && [[ $eth0_score -lt $EMERGENCY_THRESHOLD ]] && [[ $lte0_score -gt 50 ]]
}

# Detect if standard failover is needed (returns 0=yes, 1=no)
is_standard_failover_needed() {
    local eth0_score="$1"
    local lte0_score="$2"

    # v4.6.1 FIX: Skip if already on backup (prevent redundant failovers)
    [[ "$current_wan" == "primary" ]] \
        && [[ $(get_consecutive_failures "$PRIMARY_IFACE") -ge $FAILURE_THRESHOLD ]] \
        && [[ $eth0_score -lt $FAILOVER_THRESHOLD_DOWN ]] \
        && [[ $lte0_score -gt 70 ]] \
        && [[ $((lte0_score - eth0_score)) -gt 20 ]]
}

# Detect if severely degraded primary should force failover (v4.5.1)
# Triggers when: eth0 ≤30 AND 3+ consecutive failures (bypasses MIN_QUALITY_DELTA)
# Returns 0=yes (failover needed), 1=no
is_severely_degraded_failover_needed() {
    local eth0_score="$1"
    local lte0_score="$2"

    # Severity threshold: eth0 ≤30 is critically degraded
    local SEVERE_DEGRADATION_THRESHOLD=30

    # Conditions:
    # 0. Must be on primary (v4.6.1 FIX: prevent redundant failovers when already on backup)
    # 1. eth0 severely degraded (≤30)
    # 2. FAILURE_THRESHOLD reached (≥3 consecutive failures)
    # 3. Backup is at least minimally viable (>25 score)
    [[ "$current_wan" == "primary" ]] \
        && [[ $eth0_score -le $SEVERE_DEGRADATION_THRESHOLD ]] \
        && [[ $(get_consecutive_failures "$PRIMARY_IFACE") -ge $FAILURE_THRESHOLD ]] \
        && [[ $lte0_score -gt 25 ]]
}

# Read a Prometheus textfile metric for an interface.
# Args:  $1 = metric name (e.g. wan_dns_time_milliseconds)
#        $2 = interface (e.g. lte0)
# Echo:  integer value in ms, or empty if unavailable / stale / non-numeric.
# Staleness:  returns empty if file mtime older than WAN_QUALITY_PROM_MAX_AGE.
_get_prom_metric_ms() {
    local metric="$1"
    local interface="$2"
    # WAN_QUALITY_PROM_FILE override exists for bats tests — Production keeps the
    # node_exporter textfile-collector default. Ignored at runtime when unset.
    local prom_file="${WAN_QUALITY_PROM_FILE:-/var/lib/node_exporter/textfile_collector/wan_quality.prom}"
    local max_age="${WAN_QUALITY_PROM_MAX_AGE:-300}"

    # Unavailable → empty string (callers treat empty as "no fresh signal")
    [[ -f "$prom_file" ]] || { echo ""; return 0; }

    local mtime now age
    mtime=$(stat -c %Y "$prom_file" 2>/dev/null || echo 0)
    now=$(date +%s)
    age=$((now - mtime))
    if [[ $age -gt $max_age ]]; then
        echo ""
        return 0
    fi

    # awk substr arithmetic:
    #   RSTART points at `interface` (10 chars) + `="` (2 chars) = 12 total.
    #   We want to skip `interface="` which is 11 chars, so RSTART+11 lands
    #   on the first char of the value. RLENGTH covers `interface="lte0"`
    #   so RLENGTH-12 strips `interface="` (11) + closing `"` (1) = 12.
    #   Safe for single-label lines like `{interface="lte0"}` emitted by
    #   failover-metrics-collector.py.
    local value
    value=$(awk -v m="$metric" -v iface="$interface" '
        $0 ~ "^"m"\\{interface=" {
            match($0, /interface="[^"]+"/)
            ifn = substr($0, RSTART+11, RLENGTH-12)
            if (ifn == iface) { print int($2); exit }
        }' "$prom_file" 2>/dev/null)

    if [[ "$value" =~ ^[0-9]+$ ]]; then
        echo "$value"
    else
        echo ""
    fi
}

# Emergency failback when the backup is UP but end-to-end unusable
# (DNS time >> ping time). Bypasses MIN_BACKUP_TIME and MIN_STABLE_DURATION
# to restore service quickly. Has its own cooldown so it cannot be defeated
# by ANTI_FLAPPING_DELAY.
#
# Preconditions:
#   - current_wan == "backup"
#   - primary score >= EMERGENCY_FAILBACK_MIN_PRIMARY_SCORE (60)
#   - backup DNS time > EMERGENCY_FAILBACK_DNS_THRESHOLD_MS for
#     EMERGENCY_FAILBACK_DEGRADED_CHECKS consecutive *fresh* collector
#     readings (default 6; at the ~52 s collector cadence ≈ 310 s of evidence,
#     not 6 × the 15 s poll interval)
#   - at least EMERGENCY_FAILBACK_MIN_BACKUP_TIME on backup (default 1800 s
#     = 30min — avoids racing a legitimate failover that just happened)
#   - EMERGENCY_FAILBACK_COOLDOWN (default 3600 s = 60min) since the last
#     emergency failback
#
# Side effects:
#   - increments/resets global backup_degraded_streak
#
# Returns: 0 = yes, 1 = no.
is_emergency_failback_needed() {
    local eth0_score="$1"
    local lte0_score="$2"

    [[ "$current_wan" == "backup" ]] || { backup_degraded_streak=0; return 1; }

    local backup_dns_ms
    backup_dns_ms=$(_get_prom_metric_ms "wan_dns_time_milliseconds" "$BACKUP_IFACE")

    # No fresh metric → reset streak and bail out (fail-safe)
    if [[ -z "$backup_dns_ms" ]]; then
        backup_degraded_streak=0
        return 1
    fi

    if [[ $backup_dns_ms -gt $EMERGENCY_FAILBACK_DNS_THRESHOLD_MS ]]; then
        # Only count if the collector actually wrote since the last counted
        # sample. This check runs every CHECK_INTERVAL (15s) but wan_quality.prom
        # is rewritten roughly every 36-52s — without this guard the same reading
        # counted up to four times as "consecutive", and a single outlier could
        # reach the threshold on its own.
        local prom_file prom_mtime
        prom_file="${WAN_QUALITY_PROM_FILE:-/var/lib/node_exporter/textfile_collector/wan_quality.prom}"
        prom_mtime=$(stat -c %Y "$prom_file" 2>/dev/null || echo 0)

        if [[ "$prom_mtime" == "$backup_degraded_last_mtime" ]]; then
            log_debug "Backup end-to-end degraded, but reading unchanged (mtime=$prom_mtime) — streak stays at $backup_degraded_streak"
        else
            backup_degraded_last_mtime="$prom_mtime"
            backup_degraded_streak=$((backup_degraded_streak + 1))
            log_info "Backup end-to-end degraded: $BACKUP_IFACE DNS=${backup_dns_ms}ms > ${EMERGENCY_FAILBACK_DNS_THRESHOLD_MS}ms (streak=$backup_degraded_streak/$EMERGENCY_FAILBACK_DEGRADED_CHECKS fresh readings)"
        fi
    else
        if [[ $backup_degraded_streak -gt 0 ]]; then
            log_debug "Backup DNS recovered ($BACKUP_IFACE=${backup_dns_ms}ms) — resetting degraded streak from $backup_degraded_streak"
        fi
        backup_degraded_streak=0
        return 1
    fi

    # Streak not long enough yet
    [[ $backup_degraded_streak -ge $EMERGENCY_FAILBACK_DEGRADED_CHECKS ]] || return 1

    # Safety gate: primary must be healthy enough to take over
    if [[ $eth0_score -lt $EMERGENCY_FAILBACK_MIN_PRIMARY_SCORE ]]; then
        log_debug "Emergency failback blocked: primary too weak (${PRIMARY_IFACE}=$eth0_score < $EMERGENCY_FAILBACK_MIN_PRIMARY_SCORE)"
        return 1
    fi

    # Minimum time on backup (avoid racing the legitimate failover we just did).
    # RuntimeDirectory= (without RuntimeDirectoryPreserve) clears the state dir on
    # every service restart, taking this timestamp with it. Defaulting to 0 turned
    # time_on_backup into "seconds since the epoch", silently voiding the gate —
    # exactly when it is needed. Unknown start time now means: do not pass. The
    # emergency path is a last resort; regular failback still applies.
    local failover_to_backup_time=""
    if [[ -f "$LAST_FAILOVER_TO_BACKUP_FILE" ]]; then
        failover_to_backup_time=$(cat "$LAST_FAILOVER_TO_BACKUP_FILE" 2>/dev/null || echo "")
    fi
    if [[ ! "$failover_to_backup_time" =~ ^[0-9]+$ ]] || [[ "$failover_to_backup_time" -eq 0 ]]; then
        log_debug "Emergency failback blocked: backup-start timestamp unknown (state wiped by service restart?)"
        return 1
    fi
    local current_time time_on_backup
    current_time=$(date +%s)
    time_on_backup=$((current_time - failover_to_backup_time))
    if [[ $time_on_backup -lt $EMERGENCY_FAILBACK_MIN_BACKUP_TIME ]]; then
        log_debug "Emergency failback blocked: only ${time_on_backup}s on backup (need ${EMERGENCY_FAILBACK_MIN_BACKUP_TIME}s)"
        return 1
    fi

    # Dedicated cooldown (monotonic clock, NTP-safe)
    local mono_now time_since_last
    mono_now=$(get_monotonic_time)
    time_since_last=$((mono_now - last_emergency_failback_mono))
    if [[ $last_emergency_failback_mono -gt 0 ]] && [[ $time_since_last -lt $EMERGENCY_FAILBACK_COOLDOWN ]]; then
        log_debug "Emergency failback blocked: ${time_since_last}s since last (need ${EMERGENCY_FAILBACK_COOLDOWN}s)"
        return 1
    fi

    return 0
}

# Detect if failback is needed (returns 0=yes, 1=no)
# v4.1.5: Enhanced with perfect score override and capped hysteresis
is_failback_needed() {
    local eth0_score="$1"
    local lte0_score="$2"

    # Must be on backup and have stable recovery period
    if [[ "$current_wan" != "backup" ]] || [[ $(get_consecutive_recoveries "$PRIMARY_IFACE") -lt $RECOVERY_THRESHOLD ]]; then
        return 1
    fi

    # v4.3.0: Enforce minimum backup time (30 minutes on LTE after failover)
    local failover_to_backup_time=""
    if [[ -f "$LAST_FAILOVER_TO_BACKUP_FILE" ]]; then
        failover_to_backup_time=$(cat "$LAST_FAILOVER_TO_BACKUP_FILE" 2>/dev/null || echo "")
    fi
    if [[ ! "$failover_to_backup_time" =~ ^[0-9]+$ ]] || [[ "$failover_to_backup_time" -eq 0 ]]; then
        log_debug "Failback blocked: backup-start timestamp unknown (state wiped by service restart?)"
        return 1
    fi

    local current_time
    current_time=$(date +%s)
    local time_on_backup
    time_on_backup=$((current_time - failover_to_backup_time))

    if [[ $time_on_backup -lt $MIN_BACKUP_TIME ]]; then
        local remaining
        remaining=$((MIN_BACKUP_TIME - time_on_backup))
        local elapsed_min
        elapsed_min=$((time_on_backup / 60))
        local remaining_min
        remaining_min=$((remaining / 60))
        log_info "Failback suppressed by MIN_BACKUP_TIME: ${elapsed_min}min elapsed, ${remaining_min}min remaining ($((MIN_BACKUP_TIME / 60))min policy)"
        return 1
    fi

    # v4.7.0: Prolonged backup alert (rate-limited Mattermost warning)
    if [[ $time_on_backup -ge $PROLONGED_BACKUP_ALERT_TIME ]]; then
        local time_since_alert
        time_since_alert=$((current_time - last_prolonged_backup_alert))
        if [[ $time_since_alert -ge $PROLONGED_BACKUP_ALERT_INTERVAL ]]; then
            local elapsed_hours
            elapsed_hours=$((time_on_backup / 3600))
            local elapsed_remaining_min
            elapsed_remaining_min=$(( (time_on_backup % 3600) / 60 ))
            queue_notification PROLONGED_BACKUP \
                "WARNUNG: System seit ${elapsed_hours}h${elapsed_remaining_min}m auf LTE-Backup!
${PRIMARY_IFACE}: $eth0_score/100, ${BACKUP_IFACE}: $lte0_score/100
LTE-Datenvolumen wird verbraucht (50GB Limit).
Failback-Status: Warte auf Stability-Requirements." \
                "warning"
            last_prolonged_backup_alert="$current_time"
            log_info "Prolonged backup alert queued (${time_on_backup}s on backup)"
        fi
    fi

    # v4.3.1: Enforce continuous stability duration (prevents failback during transient recovery)
    local stable_duration=0
    if [[ $last_primary_recovery_time -gt 0 ]]; then
        stable_duration=$((current_time - last_primary_recovery_time))
    fi

    if [[ $stable_duration -lt $MIN_STABLE_DURATION ]]; then
        local remaining
        remaining=$((MIN_STABLE_DURATION - stable_duration))
        local elapsed_min
        elapsed_min=$((stable_duration / 60))
        local remaining_min
        remaining_min=$((remaining / 60))
        log_info "Failback suppressed by MIN_STABLE_DURATION: ${PRIMARY_IFACE} stable for ${elapsed_min}min, need ${remaining_min}min more ($((MIN_STABLE_DURATION / 60))min continuous stability required)"
        return 1
    fi

    log_info "Stability requirements met: ${time_on_backup}s on backup (>= ${MIN_BACKUP_TIME}s), ${stable_duration}s ${PRIMARY_IFACE} stable (>= ${MIN_STABLE_DURATION}s)"

    # v4.7.0: Prefer primary after stability requirements met
    # Rationale: After MIN_BACKUP_TIME on backup + MIN_STABLE_DURATION
    # continuous stability, primary at MIN_FAILBACK_SCORE+ is clearly
    # functional. LTE typically has a monthly data cap — prefer the primary
    # for cost reasons.
    #
    # Dead code removed: the perfect-score override and the hysteresis check
    # below this gate were unreachable since v4.7.0 — every score >=
    # MIN_FAILBACK_SCORE (60) returns here, and the hysteresis path required
    # >90 while only being reachable with <60. Behavior unchanged.
    local min_failback_score="${MIN_FAILBACK_SCORE:-60}"
    if [[ $eth0_score -ge $min_failback_score ]]; then
        log_info "PREFER PRIMARY: ${PRIMARY_IFACE}=${eth0_score} >= ${min_failback_score} after stability period (${time_on_backup}s on backup, ${stable_duration}s stable) — triggering failback"
        return 0
    fi

    log_debug "Failback not warranted: ${PRIMARY_IFACE}=$eth0_score < MIN_FAILBACK_SCORE=$min_failback_score despite stability"
    return 1
}

# Process instant failover request (called from main loop, not signal handler)
# v4.2.0 FIX: Cache invalidation for BOTH interfaces + improved edge-case logic
process_instant_failover_request() {
    # Get FRESH scores for BOTH interfaces
    local eth0_score
    eth0_score=$(calculate_interface_score "$PRIMARY_IFACE")
    local lte0_score
    lte0_score=$(calculate_interface_score "$BACKUP_IFACE")  # FIX: Use calculate_interface_score (fresh) instead of get_connection_score (cached)

    log_info "Processing instant failover request: ${PRIMARY_IFACE}=$eth0_score (fresh), ${BACKUP_IFACE}=$lte0_score (fresh)"

    # v4.1.7 FIX #2: Improved decision matrix with edge cases
    #
    # Decision Matrix:
    #   eth0≤25 AND lte0≤25 -> Both-Degraded (alert, no failover, maintain current)
    #   eth0≤50 AND lte0>eth0 -> Force failover (primary degraded, backup better)
    #   eth0≤50 AND lte0≤eth0 -> No failover (backup worse or equal)
    #   lte0>eth0 AND lte0>50 -> Standard failover (backup significantly better)

    # Edge Case 1: Both interfaces critically degraded - alert and maintain current
    if [[ $eth0_score -le $BOTH_DEGRADED_THRESHOLD ]] && [[ $lte0_score -le $BOTH_DEGRADED_THRESHOLD ]]; then
        log_warning "Both interfaces degraded during instant event (${PRIMARY_IFACE}=$eth0_score, ${BACKUP_IFACE}=$lte0_score) - maintaining current WAN"
        handle_both_interfaces_degraded "$eth0_score" "$lte0_score"
        return 0
    fi

    # Every branch below switches primary -> backup. If we are already on backup,
    # running the transaction again rewrites last_failover_to_backup and restarts
    # MIN_BACKUP_TIME from zero. Deliberately placed AFTER edge case 1 so the
    # both-degraded alert still fires while on backup.
    if [[ "$current_wan" != "primary" ]]; then
        log_info "Instant failover ignored: already running on backup (current_wan=$current_wan)"
        return 0
    fi

    # Edge Case 2: Primary critical (≤50) AND backup is BETTER (even marginally)
    if [[ $eth0_score -le 50 ]] && [[ $lte0_score -gt $eth0_score ]]; then
        log_warning "Critical primary failure (${PRIMARY_IFACE}=$eth0_score ≤50, ${BACKUP_IFACE}=$lte0_score > ${PRIMARY_IFACE}) - failover to backup"
        perform_failover "$PRIMARY_IFACE" "$BACKUP_IFACE" "instant_event"
    # Standard: Backup significantly better
    elif [[ $lte0_score -gt $eth0_score ]] && [[ $lte0_score -gt 50 ]]; then
        perform_failover "$PRIMARY_IFACE" "$BACKUP_IFACE" "instant_event"
    else
        log_warning "Instant failover ignored: backup not better (${PRIMARY_IFACE}=$eth0_score, ${BACKUP_IFACE}=$lte0_score)"
    fi
}

# Process a manual action request from the optional Web-UI.
#
# Reads ``MANUAL_ACTION_FILE`` (written atomically by failover-web), validates
# payload, enforces freshness (≤30 s) and idempotency (request_id), then
# dispatches to ``perform_failover`` with a ``manual_*`` reason that bypasses
# the score-based decision constraints but still respects MANUAL_ACTION_COOLDOWN.
#
# Wire format::
#
#   {"action":"failback|force_failover","request_id":"<uuid>","ts":<unix_seconds>}
#
# Always returns 0. Failure modes are logged-only and the file is removed
# regardless, so a malformed payload cannot pin the daemon.
process_manual_action_request() {
    [[ -f "$MANUAL_ACTION_FILE" ]] || return 0

    if ! command -v jq >/dev/null 2>&1; then
        log_error "process_manual_action_request: jq missing — install with 'apt install jq'"
        return 0
    fi

    local payload action request_id ts
    # Cap the file size so a runaway/malicious writer cannot stall the daemon.
    payload=$(head -c 4096 "$MANUAL_ACTION_FILE" 2>/dev/null) \
        || { rm -f "$MANUAL_ACTION_FILE"; return 0; }
    action=$(printf '%s' "$payload" | jq -r '.action // empty' 2>/dev/null)
    request_id=$(printf '%s' "$payload" | jq -r '.request_id // empty' 2>/dev/null)
    ts=$(printf '%s' "$payload" | jq -r '.ts // 0' 2>/dev/null)

    if [[ -z "$action" || -z "$request_id" ]]; then
        log_warning "Manual action payload invalid (missing action/request_id), discarding"
        rm -f "$MANUAL_ACTION_FILE"
        return 0
    fi

    # Freshness window — anything older than 30 s is suspicious (replay or stale tab).
    # Future timestamps (clock skew or attacker) are also rejected.
    local now
    now=$(date +%s)
    if (( now - ts > MANUAL_ACTION_MAX_AGE_SECONDS )); then
        log_warning "Manual action expired (age $((now - ts))s > ${MANUAL_ACTION_MAX_AGE_SECONDS}s), discarding $request_id"
        rm -f "$MANUAL_ACTION_FILE"
        return 0
    fi
    if (( ts > now + 60 )); then
        log_warning "Manual action ts in the future (ts=$ts now=$now), discarding $request_id"
        rm -f "$MANUAL_ACTION_FILE"
        return 0
    fi

    # Idempotency — protects against double-submit when the web app retries.
    if [[ -f "$MANUAL_ACTION_PROCESSED_IDS_FILE" ]] && \
       grep -qFx "$request_id" "$MANUAL_ACTION_PROCESSED_IDS_FILE" 2>/dev/null; then
        log_info "Manual action $request_id already processed, ignoring (idempotency)"
        rm -f "$MANUAL_ACTION_FILE"
        return 0
    fi

    local primary_score backup_score
    primary_score=$(calculate_interface_score "$PRIMARY_IFACE")
    backup_score=$(calculate_interface_score "$BACKUP_IFACE")

    case "$action" in
        failback)
            if [[ "$current_wan" != "backup" ]]; then
                log_warning "Manual failback requested ($request_id) but already on primary — no-op"
            else
                log_info "Processing manual failback ($request_id): $PRIMARY_IFACE=$primary_score $BACKUP_IFACE=$backup_score"
                perform_failover "$BACKUP_IFACE" "$PRIMARY_IFACE" "manual_failback" \
                    || log_warning "Manual failback failed: route switch unsuccessful"
            fi
            ;;
        force_failover)
            if [[ "$current_wan" != "primary" ]]; then
                log_warning "Manual force_failover requested ($request_id) but already on backup — no-op"
            else
                log_info "Processing manual force_failover ($request_id): $PRIMARY_IFACE=$primary_score $BACKUP_IFACE=$backup_score"
                perform_failover "$PRIMARY_IFACE" "$BACKUP_IFACE" "manual_failover_force" \
                    || log_warning "Manual force_failover failed: route switch unsuccessful"
            fi
            ;;
        *)
            log_warning "Unknown manual action '$action' (request $request_id), discarding"
            ;;
    esac

    # Mark request_id as processed (keep last MANUAL_ACTION_PROCESSED_IDS_MAX).
    mkdir -p "$(dirname "$MANUAL_ACTION_PROCESSED_IDS_FILE")" 2>/dev/null || true
    echo "$request_id" >> "$MANUAL_ACTION_PROCESSED_IDS_FILE"
    if [[ -f "$MANUAL_ACTION_PROCESSED_IDS_FILE" ]]; then
        tail -n "$MANUAL_ACTION_PROCESSED_IDS_MAX" "$MANUAL_ACTION_PROCESSED_IDS_FILE" \
            > "${MANUAL_ACTION_PROCESSED_IDS_FILE}.tmp" 2>/dev/null \
            && mv "${MANUAL_ACTION_PROCESSED_IDS_FILE}.tmp" "$MANUAL_ACTION_PROCESSED_IDS_FILE"
    fi
    rm -f "$MANUAL_ACTION_FILE"
    return 0
}

# Refresh interface scores (centralized, v4.1.1 #8)
refresh_interface_scores() {
    connection_scores[$PRIMARY_IFACE]=$(calculate_interface_score "$PRIMARY_IFACE")
    connection_scores[$BACKUP_IFACE]=$(calculate_interface_score "$BACKUP_IFACE")
    return 0
}

# Handle both interfaces down scenario (v4.1.1 #5)
handle_both_interfaces_down() {
    log_critical "BOTH INTERFACES DOWN (${PRIMARY_IFACE}=0, ${BACKUP_IFACE}=0) - entering degraded mode, maintaining current WAN"

    # Mark state
    both_interfaces_down=1

    # Reset counters to avoid stale state
    consecutive_failures[$PRIMARY_IFACE]=0
    consecutive_recoveries[$PRIMARY_IFACE]=0
    consecutive_failures[$BACKUP_IFACE]=0
    consecutive_recoveries[$BACKUP_IFACE]=0
    return 0
}

# v4.2.0 ARCHITECTURE REVIEW FIX #2: Handle both interfaces degraded with stabilization period
# Alerts once per situation (reminder at most every BOTH_DEGRADED_ALERT_COOLDOWN),
# maintains current WAN, saves timestamp for recovery delay
handle_both_interfaces_degraded() {
    local eth0_score="$1"
    local lte0_score="$2"

    log_critical "BOTH INTERFACES DEGRADED: ${PRIMARY_IFACE}=$eth0_score, ${BACKUP_IFACE}=$lte0_score (threshold=$BOTH_DEGRADED_THRESHOLD)"

    # Mark state
    both_interfaces_down=1

    # v4.2.0 FIX #2: Save degradation timestamp for stabilization period after recovery
    local current_time
    current_time=$(date +%s)
    save_state "last_both_degraded" "$current_time"

    local now_mono
    now_mono=$(get_monotonic_time)

    local opened=0
    if (( both_degraded_since == 0 )); then
        both_degraded_since="$current_time"
        opened=1
    fi
    both_degraded_last_seen="$current_time"
    both_degraded_last_seen_mono="$now_mono"

    local time_since_alert
    time_since_alert=$((now_mono - last_degraded_alert_mono))

    if (( opened == 1 )) || [[ $time_since_alert -ge $BOTH_DEGRADED_ALERT_COOLDOWN ]]; then
        local headline
        if (( opened == 1 )); then
            headline="FAILOVER ALERT: both WAN interfaces degraded"
        else
            headline="FAILOVER ALERT (reminder): both WAN interfaces degraded since $(_both_degraded_clock "$both_degraded_since")"
        fi
        # Queued via common.sh until the alerting plugin (if configured) delivers it
        queue_notification BOTH_DEGRADED \
            "$headline
${PRIMARY_IFACE}: $eth0_score/100
${BACKUP_IFACE}: $lte0_score/100
Staying on the current WAN ($current_wan).
Threshold: $BOTH_DEGRADED_THRESHOLD
Next reminder in $((BOTH_DEGRADED_ALERT_COOLDOWN / 60)) min at the earliest, all-clear after $((BOTH_DEGRADED_ALERT_COOLDOWN / 60)) min without a finding." \
            "critical"

        last_degraded_alert_mono="$now_mono"
        log_info "Alert queued for both-interfaces-degraded scenario"
    else
        log_debug "Both-degraded alert suppressed (cooldown: $((BOTH_DEGRADED_ALERT_COOLDOWN - time_since_alert))s remaining)"
    fi

    # v4.2.0 FIX #2: Reset counters to avoid stale state decisions
    # After recovery, stabilization period will block failovers anyway (see check_failover_conditions)
    consecutive_failures[$PRIMARY_IFACE]=0
    consecutive_recoveries[$PRIMARY_IFACE]=0
    consecutive_failures[$BACKUP_IFACE]=0
    consecutive_recoveries[$BACKUP_IFACE]=0
    return 0
}

# Closes the both-degraded situation only after a full BOTH_DEGRADED_ALERT_COOLDOWN
# without both scores at or below the threshold. The 300 s stabilization exit in
# check_failover_conditions() is no signal for that: with an oscillating score it
# ends again and again, and every all-clear would be followed by the next alert.
resolve_both_degraded_if_quiet() {
    [[ $both_degraded_since -gt 0 ]] || return 0

    local now_mono
    now_mono=$(get_monotonic_time)
    [[ $((now_mono - both_degraded_last_seen_mono)) -ge $BOTH_DEGRADED_ALERT_COOLDOWN ]] || return 0

    queue_notification RECOVERY_BOTH_DEGRADED \
        "FAILOVER: all clear, both WAN interfaces no longer degraded at the same time.
Situation from $(_both_degraded_clock "$both_degraded_since") to $(_both_degraded_clock "$both_degraded_last_seen"), no finding since.
Active WAN: $current_wan" \
        "info"
    log_info "Both-degraded situation resolved (since=$both_degraded_since, last_seen=$both_degraded_last_seen)"

    both_degraded_since=0
    both_degraded_last_seen=0
    both_degraded_last_seen_mono=0
    last_degraded_alert_mono=0
    return 0
}

# Wall-clock time for the both-degraded alert text: HH:MM for today, with the
# date for anything earlier, so a situation that crossed midnight reads right.
_both_degraded_clock() {
    local ts="$1"
    if [[ "$(date -d "@$ts" +%F)" == "$(date +%F)" ]]; then
        date -d "@$ts" +%H:%M
    else
        date -d "@$ts" '+%Y-%m-%d %H:%M'
    fi
}

# ============================================================================
# FAILOVER EXECUTION
# ============================================================================

# Perform failover from one interface to another
perform_failover() {
    local from_interface="$1"
    local to_interface="$2"
    local reason="${3:-score_based}"

    # Quota hard block is absolute. nftables drops everything leaving via the
    # backup anyway; switching the route there would be a guaranteed outage.
    # return 0 like the anti-flapping path: not an error, no retry loop, and
    # no caller changes state afterwards (that happens after safe_route_change).
    if [[ "$to_interface" == "$BACKUP_IFACE" ]] && _backup_quota_blocked; then
        log_warning "Failover to $BACKUP_IFACE blocked: quota hard block active (reason=$reason)"
        local _mono
        _mono=$(get_monotonic_time)
        if [[ $last_quota_block_notify_mono -eq 0 ]] || \
           [[ $((_mono - last_quota_block_notify_mono)) -ge $QUOTA_BLOCK_NOTIFY_INTERVAL ]]; then
            queue_notification FAILOVER_BLOCKED \
"FAILOVER BLOCKED — backup-link quota hard block active
Trigger: $reason
$PRIMARY_IFACE stays active even if it fails (QUOTA_HARD_BLOCK=true).
Status: nft list table inet ldwf_quota_block" \
                "warning" || true
            last_quota_block_notify_mono=$_mono
        fi
        return 0
    fi

    local current_time
    current_time=$(date +%s)
    local eth0_score
    eth0_score=$(get_connection_score "$PRIMARY_IFACE")
    local lte0_score
    lte0_score=$(get_connection_score "$BACKUP_IFACE")

    # v4.1.1 #4: Hybrid anti-flapping (60s for instant_event, 300s for score_based/failback)
    # v4.1.2 FIX #1: Failback ALWAYS enforces anti-flapping (prevent rapid oscillation)
    # v4.6.1 FIX M3: Using monotonic clock (NTP clock skew cannot bypass or freeze cooldowns)
    local mono_now
    mono_now=$(get_monotonic_time)
    # last_failover_mono=0 means "no failover since daemon start", NOT "failover at
    # uptime 0". get_monotonic_time() reads /proc/uptime, so the bare subtraction
    # evaluated uptime-0. On a long-running host that is harmlessly large; within
    # the first cooldown seconds after a REBOOT it suppressed every failback and
    # every manual action, logging a misleading "last failover was Ns ago" for a
    # failover that never happened. The guard in each branch below mirrors the one
    # already used for last_emergency_failback_mono.
    if [[ "$reason" == "manual_failback" || "$reason" == "manual_failover_force" ]]; then
        # Manual web triggers wait MANUAL_ACTION_COOLDOWN, not ANTI_FLAPPING_DELAY.
        # After a manual failback the primary failed again, the daemon switched
        # back to the backup without any cooldown, and the 600 s delay then
        # rejected every manual failback while the primary was healthy again.
        local time_since_last
        time_since_last=$((mono_now - last_failover_mono))
        if [[ $last_failover_mono -gt 0 ]] && [[ $time_since_last -lt $MANUAL_ACTION_COOLDOWN ]]; then
            local remaining
            remaining=$((MANUAL_ACTION_COOLDOWN - time_since_last))
            log_warning "${reason} suppressed by manual-action cooldown (${remaining}s remaining of ${MANUAL_ACTION_COOLDOWN}s, last failover was ${time_since_last}s ago)"
            return 0  # Cooldown is not an error - return success to prevent service crash
        fi
    elif [[ "$reason" == "failback" ]]; then
        # CRITICAL: automatic failback must ALWAYS respect the full cooldown
        # (recovery isn't an emergency).
        local time_since_last
        time_since_last=$((mono_now - last_failover_mono))
        if [[ $last_failover_mono -gt 0 ]] && [[ $time_since_last -lt $ANTI_FLAPPING_DELAY ]]; then
            local remaining
            remaining=$((ANTI_FLAPPING_DELAY - time_since_last))
            log_warning "Failback suppressed by anti-flapping (${remaining}s remaining of ${ANTI_FLAPPING_DELAY}s cooldown, last failover was ${time_since_last}s ago)"
            return 0  # Anti-flapping is not an error - return success to prevent service crash
        fi
    elif [[ "$reason" == "instant_event" ]]; then
        # Reduced cooldown for USR1 signals
        local time_since_last
        time_since_last=$((mono_now - last_failover_mono))
        if [[ $last_failover_mono -gt 0 ]] && [[ $time_since_last -lt $ANTI_FLAPPING_DELAY_INSTANT ]]; then
            local remaining
            remaining=$((ANTI_FLAPPING_DELAY_INSTANT - time_since_last))
            log_warning "Instant failover suppressed by anti-flapping (${remaining}s remaining of ${ANTI_FLAPPING_DELAY_INSTANT}s cooldown)"
            return 0  # Anti-flapping is not an error - return success to prevent service crash
        fi
    fi

    # v4.4.0: Score-based anti-flapping removed (redundant with 8 other protection layers)
    # - FAILURE_THRESHOLD=3 ensures 3 consecutive failures before failover
    # - MIN_BACKUP_TIME=60min prevents premature failback
    # - MIN_STABLE_DURATION=60min ensures DSL stability before failback
    # - Emergency (<15 score) was already exempt from cooldown
    #
    # Reasoning: 300s cooldown caused 5-minute protection gap after failover.
    # If DSL fails again immediately after failover, system should failover again
    # (after 3 consecutive failures), not wait 5 minutes with degraded service.
    #
    # Kept protections:
    # - Failback cooldown (300s) - prevents flapping back to DSL
    # - Instant-event cooldown (60s) - prevents signal-based flapping
    # - Both-down recovery stabilization (300s) - prevents oscillation after total outage
    #
    # No score-based cooldown check anymore - removed in v4.4.0

    # v4.2.0 ARCHITECTURE REVIEW FIX #6: Update timestamp AFTER route change (allow retry on failure)
    # v4.1.2 rationale (prevent USR1 race) was valid, but created worse problem: failed failover locks out retry
    # Trade-off: Accept theoretical USR1 race (rare) to allow retry on genuine route-change failure (critical)

    # Determine the failover Event-ID (Correlation-ID) BEFORE the route change.
    # instant_event adopts the pending_failover_id minted by nmcli-monitor; every
    # other reason mints fresh. safe_route_change / _create_failover_lockfile use
    # the same in-process variable → one failover == one ID across all services +
    # event DB. Best-effort, never fatal.
    if declare -F failover_event_id_adopt_pending >/dev/null 2>&1; then
        FAILOVER_EVENT_ID=$(failover_event_id_adopt_pending)
    fi

    # Execute route changes FIRST (via routing.sh module)
    if safe_route_change "$to_interface" "$from_interface"; then
        # SUCCESS: Now update timestamp (after successful route change)
        # shellcheck disable=SC2034 # state retained for debug dumps / future hooks
        last_failover_time="$current_time"
        last_failover_mono=$(get_monotonic_time)  # v4.6.1 FIX M3: Monotonic for anti-flapping
        # v4.6.1 FIX H4: Use atomic save_state instead of echo > file
        save_state "last_failover" "$current_time"

        # v4.6.0: Log FAILOVER only AFTER successful route change (reduce log noise)
        # Stamp FAILOVER_EVENT_ID into the file log (greppable across services).
        log_info_structured "FAILOVER: $from_interface → $to_interface | reason=$reason | scores=(${PRIMARY_IFACE}=$eth0_score, ${BACKUP_IFACE}=$lte0_score) | counters=(failures=$(get_consecutive_failures "$PRIMARY_IFACE"), recoveries=$(get_consecutive_recoveries "$PRIMARY_IFACE")) | delta=$((lte0_score - eth0_score))" \
            "FAILOVER_EVENT_ID=${FAILOVER_EVENT_ID:-unknown}" \
            "REASON=$reason" "FROM_INTERFACE=$from_interface" "TO_INTERFACE=$to_interface"

        # v4.3.0: Save timestamp when failing over TO backup (for MIN_BACKUP_TIME check)
        if [[ "$to_interface" == "$BACKUP_IFACE" ]]; then
            # v4.6.1 FIX H4: Use atomic save_state instead of echo > file
            save_state "last_failover_to_backup" "$current_time"
            log_info "Saved failover-to-backup timestamp: $current_time (MIN_BACKUP_TIME=$((MIN_BACKUP_TIME / 60))min check starts)"
        fi

        # Update current WAN state (for internal tracking)
        if [[ "$to_interface" == "$PRIMARY_IFACE" ]]; then
            current_wan="primary"
        else
            current_wan="backup"
        fi

        # The collector stores this as the event's reason. Written before
        # active_wan, whose change is what makes the collector look.
        save_state "last_failover_reason" "$reason"

        # Save active interface to state file (for failover-metrics-collector)
        save_state "active_wan" "$to_interface"

        # Canonical last_failover_id publish (regular path) — deliberately AFTER
        # save_state(active_wan), not in routing.sh:_create_failover_lockfile: the
        # collector only reads last_failover_id once it detects the active_wan
        # change, so the ID must become consistent exactly here (pivot
        # metric/event → logs). The nmcli emergency path publishes separately.
        if declare -F failover_event_id_publish >/dev/null 2>&1; then
            failover_event_id_publish
        fi

        log_notice "Failover completed: now using $to_interface"
        return 0
    else
        log_error_structured "Failover FAILED: route switch unsuccessful - timestamp NOT updated (retry possible)" \
            "FAILOVER_EVENT_ID=${FAILOVER_EVENT_ID:-unknown}" \
            "REASON=$reason" "FROM_INTERFACE=$from_interface" "TO_INTERFACE=$to_interface"
        # DON'T update last_failover_time on failure → next check can retry immediately if conditions still warrant failover
        return 1
    fi
}

# v4.5.0: Check for critical packet loss (bypasses score-based logic)
is_critical_packet_loss() {
    local interface="$1"
    local packet_loss

    # Input validation
    if [[ -z "$interface" ]]; then
        log_error "is_critical_packet_loss: interface parameter missing"
        return 1
    fi

    # Read packet loss from WAN metrics (uses network.sh function)
    packet_loss=$(get_interface_packet_loss "$interface")

    if [[ -z "$packet_loss" ]] || [[ "$packet_loss" == "N/A" ]]; then
        log_debug "No packet loss data available for $interface"
        return 1
    fi

    # Check if packet loss exceeds critical threshold (using awk for reliability)
    if awk "BEGIN { exit !($packet_loss > $CRITICAL_PACKET_LOSS) }"; then
        log_warning "CRITICAL: Packet loss on $interface is ${packet_loss}% (threshold: ${CRITICAL_PACKET_LOSS}%)"

        # Send Mattermost alert (with error handling)
        if ! send_notification \
            "🚨 CRITICAL Packet Loss!

Interface: $interface
Packet Loss: ${packet_loss}%
Threshold: ${CRITICAL_PACKET_LOSS}%

Checking backup interface for failover..." \
            "critical"; then
            log_warning "Failed to send critical packet loss alert via Mattermost"
        fi

        return 0  # True - critical!
    fi

    return 1  # False - OK
}

# Check if failover is needed (v4.1.1 #3: Decoupled orchestrator)
check_failover_conditions() {
    local eth0_score
    eth0_score=$(get_connection_score "$PRIMARY_IFACE")
    local lte0_score
    lte0_score=$(get_connection_score "$BACKUP_IFACE")

    resolve_both_degraded_if_quiet

    # On the backup while the quota hard block is active → back to the primary
    # at once. nftables drops the backup traffic, so every minute there is a
    # total outage; MIN_BACKUP_TIME and the stability windows protect nothing
    # here. Without this path is_failback_needed() would hold for up to an
    # hour, or indefinitely after a restart (backup start time unknown).
    if [[ "$current_wan" == "backup" ]] && _backup_quota_blocked; then
        local quota_primary_carrier
        quota_primary_carrier=$(cat "${SYS_CLASS_NET}/${PRIMARY_IFACE}/carrier" 2>/dev/null || echo "0")
        if [[ "$quota_primary_carrier" == "1" ]]; then
            log_warning "QUOTA-BLOCK FAILBACK: backup blocked, $PRIMARY_IFACE carrier=1 (score=$eth0_score) — switching back now"
            perform_failover "$BACKUP_IFACE" "$PRIMARY_IFACE" "quota_block_failback"
        else
            log_warning "Backup blocked by quota and $PRIMARY_IFACE has no carrier — no usable WAN path"
        fi
        return 0
    fi

    # Carrier-aware pre-check (Layer-1 authority, bypasses score logic).
    # If primary has no carrier (cable unplugged, modem powered off) and the
    # backup is at least physically up with score > 0 (not quota-blocked),
    # force an unconditional failover. Score heuristics are irrelevant when
    # primary is dead at Layer 1 — and an exact-threshold backup score
    # (e.g. 25 from an end-to-end DNS penalty) would otherwise be classified
    # as "backup not viable" by every score-based path. The quota hard block
    # is checked explicitly: score>0 alone let the 96 % tier (cap 10) through.
    if [[ "$current_wan" == "primary" ]]; then
        local primary_carrier backup_carrier
        primary_carrier=$(cat "${SYS_CLASS_NET}/${PRIMARY_IFACE}/carrier" 2>/dev/null || echo "1")
        backup_carrier=$(cat "${SYS_CLASS_NET}/${BACKUP_IFACE}/carrier" 2>/dev/null || echo "0")

        if [[ "$primary_carrier" == "0" ]] && [[ "$backup_carrier" == "1" ]] && [[ $lte0_score -gt 0 ]] \
            && ! _backup_quota_blocked; then
            log_warning "PRIMARY NO CARRIER: $PRIMARY_IFACE Layer-1 dead, $BACKUP_IFACE viable (carrier=1, score=$lte0_score) — forcing failover (bypass score logic)"
            queue_notification PRIMARY_NO_CARRIER \
"FAILOVER (carrier pre-check) — primary Layer-1 down
$PRIMARY_IFACE: carrier=0
$BACKUP_IFACE: carrier=1, score=$lte0_score
Score logic bypassed (anti-stall)" \
                "warning" || true
            perform_failover "$PRIMARY_IFACE" "$BACKUP_IFACE" "primary_no_carrier"
            return 0
        fi
    fi

    # v4.5.0: Critical packet loss check - bypasses score-based logic
    if [[ "$current_wan" == "primary" ]] && is_critical_packet_loss "$PRIMARY_IFACE"; then
        # Check if backup is viable (score > 50)
        if [[ $lte0_score -gt 50 ]]; then
            log_warning "CRITICAL PACKET LOSS on primary - forcing failover to backup (lte0_score=$lte0_score)"
            perform_failover "$PRIMARY_IFACE" "$BACKUP_IFACE" "critical_packet_loss"
            return 0
        else
            log_warning "CRITICAL PACKET LOSS on primary but backup not viable (lte0_score=$lte0_score)"
            # Continue to normal failover logic
        fi
    fi

    # v4.1.7: Both interfaces critically degraded (≤25) - alert, don't failover
    if [[ $eth0_score -le $BOTH_DEGRADED_THRESHOLD ]] && [[ $lte0_score -le $BOTH_DEGRADED_THRESHOLD ]]; then
        handle_both_interfaces_degraded "$eth0_score" "$lte0_score"
        return 0
    fi

    # Special case: Both interfaces down (v4.1.1 #5) - exact zero
    if [[ $eth0_score -eq 0 ]] && [[ $lte0_score -eq 0 ]]; then
        handle_both_interfaces_down
        return 0
    elif (( both_interfaces_down == 1 )); then
        # v4.2.0 ARCHITECTURE REVIEW FIX #2: Recovery from both-down state with stabilization period
        log_info "Recovering from both-down state: ${PRIMARY_IFACE}=$eth0_score, ${BACKUP_IFACE}=$lte0_score"

        # Check if stabilization period has elapsed
        local last_degraded
        last_degraded=$(load_state "last_both_degraded" "0")
        local current_time
        current_time=$(date +%s)
        local time_since
        time_since=$((current_time - last_degraded))

        if [[ $time_since -lt 300 ]]; then
            # Stabilization period: 5 minutes (300s) after both-degraded recovery
            # Prevents rapid failovers if interfaces are still unstable
            local remaining
            remaining=$((300 - time_since))
            log_info "Both-degraded recovery stabilization period active: ${time_since}s elapsed, ${remaining}s remaining (300s total)"
            return 0  # Block any failover decisions during stabilization
        fi

        # Stabilization period complete - clear state and allow re-evaluation
        both_interfaces_down=0
        log_info "Stabilization period complete - normal failover logic resumed"
        # Counters already reset in handle_both_interfaces_degraded(), continue to decision tree
    fi

    # Update counters first (no side effects)
    update_interface_counters "$eth0_score" "$lte0_score"

    # Decision tree (clear priority, v4.1.1 #3)
    # v4.1.2 FIX #2: Emergency bypass only applies to FAILOVER (primary→backup), NOT failback
    if is_emergency_failover_needed "$eth0_score" "$lte0_score"; then
        log_warning "EMERGENCY: ${PRIMARY_IFACE} score critical ($eth0_score < $EMERGENCY_THRESHOLD), ${BACKUP_IFACE} available ($lte0_score)"
        perform_failover "$PRIMARY_IFACE" "$BACKUP_IFACE" "emergency"
    # v4.5.1: Severely degraded primary (bypasses MIN_QUALITY_DELTA)
    elif is_severely_degraded_failover_needed "$eth0_score" "$lte0_score"; then
        log_warning "SEVERELY DEGRADED: ${PRIMARY_IFACE}=$eth0_score ≤30 with $(get_consecutive_failures "$PRIMARY_IFACE") failures - forcing failover (bypass MIN_QUALITY_DELTA)"
        perform_failover "$PRIMARY_IFACE" "$BACKUP_IFACE" "severely_degraded"
    elif is_standard_failover_needed "$eth0_score" "$lte0_score"; then
        log_info "Failover triggered: ${PRIMARY_IFACE}=$eth0_score, ${BACKUP_IFACE}=$lte0_score (delta >20, $(get_consecutive_failures "$PRIMARY_IFACE") consecutive failures)"
        perform_failover "$PRIMARY_IFACE" "$BACKUP_IFACE" "score_based"
    elif is_emergency_failback_needed "$eth0_score" "$lte0_score"; then
        # Backup is UP but end-to-end unusable.
        # Skip MIN_BACKUP_TIME/MIN_STABLE_DURATION — service is effectively
        # offline right now. Dedicated cooldown in is_emergency_failback_needed
        # protects against ping-pong. Use "failback" reason so perform_failover
        # still enforces ANTI_FLAPPING_DELAY as a second safety net.
        #
        # Pre-check ANTI_FLAPPING_DELAY explicitly: perform_failover returns 0
        # both on success AND on anti-flapping suppression, so without a pre-
        # check we would poison last_emergency_failback_mono on a blocked call
        # and burn the 15min cooldown without an actual route change.
        local _mono_now _time_since_last_fo
        _mono_now=$(get_monotonic_time)
        _time_since_last_fo=$((_mono_now - last_failover_mono))
        if [[ $_time_since_last_fo -lt $ANTI_FLAPPING_DELAY ]]; then
            log_warning "EMERGENCY FAILBACK deferred: ANTI_FLAPPING_DELAY active (${_time_since_last_fo}s of ${ANTI_FLAPPING_DELAY}s elapsed) — not updating cooldown state"
        else
            log_warning "EMERGENCY FAILBACK: $BACKUP_IFACE end-to-end degraded (DNS slow), ${PRIMARY_IFACE}=$eth0_score ready — triggering failback"
            queue_notification EMERGENCY_FAILBACK \
"EMERGENCY FAILBACK — $BACKUP_IFACE end-to-end degraded
${PRIMARY_IFACE}=$eth0_score  |  ${BACKUP_IFACE}=$lte0_score
DNS response on $BACKUP_IFACE exceeded ${EMERGENCY_FAILBACK_DNS_THRESHOLD_MS}ms for ${EMERGENCY_FAILBACK_DEGRADED_CHECKS} checks.
Stability requirements (MIN_BACKUP_TIME/MIN_STABLE_DURATION) bypassed." \
                "warning" || true
            if perform_failover "$BACKUP_IFACE" "$PRIMARY_IFACE" "failback"; then
                # Only reached if perform_failover path succeeded past its own
                # anti-flapping check. Since we pre-checked, the only path here
                # is a real route change success (or route-change failure that
                # returns non-zero, which this `if` correctly skips).
                last_emergency_failback_mono=$(get_monotonic_time)
                backup_degraded_streak=0
            fi
        fi
    elif is_failback_needed "$eth0_score" "$lte0_score"; then
        log_info "Failback triggered: ${PRIMARY_IFACE} recovered and stable (${PRIMARY_IFACE}=$eth0_score > ${BACKUP_IFACE}=$lte0_score+20, $(get_consecutive_recoveries "$PRIMARY_IFACE") consecutive successes)"
        # v4.1.2: Failback uses "failback" reason (NOT "emergency") to enforce anti-flapping
        perform_failover "$BACKUP_IFACE" "$PRIMARY_IFACE" "failback"
    else
        # v4.1.1 #7 + v4.1.3 FIX: Changed to log_info (was log_debug - invisible in production!)
        log_info "No failover: ${PRIMARY_IFACE}=$eth0_score ${BACKUP_IFACE}=$lte0_score | failures=$(get_consecutive_failures "$PRIMARY_IFACE")/$FAILURE_THRESHOLD | recoveries=$(get_consecutive_recoveries "$PRIMARY_IFACE")/$RECOVERY_THRESHOLD | current_wan=$current_wan"
    fi

    return 0
}

# ============================================================================
# METRICS EXPORT
# ============================================================================

# Export current metrics to JSON (for failover-metrics-collector.py)
export_current_metrics() {
    local primary_score="${connection_scores[$PRIMARY_IFACE]:-0}"
    local backup_score="${connection_scores[$BACKUP_IFACE]:-0}"

    export_metrics_json "$primary_score" "$backup_score"
    return 0
}

# ============================================================================
# STATE NORMALISATION
# ============================================================================

# Translate the contents of the active_wan state file into the vocabulary that
# current_wan and every decision function actually use ("primary"/"backup").
#
# Needed because the write and read sides speak different languages:
# perform_failover writes interface names (eth0/lte0), because route-guardian,
# routing.sh, the metrics collector and the shell aliases all expect exactly
# that. The restart path, however, loaded the value verbatim into current_wan,
# where every guard compares against "primary"/"backup" — a state that today is
# only hidden by the RuntimeDirectory wipe on restart. Set
# RuntimeDirectoryPreserve=restart and failback goes silently dead.
#
# Unknown contents are not guessed but decided against the kernel routing table,
# the same ground truth the init branch uses.
#
# NOTE: called via $(...) — every log line must go to stderr.
#
# Args:  $1 = raw file contents
# Echo:  "primary" or "backup"
normalize_active_wan_state() {
    local raw="${1:-}"

    case "$raw" in
        "$PRIMARY_IFACE"|primary) echo "primary"; return 0 ;;
        "$BACKUP_IFACE"|backup)   echo "backup";  return 0 ;;
    esac

    local actual_dev
    actual_dev=$(ip route get 8.8.8.8 2>/dev/null | grep -o "dev [^ ]*" | awk '{print $2}')
    if [[ "$actual_dev" == "${BACKUP_IFACE:-lte0}" ]]; then
        log_warning "active_wan unusable ('$raw') — resolved from routing: backup (via $actual_dev)" >&2
        echo "backup"
    else
        log_warning "active_wan unusable ('$raw') — resolved from routing: primary (via ${actual_dev:-unknown})" >&2
        echo "primary"
    fi
    return 0
}

# ============================================================================
# MONITORING LOOP
# ============================================================================

main() {
    # Console output on. Toolkit v2.x needs it to reach the journal (stdout);
    # v3.x logs to stderr and ignores it under systemd.
    export LOG_TO_STDOUT=true
    export LOG_FORMAT=standard

    log_info "Failover Monitor v${SCRIPT_VERSION} starting (modular architecture)"
    log_info "Primary: $PRIMARY_IFACE, Backup: $BACKUP_IFACE"
    log_info "Check interval: ${CHECK_INTERVAL}s, Metrics export: ${METRICS_EXPORT_INTERVAL}s"

    # Double-check logging works (emergency diagnostic)
    echo "[EMERGENCY] Failover Monitor v${SCRIPT_VERSION} started - stdout direct echo" >&2

    # Registriere Script für Änderungs-Erkennung (exit 0 bei Code-Änderung → systemd restart)
    script_watch_init "${BASH_SOURCE[0]}"

    # Write PID file for signal handling
    echo "$$" > "$PID_FILE"
    chmod 644 "$PID_FILE"  # Allow nmcli-failover-monitor to read for USR1 signal

    # Initialize state directory (defensive check for STATE_FILE). No chmod:
    # under systemd this is wan-state/, which the unit's ExecStartPre sets to
    # 02775 root:wan-state so the Web-UI can drop manual_action.json; a chmod
    # 755 here would take that group write permission away again.
    if [[ -n "${STATE_FILE:-}" ]]; then
        mkdir -p "$(dirname "$STATE_FILE")" 2>/dev/null || true
    else
        log_warning "STATE_FILE not defined, skipping state directory init"
    fi

    # Initialise active_wan state file if missing.
    # RuntimeDirectory= clears STATE_FILE on every service restart, so
    # detect the active WAN from the kernel routing table instead of defaulting
    # to "primary",
    # which would disrupt an in-flight failover (metric 500 reset to 50).
    if [[ ! -f "$STATE_FILE" ]]; then
        local actual_dev
        actual_dev=$(ip route get 8.8.8.8 2>/dev/null | grep -o "dev [^ ]*" | awk '{print $2}')
        if [[ "$actual_dev" == "${BACKUP_IFACE:-lte0}" ]]; then
            save_state "active_wan" "$BACKUP_IFACE"
            current_wan="backup"
            log_info "Initialized active_wan state: backup (detected from routing: traffic via $actual_dev)"
        else
            save_state "active_wan" "$PRIMARY_IFACE"
            current_wan="primary"
            log_info "Initialized active_wan state: primary (detected from routing: traffic via ${actual_dev:-unknown})"
        fi
    else
        # v4.6.1 FIX M7: Do NOT use local - must update GLOBAL current_wan variable
        # Previous: `local current_wan` shadowed the global (line 270), causing wrong state after restart
        current_wan=$(normalize_active_wan_state "$(load_state "active_wan" "primary")")
        log_info "Preserved active_wan state: $current_wan (from previous run)"
    fi

    # RuntimeDirectory= (no RuntimeDirectoryPreserve) wipes the state dir on every
    # service restart, including last_failover_to_backup. Readers defaulted to 0,
    # making time_on_backup "seconds since the epoch":
    #   - is_failback_needed: MIN_BACKUP_TIME silently void
    #   - prolonged-backup alert: fires at once, reporting ~496000h on backup
    #   - is_emergency_failback_needed: additionally hard-guarded above
    # The real backup start time is unknowable after a restart. The restart instant
    # is the conservative approximation: the window restarts instead of vanishing
    # (old behaviour) or pinning the system to backup forever. MIN_STABLE_DURATION
    # is unaffected — it has its own guard.
    if [[ "$current_wan" == "backup" ]] && [[ ! -f "$LAST_FAILOVER_TO_BACKUP_FILE" ]]; then
        save_state "last_failover_to_backup" "$(date +%s)"
        log_warning "last_failover_to_backup missing (state wiped by service restart) — set to now; MIN_BACKUP_TIME restarts"
    fi

    # Undelivered alerts. Below the unit's StateDirectory=, because the runtime
    # directory is wiped on every restart. FAILOVER_MONITOR_STATE_DIR: test hook
    init_alert_outbox "${FAILOVER_MONITOR_STATE_DIR:-/var/lib/linux-dual-wan-failover/failover-monitor}/alert-outbox"

    local iteration=0
    local next_run
    next_run=$(date +%s)  # v4.1.1 #11: Fixed-rate timing

    while true; do
        ((iteration++)) || true
        local loop_start
        loop_start=$(date +%s)

        # v4.1.1 #11: Calculate next run time BEFORE work (prevents drift)
        next_run=$((loop_start + CHECK_INTERVAL))

        # v4.2.0 FIX #4: Process pending instant_event flag (signal handler safety, logging in main loop)
        # v4.6.1 FIX H1: Re-check after processing - second USR1 during process_instant_failover_request() was lost
        if (( instant_event_pending == 1 )); then
            instant_event_pending=0
            log_info "USR1 signal received - processing instant failover check"  # Moved from signal handler (POSIX-compliance)
            process_instant_failover_request
            # Re-check: USR1 may have arrived during processing (15-30s window)
            if (( instant_event_pending == 1 )); then
                instant_event_pending=0
                log_info "Additional USR1 received during processing - re-checking"
                process_instant_failover_request
            fi
        fi

        # Process manual action request from the optional Web-UI (file-trigger).
        # Polled every loop iteration (~CHECK_INTERVAL, default 15 s). The web
        # app uses a 30 s freshness window so a one-loop delay is acceptable.
        # If failover-web is not deployed, MANUAL_ACTION_FILE never exists and
        # this is a cheap stat() per loop.
        process_manual_action_request

        # v4.1.1 #8: Centralized score refresh (prevents duplication)
        refresh_interface_scores

        local eth0_score
        eth0_score=$(get_connection_score "$PRIMARY_IFACE")
        local lte0_score
        lte0_score=$(get_connection_score "$BACKUP_IFACE")

        # v4.1.3 FIX: Changed to log_info (monitoring visibility in production)
        log_info "Check #$iteration: ${PRIMARY_IFACE}=$eth0_score, ${BACKUP_IFACE}=$lte0_score, wan=$current_wan"

        # Export metrics every METRICS_EXPORT_INTERVAL seconds
        local current_time
        current_time=$(date +%s)
        if [[ $((current_time - last_metrics_export)) -ge $METRICS_EXPORT_INTERVAL ]]; then
            if ! export_current_metrics; then
                log_warning "Metrics export failed (non-critical)"
            fi
            last_metrics_export="$current_time"
        fi

        # Check failover conditions
        check_failover_conditions

        # Send what the checks queued and repeat failed deliveries. In the
        # background, so an unreachable webhook does not delay the next check.
        flush_alert_outbox &

        # Performance-stats log removed: cache/event counters live inside
        # $(...) command-substitution subshells and were provably always zero.

        # Prüfe ob Script-Datei geändert wurde — exit 0 triggert systemd Restart mit neuer Version
        script_watch_check "$iteration"

        # v4.1.1 #11: Sleep until next_run (fixed-rate, no drift)
        local now
        now=$(date +%s)
        local sleep_time
        sleep_time=$((next_run - now))

        if [[ $sleep_time -gt 0 ]]; then
            # Background sleep + wait — bash runs traps only after the current
            # foreground command finishes, so a USR1 during `sleep 15` used to
            # wait up to 15s. `wait` returns immediately on any trapped signal
            # (>128) and the loop then processes instant_event_pending right
            # away. This is what makes the "instant" failover actually instant.
            sleep "$sleep_time" &
            wait $! || true
        else
            log_warning "Check duration exceeded interval (overrun: $((sleep_time * -1))s)"
            # Don't sleep, run immediately but log the overrun
        fi
    done
}

# ============================================================================
# LIBRARY MODE SUPPORT (for BATS testing)
# ============================================================================
# When FAILOVER_MONITOR_LIB_MODE=1, script returns after loading functions
# This allows unit tests to source functions without starting the monitor loop
if [[ "${FAILOVER_MONITOR_LIB_MODE:-0}" == "1" ]]; then
    return 0 2>/dev/null || true  # return works when sourced
fi

# Only run main if executed directly (not sourced)
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    main "$@"
    exit $?
fi

# If sourced without LIB_MODE, return cleanly (don't exit, would kill parent shell)
return 0 2>/dev/null || exit 0
