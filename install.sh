#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# install.sh — install linux-dual-wan-failover from the repo into
# /usr/local/lib/linux-dual-wan-failover and /etc/linux-dual-wan-failover.
#
# Idempotent: re-running this script updates an existing install.
#
# Does NOT enable any services — see docs/tutorial/01-quickstart.md
# for the post-install steps.
#
# Usage::
#
#   sudo ./install.sh                 # core failover stack only
#   sudo ./install.sh --with-web-ui   # adds the optional Flask Web-UI
#                                       (creates failover-web user, venv,
#                                       sudoers, tmpfiles, systemd unit)
#   sudo ./install.sh --help          # show all options

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
PREFIX="${PREFIX:-/usr/local}"
LIB_DIR="${LIB_DIR:-${PREFIX}/lib/linux-dual-wan-failover}"
ETC_DIR="${ETC_DIR:-/etc/linux-dual-wan-failover}"
SYSTEMD_DIR="${SYSTEMD_DIR:-/etc/systemd/system}"
SUDOERS_DIR="${SUDOERS_DIR:-/etc/sudoers.d}"
TMPFILES_DIR="${TMPFILES_DIR:-/etc/tmpfiles.d}"
SBIN_DIR="${SBIN_DIR:-${PREFIX}/sbin}"

WITH_WEB_UI=0

usage() {
    cat <<'EOF'
install.sh [--with-web-ui] [--help]

Options:
  --with-web-ui   Install the optional Flask Web-UI alongside the failover
                  stack. Creates /usr/local/lib/.../web/venv, the failover-web
                  system user, sudoers + tmpfiles fragments, and the
                  failover-web.service systemd unit. Requires python3-venv.
  --help          Show this help.

Environment overrides (advanced):
  PREFIX, LIB_DIR, ETC_DIR, SYSTEMD_DIR, SUDOERS_DIR, TMPFILES_DIR, SBIN_DIR
EOF
}

while (( $# > 0 )); do
    case "$1" in
        --with-web-ui) WITH_WEB_UI=1 ;;
        --help|-h)     usage; exit 0 ;;
        *)             echo "unknown argument: $1" >&2; usage; exit 2 ;;
    esac
    shift
done

# The services do not stop when one of these is missing; the scores and the
# WAN-quality probe degrade instead (without bc the collector discards every
# sample). Warn, do not fail: the install itself does not need them.
RUNTIME_COMMANDS=(ip ping dig curl bc jq python3)

