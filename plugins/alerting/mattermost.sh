#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
#
# mattermost.sh — Mattermost incoming-webhook alerting plugin
#
# Required environment variables (set in failover.conf or systemd EnvironmentFile):
#
#   ALERT_MATTERMOST_WEBHOOK_URL  — full incoming-webhook URL
#                                   (https://your-mm/hooks/abc123...)
#
# Optional:
#   ALERT_MATTERMOST_CHANNEL      — override the channel set in the webhook
#   ALERT_MATTERMOST_USERNAME     — display name (default: linux-dual-wan-failover)
#   ALERT_MATTERMOST_ICON_EMOJI   — emoji code (default: :rotating_light:)
#   ALERT_MATTERMOST_TIMEOUT      — curl timeout in seconds (default: 5)
#
# Delivery is a direct `curl` POST. Rate limiting is the caller's job
# (route-guardian: ALERT_RATE_LIMIT_SECONDS per alert type).

ALERT_MATTERMOST_WEBHOOK_URL="${ALERT_MATTERMOST_WEBHOOK_URL:-}"
ALERT_MATTERMOST_USERNAME="${ALERT_MATTERMOST_USERNAME:-linux-dual-wan-failover}"
ALERT_MATTERMOST_ICON_EMOJI="${ALERT_MATTERMOST_ICON_EMOJI:-:rotating_light:}"
ALERT_MATTERMOST_TIMEOUT="${ALERT_MATTERMOST_TIMEOUT:-5}"
ALERT_MATTERMOST_CHANNEL="${ALERT_MATTERMOST_CHANNEL:-}"

_alert_mattermost_text_for_type() {
    case "$1" in
        CRIT_FAILOVER) echo ":rotating_light: **CRITICAL**" ;;
        WARN_FAILOVER) echo ":warning: **WARNING**" ;;
        *)             echo ":information_source: INFO" ;;
    esac
}

send_alert() {
    local alert_type="$1"
    local message="$2"

    if [[ -z "$ALERT_MATTERMOST_WEBHOOK_URL" ]]; then
        return 78  # not configured: the caller warns once and does not retry
    fi

    # Direct curl POST. We let Python build the JSON payload to
    # get correct escaping for backslashes, control characters, and
    # Unicode — Bash printf-with-`//"/\\\"` does NOT cover those.
    local prefix
    prefix="$(_alert_mattermost_text_for_type "$alert_type")"
    local payload
    if ! payload=$(
        ALERT_MM_USERNAME="$ALERT_MATTERMOST_USERNAME" \
        ALERT_MM_ICON="$ALERT_MATTERMOST_ICON_EMOJI" \
        ALERT_MM_CHANNEL="$ALERT_MATTERMOST_CHANNEL" \
        ALERT_MM_TEXT="${prefix} — ${message}" \
        python3 -c '
import json, os
payload = {
    "username": os.environ.get("ALERT_MM_USERNAME", "linux-dual-wan-failover"),
    "icon_emoji": os.environ.get("ALERT_MM_ICON", ":rotating_light:"),
    "text": os.environ.get("ALERT_MM_TEXT", ""),
}
ch = os.environ.get("ALERT_MM_CHANNEL", "")
if ch:
    payload["channel"] = ch
print(json.dumps(payload))
        ' 2>/dev/null
    ); then
        return 1  # python3 unavailable or failed: not delivered
    fi

    # Only a 2xx answer is a delivery. curl -f lets a redirect pass with exit
    # code 0, although nobody received the message.
    local http_code
    http_code=$(curl -fsS --max-time "$ALERT_MATTERMOST_TIMEOUT" \
        -o /dev/null -w '%{http_code}' \
        -H 'Content-Type: application/json' \
        -d "$payload" \
        "$ALERT_MATTERMOST_WEBHOOK_URL" 2>/dev/null) || return 1
    [[ "$http_code" == 2?? ]]
}
