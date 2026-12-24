# How-to: configure Mattermost alerting

## Prerequisites

- A Mattermost server with an [incoming webhook](https://docs.mattermost.com/developer/webhooks-incoming.html)
  enabled.
- The webhook URL (looks like `https://your-mattermost/hooks/abc123...`).
- A channel where alerts should land (or trust the webhook's default
  channel).

## Set the webhook URL

The plugin reads `ALERT_MATTERMOST_WEBHOOK_URL` from the environment.
Best practice: store it in a separate, mode-0600 file so it doesn't end
up in `failover.conf` (which is mode 0644 because systemd reads it).

```bash
sudo tee /etc/linux-dual-wan-failover/mattermost.env >/dev/null <<'EOF'
ALERT_MATTERMOST_WEBHOOK_URL=https://your-mattermost/hooks/REPLACE-ME
ALERT_MATTERMOST_USERNAME=linux-dual-wan-failover
ALERT_MATTERMOST_ICON_EMOJI=:rotating_light:
EOF

sudo chmod 600 /etc/linux-dual-wan-failover/mattermost.env
sudo chown root:root /etc/linux-dual-wan-failover/mattermost.env
```

## Wire it into the services

Two services send alerts: `failover-monitor` (failovers, failbacks, both links
degraded) and
`route-guardian` (missing or duplicate routes, both WANs down). Add the env
file to both. The one without it only logs its alerts and warns once per start
(`Alerts are not delivered`):

```bash
sudo systemctl edit failover-monitor.service
sudo systemctl edit route-guardian.service
```

With `QUOTA_HARD_BLOCK=true`, do the same for `quota-hard-block.service`,
which reports when the block starts and ends.

In each, add:

```ini
[Service]
EnvironmentFile=-/etc/linux-dual-wan-failover/mattermost.env
```

Then in `/etc/linux-dual-wan-failover/failover.conf`:

```bash
ALERTING_BACKEND=mattermost
```

Restart and verify:

```bash
sudo systemctl daemon-reload
sudo systemctl restart failover-monitor.service
sudo systemctl restart route-guardian.service
```

## Test

Either trigger a real failover ([safe testing](safe-failover-testing.md)),
or send a test alert via the running orchestrator:

```bash
# Smoke test the plugin without a real failover:
sudo -u root bash -c '
  source /etc/linux-dual-wan-failover/failover.conf
  source /etc/linux-dual-wan-failover/mattermost.env
  source /usr/local/lib/linux-dual-wan-failover/lib/common.sh
  send_notification "Test alert from linux-dual-wan-failover" "info"
  echo "exit code: $?"
'
```

You should see the message in your Mattermost channel within a few
seconds, and `exit code: 0`. Code 1 means that Mattermost did not accept the
message, code 78 that the webhook URL or the plugin file is missing. Then:

- `curl -i $ALERT_MATTERMOST_WEBHOOK_URL -d 'payload={"text":"hi"}'`
  (raw test of the webhook, bypasses the plugin).
- `journalctl -u failover-monitor -u route-guardian | grep -E 'not delivered|delivered .* late'`
  shows failed and late deliveries of the services.

## When Mattermost cannot be reached

Alerts that a service raises only once, or only once per interval, wait in a
queue on disk until Mattermost accepts them. The service tries again after
60 seconds at the earliest. A late message names the time it is from, and a
recovery never arrives before its alert. Which alerts are not queued is listed
in the [plugin contract](../../plugins/alerting/README.md#retries).

## How often route-guardian alerts

`route-guardian` checks every 10 s, so a route that stays missing would alert
on every check. It sends an alert type at most once per
`ALERT_RATE_LIMIT_SECONDS` (default 300) and logs the repeats instead. When the
route is back, it sends one recovery message with the downtime, counted from
the first alert. Losing both default routes at once is reported as one
`BOTH_WANS_DOWN` alert at critical level. There is no grace period: the first
occurrence is alerted at once.

## How often failover-monitor alerts when both links are degraded

When both scores are at or below `BOTH_DEGRADED_THRESHOLD` (default 25),
`failover-monitor` stays on the current WAN and sends a critical alert. One
situation gets one alert, sent at once. While both links stay degraded, a
reminder follows at most once per `BOTH_DEGRADED_ALERT_COOLDOWN` (default
3600 s), with the time the situation began in the headline. Once a full
interval has passed without both scores at or below the threshold, one
all-clear message at info level closes the situation; the next degradation
alerts at once again.

A backup score that oscillates around the threshold while the primary is dead
does not restart the situation on every swing. The intervals run on the
monotonic clock, so an NTP step after boot neither closes nor stretches a
situation. A cooldown below 60 s or no whole number falls back to 3600 s with
a warning in the journal. The state lives in memory: after a restart of
`failover-monitor`, an ongoing situation is alerted again at once.