warn_missing_commands() {
    local cmd missing=()
    for cmd in "${RUNTIME_COMMANDS[@]}"; do
        command -v "$cmd" >/dev/null 2>&1 || missing+=("$cmd")
    done
    if (( ${#missing[@]} > 0 )); then
        echo "WARNING: not found: ${missing[*]}. Scoring and the WAN-quality probe need them, see the Requirements in README.md." >&2
    fi
}

require_root() {
    if [[ $EUID -ne 0 ]]; then
        echo "install.sh must be run as root (paths under /usr/local, /etc, /etc/systemd)" >&2
        exit 1
    fi
}

install_libs() {
    install -d -m 755 "${LIB_DIR}/lib" "${LIB_DIR}/services" "${LIB_DIR}/tools"
    install -m 644 "${REPO_ROOT}"/src/lib/*.sh "${LIB_DIR}/lib/"
    install -m 755 "${REPO_ROOT}"/src/services/*.sh "${LIB_DIR}/services/"
    install -m 755 "${REPO_ROOT}"/src/services/*.py "${LIB_DIR}/services/"
    # Operator tools (e.g. trace-failover.sh): runnable from ${LIB_DIR}/tools/.
    install -m 755 "${REPO_ROOT}"/src/tools/*.sh "${LIB_DIR}/tools/"
    # Single source of truth for the version; common.sh reads it from here
    # (one level above lib/, matching the installed layout). Without it the
    # daemon logs "v unknown" — harmless, but it makes journals useless for
    # answering "which version is actually running on this box?".
    install -m 644 "${REPO_ROOT}/VERSION" "${LIB_DIR}/VERSION"
}

install_alerting_plugins() {
    install -d -m 755 "${LIB_DIR}/plugins/alerting"
    install -m 644 "${REPO_ROOT}"/plugins/alerting/*.sh "${LIB_DIR}/plugins/alerting/"
}

install_quota_template() {
    install -d -m 755 "${LIB_DIR}/plugins/quota-providers/custom-template"
    install -m 755 \
        "${REPO_ROOT}/plugins/quota-providers/custom-template/collect-quota.sh" \
        "${LIB_DIR}/plugins/quota-providers/custom-template/"

    install -d -m 755 "${LIB_DIR}/plugins/quota-providers/_schema"
    install -m 644 \
        "${REPO_ROOT}/plugins/quota-providers/_schema/quota-snapshot.schema.json" \
        "${LIB_DIR}/plugins/quota-providers/_schema/"
}

install_systemd_units() {
    install -d -m 755 "${SYSTEMD_DIR}"
    install -m 644 "${REPO_ROOT}"/systemd/*.service "${SYSTEMD_DIR}/"
    install -m 644 "${REPO_ROOT}"/systemd/*.timer "${SYSTEMD_DIR}/"
    systemctl daemon-reload
}

# Rotation for the service logs under /var/log/linux-dual-wan-failover/.
# Without it they grow without bound (the toolkit does not rotate them).
install_logrotate() {
    if [[ -d /etc/logrotate.d ]]; then
        install -m 644 "${REPO_ROOT}/systemd/failover-services.logrotate" \
            /etc/logrotate.d/linux-dual-wan-failover
    else
        echo "WARNING: /etc/logrotate.d not found — install systemd/failover-services.logrotate manually or the service logs will grow unbounded." >&2
    fi
}

# Static system user for failover-metrics-collector. Not DynamicUser=yes: a
# random UID cannot enter the root-owned state directory, and systemd would
# put the database under /var/lib/private, out of the Web-UI's reach.
ensure_collector_user() {
    if ! id -u linux-dual-wan-failover >/dev/null 2>&1; then
        if ! getent group linux-dual-wan-failover >/dev/null; then
            groupadd --system linux-dual-wan-failover
        fi
        useradd --system --no-create-home --home-dir /nonexistent \
                --shell /usr/sbin/nologin --gid linux-dual-wan-failover \
                linux-dual-wan-failover
        echo "Created system user 'linux-dual-wan-failover' (metrics collector)."
    fi
}

install_config() {
    install -d -m 755 "${ETC_DIR}"
    if [[ ! -f "${ETC_DIR}/failover.conf" ]]; then
        install -m 644 "${REPO_ROOT}/config/failover.conf.example" "${ETC_DIR}/failover.conf"
        echo "Installed default config: ${ETC_DIR}/failover.conf"
        echo "  --> Edit it to set PRIMARY_IFACE, BACKUP_IFACE, *_NM_CONNECTION."
    else
        echo "Existing config preserved: ${ETC_DIR}/failover.conf"
        echo "  --> New options may be in ${ETC_DIR}/failover.conf.example.new"
        install -m 644 "${REPO_ROOT}/config/failover.conf.example" \
            "${ETC_DIR}/failover.conf.example.new"
    fi
    ensure_config_readable_by_collector
}

# The metrics collector runs as linux-dual-wan-failover (since v0.14.0) and
# reads failover.conf itself: interface names and the WAN-quality settings.
# A config it cannot read (an operator's root:root 0600, for instance) does not
# stop it; it silently measures the default interfaces instead. Open the file
# to the collector's group only, the other bits stay as they are. Secrets do
# not belong in this file (they go to the *.env files of the plugins).
ensure_config_readable_by_collector() {
    local conf="${ETC_DIR}/failover.conf"
    [[ -f "$conf" ]] || return 0
    if ! command -v runuser >/dev/null 2>&1; then
        echo "NOTE: runuser not found, cannot check that the metrics collector can read ${conf}."
        return 0
    fi
    if runuser -u linux-dual-wan-failover -- test -r "$conf" 2>/dev/null; then
        return 0
    fi
    local before
    before=$(stat -c '%U:%G %a' "$conf")
    if chgrp linux-dual-wan-failover "$conf" && chmod g+r "$conf"; then
        echo "Made ${conf} readable for the metrics collector: ${before} -> $(stat -c '%U:%G %a' "$conf")"
    else
        echo "WARNING: the metrics collector cannot read ${conf} (${before}); it will measure the default interfaces." >&2
    fi
}

# The metrics collector writes wan_quality.prom into the node_exporter textfile
# directory, and failover-monitor reads it for the end-to-end penalty and the
# emergency failback. The collector's unit cannot create the directory
# (ProtectSystem=strict), so it is created here when missing. An existing
# directory (node_exporter's own) keeps its owner and mode; if the collector
# cannot write to it, say so. The path is fixed: the collector and its unit
# (ReadWritePaths=) use the same one.
TEXTFILE_DIR=/var/lib/node_exporter/textfile_collector

ensure_textfile_dir() {
    if [[ ! -d "$TEXTFILE_DIR" ]]; then
        [[ -d "$(dirname "$TEXTFILE_DIR")" ]] || install -d -m 755 "$(dirname "$TEXTFILE_DIR")"
        install -d -m 2775 -o root -g linux-dual-wan-failover "$TEXTFILE_DIR"
        echo "Created ${TEXTFILE_DIR} for the metrics collector's Prometheus textfiles."
        return 0
    fi
    if ! command -v runuser >/dev/null 2>&1; then
        echo "NOTE: runuser not found, cannot check that the metrics collector can write to ${TEXTFILE_DIR}."
        return 0
    fi
    if ! runuser -u linux-dual-wan-failover -- test -w "$TEXTFILE_DIR" -a -x "$TEXTFILE_DIR" 2>/dev/null; then
        echo "WARNING: the metrics collector cannot write to ${TEXTFILE_DIR} ($(stat -c '%U:%G %a' "$TEXTFILE_DIR")); without wan_quality.prom failover-monitor scores without the end-to-end penalty and the emergency failback stays off. See docs/reference/metrics.md." >&2
    fi
}

# ---------------------------------------------------------------------------
# Optional Web-UI installation
# ---------------------------------------------------------------------------

ensure_wan_state_group() {
    if ! getent group wan-state >/dev/null; then
        groupadd --system wan-state
        echo "Created system group 'wan-state'."
    fi
}

ensure_failover_web_user() {
    if ! id -u failover-web >/dev/null 2>&1; then
        useradd --system --no-create-home --home-dir /var/lib/failover-web \
                --shell /usr/sbin/nologin --gid wan-state failover-web
        # Give the user its own primary group too, then re-add wan-state
        # as supplementary if useradd defaulted to wan-state — distro-dependent.
        if ! getent group failover-web >/dev/null; then
            groupadd --system failover-web
            usermod -g failover-web failover-web
        fi
        usermod -a -G wan-state failover-web
        echo "Created system user 'failover-web' (groups: failover-web,wan-state)."
    fi
}

install_web_app() {
    local web_lib="${LIB_DIR}/web"
    install -d -m 755 "${web_lib}"
    # The package import path is `web`: gunicorn runs with
    # --pythonpath .../web/src, so the files must land in .../web/src/web/.
    # `cp -r src/web DEST` copies *into* DEST only if DEST exists; on a fresh
    # install it would create DEST as a flat copy, and `import web` fails.
    # The copy overwrites but does not clean: files the operator adds there
    # (static/vendor/htmx.min.js) survive a re-install.
    install -d -m 755 "${web_lib}/src"
    cp -r "${REPO_ROOT}/src/web" "${web_lib}/src/"
    if [[ ! -d "${web_lib}/venv" ]]; then
        python3 -m venv "${web_lib}/venv"
    fi
    "${web_lib}/venv/bin/pip" install --quiet --upgrade pip
    "${web_lib}/venv/bin/pip" install --quiet -r "${REPO_ROOT}/src/web/requirements.txt"
    echo "Web-UI venv ready: ${web_lib}/venv"
}

install_web_helper() {
    install -d -m 755 "${SBIN_DIR}"
    install -m 0750 -o root -g root \
        "${REPO_ROOT}/src/web/install-failover-conf.sh" \
        "${SBIN_DIR}/install-failover-conf"
}

install_web_systemd() {
    install -m 644 "${REPO_ROOT}/systemd/failover-web.service" "${SYSTEMD_DIR}/"

    install -d -m 755 "${SUDOERS_DIR}"
    install -m 0440 -o root -g root \
        "${REPO_ROOT}/systemd/failover-web.sudoers" \
        "${SUDOERS_DIR}/failover-web"
    if ! visudo -cf "${SUDOERS_DIR}/failover-web" >/dev/null; then
        echo "FATAL: sudoers fragment failed visudo validation; aborting." >&2
        exit 1
    fi

    install -d -m 755 "${TMPFILES_DIR}"
    install -m 644 "${REPO_ROOT}/systemd/failover-web.tmpfiles" \
        "${TMPFILES_DIR}/failover-web.conf"
    systemd-tmpfiles --create "${TMPFILES_DIR}/failover-web.conf" 2>/dev/null || true

    # Log rotation: the app uses WatchedFileHandler (no in-process rotation —
    # not multiprocess-safe with 2 gunicorn workers); logrotate owns the policy.
    if [[ -d /etc/logrotate.d ]]; then
        install -m 644 "${REPO_ROOT}/systemd/failover-web.logrotate" \
            /etc/logrotate.d/failover-web
    else
        echo "WARNING: /etc/logrotate.d not found — install systemd/failover-web.logrotate manually or the web-ui logs will grow unbounded." >&2
    fi

    systemctl daemon-reload
}

install_web_ui() {
    if ! command -v python3 >/dev/null; then
        echo "FATAL: python3 not found; --with-web-ui requires Python 3.10+." >&2
        exit 1
    fi
    if ! python3 -c 'import venv' 2>/dev/null; then
        echo "FATAL: python3 lacks the 'venv' module (apt install python3-venv)." >&2
        exit 1
    fi
    ensure_wan_state_group
    ensure_failover_web_user
    install_web_app
    install_web_helper
    install_web_systemd
}

print_next_steps() {
    cat <<EOF

==================================================================
linux-dual-wan-failover installed.

Next steps:

  1. Edit the config:
       sudo \$EDITOR ${ETC_DIR}/failover.conf

  2. Enable and start the services:
       sudo systemctl enable --now \\
         failover-monitor.service \\
         nmcli-failover-monitor.service \\
         route-guardian.service \\
         failover-metrics-collector.service \\
         failover-monitor-health-check.timer

  3. Verify:
       systemctl is-active failover-monitor nmcli-failover-monitor route-guardian
       journalctl -u failover-monitor -f
EOF

    if (( WITH_WEB_UI == 1 )); then
        cat <<EOF

  4. Optional Web-UI (installed):
       sudo systemctl enable --now failover-web.service
       curl -s http://127.0.0.1:8091/health | jq .

     The service binds to 127.0.0.1 by design — terminate TLS and limit
     access via a reverse proxy. See systemd/failover-web.nginx.example
     and docs/how-to/configure-web-ui.md.
EOF
    else
        cat <<EOF

  4. Optional Web-UI (NOT installed):
       Re-run with --with-web-ui to add the Flask dashboard.
       Documentation: docs/how-to/configure-web-ui.md.
EOF
    fi

    cat <<EOF

  5. Optional quota hard block (needs a QUOTA_PROVIDER):
       set QUOTA_HARD_BLOCK=true in ${ETC_DIR}/failover.conf, then
       sudo systemctl enable --now quota-hard-block.timer
     To keep the block across reboots and ruleset reloads, add to
     /etc/nftables.conf:
       include "/var/lib/linux-dual-wan-failover-quota-block/*.nft"
     Documentation: docs/how-to/configure-quota-tracking.md.
EOF

    cat <<EOF

Quickstart guide: docs/tutorial/01-quickstart.md
==================================================================
EOF
}

main() {
    require_root
    echo "Installing linux-dual-wan-failover into ${LIB_DIR} ..."
    warn_missing_commands
    install_libs
    install_alerting_plugins
    install_quota_template
    ensure_collector_user
    ensure_textfile_dir
    install_systemd_units
    install_logrotate
    install_config
    if (( WITH_WEB_UI == 1 )); then
        echo "Installing optional Web-UI into ${LIB_DIR}/web ..."
        install_web_ui
    fi
    print_next_steps
}

main "$@"
