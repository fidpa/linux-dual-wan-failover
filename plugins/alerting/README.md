# Alerting plugins

Selectable backends for the alerts of the services. Set `ALERTING_BACKEND` in
`failover.conf` to choose one.

`src/lib/common.sh` loads the plugin only while no `send_alert` function
exists, then calls `send_alert`. Code that sources `common.sh` must therefore
never define a `send_alert` of its own: up to v0.11.0 `route-guardian.sh` did,
the plugin was never loaded, and every alert looped back into the guardian.

## Built-in plugins

| Backend | File | Purpose |
|---------|------|---------|
| `none` (default) | (no file — early return in core) | Silent. The orchestrator only logs. |
| `mattermost` | [`mattermost.sh`](mattermost.sh) | POST to a Mattermost incoming-webhook URL. |
| `webhook` | [`webhook.sh`](webhook.sh) | Generic JSON POST to any URL. |

## Plugin contract

A plugin is a single Bash file sourced lazily by `common.sh` for the first
alert. It must define one function:

```bash
# Send an alert and report whether it was delivered.
#
# Args:
#   $1  alert_type  — one of INFO_FAILOVER, WARN_FAILOVER, CRIT_FAILOVER
#   $2  message     — human-readable message
send_alert() {
    local alert_type="$1"
    local message="$2"
    # ... do the thing ...
}
```

The return code decides what happens to the alert:

| Return code | Meaning | What the services do |
|---|---|---|
| `0` | The receiver accepted the alert. | Done. |
| `78` | The plugin is not configured, for example without a URL. | One journal warning per service start, no retry. |
| anything else | Not delivered. | Queued alerts are sent again, see below. |

Give every network call a time limit (`curl --max-time`). `route-guardian`
and `failover-monitor` send queued alerts in the background, but a few alerts
of `failover-monitor` are sent directly and hold up its loop meanwhile.

Check the answer, not only curl's exit code: with `-f`, curl exits 0 on a
redirect it does not follow, although nobody received the message.

**Plugins written for v0.17.2 or older keep working.** The contract used to
ask for `return 0` after a failure, too. Such a plugin counts as "delivered"
every time, so its failed alerts are still lost. Return the real result to get
the retries.

### Retries

An alert that a service raises only once, or only once per interval, is stored
before the first attempt and stays queued until the plugin returns `0`:

- A failed attempt is repeated after 60 seconds at the earliest, in the next
  cycle of the service (`quota-hard-block`: at the next run of its timer). The
  queue survives a restart of the service and a reboot.
- An alert delivered a minute or more after it was raised ends with
  `Delayed delivery, this message is from <time>.`
- The queue holds one alert per type. While one waits, later ones of the same
  type are only logged.
- A recovery message goes out only after the alert it belongs to.
- After a crash during an attempt the alert can arrive twice.

Not queued, one attempt each: the critical packet loss alert (raised again in
every check while the loss lasts), the emergency route recovery, the SLA alert
of the metrics collector and the alerts of the Web-UI. A failure is logged as
a warning.

### Configuration variables

The plugin reads its own config from environment variables. Convention is
to prefix them with `ALERT_<BACKEND>_` (e.g. `ALERT_MATTERMOST_WEBHOOK_URL`,
`ALERT_WEBHOOK_URL`). Document them in your plugin's header comment.

### Selection mechanism

`failover.conf` sets:

```bash
ALERTING_BACKEND=mattermost
ALERTING_PLUGIN_DIR=/usr/local/lib/linux-dual-wan-failover/plugins/alerting
# Optional: full path override for custom plugins outside ALERTING_PLUGIN_DIR.
ALERTING_PLUGIN_PATH=
```

`common.sh` resolves the plugin file in this order:

1. `${ALERTING_PLUGIN_PATH}` if set (custom plugins).
2. `${ALERTING_PLUGIN_DIR}/${ALERTING_BACKEND}.sh`.
3. `<repo>/plugins/alerting/${ALERTING_BACKEND}.sh` (dev / tests).

If no file resolves, alerts are only logged. The journal says so once per
service start (`Alerts are not delivered: plugin file not found`).

## Writing a custom plugin

```bash
# /etc/linux-dual-wan-failover/plugins/alerting/my-pager.sh
ALERT_PAGER_URL="${ALERT_PAGER_URL:-}"

send_alert() {
    local alert_type="$1"
    local message="$2"
    [[ -n "$ALERT_PAGER_URL" ]] || return 78

    local payload http_code
    payload=$(jq -n --arg type "$alert_type" --arg text "$message" \
        '{type: $type, text: $text}') || return 1
    http_code=$(curl -fsS --max-time 5 -o /dev/null -w '%{http_code}' \
        -H 'Content-Type: application/json' \
        -d "$payload" "$ALERT_PAGER_URL" 2>/dev/null) || return 1
    [[ "$http_code" == 2?? ]]
}
```

Do not use `${ALERT_PAGER_URL:?...}` at the top of the file, as this example
did until v0.17.2: with the variable missing, it ends the shell that loads the
plugin, and in `failover-monitor` that can be the service itself.

Then in `failover.conf`:
```bash
ALERTING_BACKEND=my-pager
ALERTING_PLUGIN_PATH=/etc/linux-dual-wan-failover/plugins/alerting/my-pager.sh
```
