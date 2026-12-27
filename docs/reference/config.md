# Configuration reference

The complete list of variables understood by `failover-monitor`,
`nmcli-failover-monitor`, and `route-guardian` is in
[`config/failover.conf.example`](../../config/failover.conf.example), with
comments. That file is the source of truth — this page is a
high-level index.

## File format

The core services read `/etc/linux-dual-wan-failover/failover.conf` with
bash (`src/lib/config.sh`), then `failover-overrides.conf`, the file the
Web-UI writes. The quota-provider units also load the file through systemd's
`EnvironmentFile=`, which does not parse shell syntax. Write what both read
the same way:

- one literal value per line, `KEY=value`
- no `${...}` or other `$` expressions, no backticks, no `export`
- comments on their own line, never after the value: under `EnvironmentFile=`,
  `CHECK_INTERVAL=15  # seconds` sets the value `15  # seconds`

Arrays (`CHECK_IPS=(...)`) are read by the bash side only.
`tests/unit/test_config.bats` checks both example configs against these rules.

## Variables by section

| Section | Variables | Required |
|---------|-----------|----------|
| Interfaces | `PRIMARY_IFACE`, `BACKUP_IFACE`, `PRIMARY_NM_CONNECTION`, `BACKUP_NM_CONNECTION` | yes (no working defaults) |
| Optional interfaces | `LAN_INTERFACE`, `MGMT_INTERFACE` | no (empty = disabled) |
| Routing metrics | `PRIMARY_METRIC_NORMAL`, `PRIMARY_METRIC_DEMOTED`, `BACKUP_METRIC` | no (sane defaults) |
| Gateways | `PRIMARY_GATEWAY`, `BACKUP_GATEWAY` | no (auto-detected, see [Gateways](#gateways)) |
| Health checks | `CHECK_IPS`, `DNS_SERVERS`, `DNS_TEST_DOMAINS`, `DNS_TEST_METHOD` | no (sane defaults; `DNS_TEST_METHOD=doh` — leave it there, see note below) |
| WAN quality probe | `WAN_QUALITY_TARGET_MODE`, `WAN_QUALITY_PROBE_SAMPLES`, `WAN_QUALITY_PROM_MAX_AGE` | no (default: `internet`, 10 samples, 300 s) |
| Timing | `CHECK_INTERVAL`, `ROUTE_GUARDIAN_CHECK_INTERVAL` | no (sane defaults) |
| Hysteresis | `FAILOVER_THRESHOLD_DOWN`, `FAILURE_THRESHOLD`, `RECOVERY_THRESHOLD`, `EMERGENCY_THRESHOLD`, `CRITICAL_PACKET_LOSS` | no (sane defaults; how they interact is in [scoring.md](scoring.md#decision)) |
| Cooldowns | `ANTI_FLAPPING_DELAY`, `ANTI_FLAPPING_DELAY_INSTANT`, `MANUAL_ACTION_COOLDOWN`, `EMERGENCY_FAILBACK_COOLDOWN` | no (sane defaults: 600 s automatic failback, 60 s failover on a link event, 60 s manual Web-UI actions, 3600 s after an emergency failback) |
| Emergency failback | `EMERGENCY_FAILBACK_MIN_BACKUP_TIME`, `EMERGENCY_FAILBACK_DEGRADED_CHECKS`, `EMERGENCY_FAILBACK_DNS_THRESHOLD_MS`, `EMERGENCY_FAILBACK_MIN_PRIMARY_SCORE` | no — but read the note below before lowering any of them |
| Failback gating | `MIN_FAILBACK_SCORE`, `MIN_BACKUP_TIME`, `MIN_STABLE_DURATION`, `STABILITY_RESET_THRESHOLD` | no (sane defaults) |
| Latency / loss | `DSL_LATENCY_*`, `LTE_LATENCY_*`, `PACKET_LOSS_*` | no (sane defaults) |
| Alerting plugin | `ALERTING_BACKEND`, `ALERTING_PLUGIN_DIR`, `ALERTING_PLUGIN_PATH`, `ALERT_RATE_LIMIT_SECONDS` | no (default: `none`; route-guardian repeats an alert type at most every 300 s) |
| Both-degraded alert | `BOTH_DEGRADED_THRESHOLD`, `BOTH_DEGRADED_ALERT_COOLDOWN` | no (default: alert when both scores are at or below 25; one alert per situation, a reminder at most every 3600 s, an all-clear after 3600 s without a finding; a cooldown below 60 s falls back to 3600 s; see [How often failover-monitor alerts](../how-to/configure-mattermost.md#how-often-failover-monitor-alerts-when-both-links-are-degraded)) |
| Quota plugin | `QUOTA_PROVIDER`, `QUOTA_SNAPSHOT_PATH`, `QUOTA_SNAPSHOT_MAX_STALE_SEC`, `QUOTA_CAP_TIER_*` | no (default: `none`) |
| Quota hard block | `QUOTA_HARD_BLOCK`, `QUOTA_HARD_BLOCK_PCT`, `QUOTA_HARD_BLOCK_ALLOW`, `QUOTA_HARD_BLOCK_STATE_DIR`, `QUOTA_BLOCK_NOTIFY_INTERVAL` | no (default: off; needs a quota provider; "failover blocked" alert at most every 3600 s) |
| Hardware | `HARDWARE_TEMP_BACKEND` | no (default: `none`) |
| Directories | none: `LOG_DIR`, `STATE_DIR` and `RUNTIME_DIR` are fixed | not configurable. The readers have the paths built in; a line in the config is ignored with a journal warning (see the format note below) |
| Logging | `LOG_TO_FILE` | no (default: `true`; see note below) |
| Toolkit | `TOOLKIT_LIB` | no (auto-detected) |

## Top 10 variables to know

Most operators only ever touch these. Everything else has working defaults for the
"DSL primary, LTE backup" case.

| Variable | Default | Effect |
|---|---|---|
| `PRIMARY_IFACE` | **(required)** | Your primary WAN interface (e.g. `eth0`). No default — startup fails without it. |
| `BACKUP_IFACE` | **(required)** | Your backup WAN interface (e.g. `lte0`). No default — startup fails without it. |
| `PRIMARY_NM_CONNECTION` | **(required)** | NetworkManager connection name for the primary (`nmcli connection show`). |
| `BACKUP_NM_CONNECTION` | **(required)** | NetworkManager connection name for the backup. |
| `PRIMARY_METRIC_NORMAL` | `50` | Routing metric when primary is active. Lower = preferred. |
| `PRIMARY_METRIC_DEMOTED` | `500` | Routing metric during failover. Higher than `BACKUP_METRIC` so backup route wins. |
| `BACKUP_METRIC` | `200` | Routing metric for the backup interface. Always between normal and demoted. |
| `CHECK_INTERVAL` | `15` (s) | How often the orchestrator scores both interfaces. Shorter = faster detection; longer = more resilient to transients. |
| `FAILURE_THRESHOLD` | `5` | Consecutive bad-score rounds before a score-based failover. At 15 s intervals: 75 s of degradation before action. A dead primary [does not wait for it](scoring.md#primary-to-backup). |
| `RECOVERY_THRESHOLD` | `20` | Consecutive good-score rounds before the regular failback. At 15 s intervals: 5 minutes. `MIN_BACKUP_TIME` and `MIN_STABLE_DURATION` apply on top. |

For alerting and quota, set `ALERTING_BACKEND` and `QUOTA_PROVIDER` — see their
respective how-to guides.

## Note on `DNS_TEST_METHOD`

`doh` (the default since v0.1.1) runs the DNS probe as DNS-over-HTTPS through
`curl --interface`, which is a real `SO_BINDTODEVICE` binding. The `dig` setting
is a rollback path only: `dig -b` sets the *source address* but cannot force the
outgoing interface, so on a demoted primary the packets leave via the active
backup carrying the primary's source IP, the answer never comes back, and a
perfectly healthy primary reports a 999 ms timeout — which blocks failback. Do
not switch to `dig` to "fix" a DNS score.

## Note on `WAN_QUALITY_TARGET_MODE`

Leave this at `internet` unless you are debugging. The `gateway` setting exists
only as a rollback switch to the historical behaviour, where latency, loss and
jitter were measured against the interface's own gateway.

That measurement is misleading on purpose-built dual-WAN boxes: the gateway is
one LAN hop away, so it answers in about a millisecond with zero loss whatever
the uplink is doing. The backup interface is hit hardest — it looks healthy for
as long as it sits idle, and the true state only surfaces after a failover has
already happened. The gateway is still probed and exported separately as
`wan_gateway_latency_milliseconds` / `wan_gateway_reachable`, so nothing is lost
by measuring the real path.

Switching modes produces a step change in any historical Prometheus series for
`wan_latency_milliseconds`, `wan_packet_loss_percent` and
`wan_jitter_milliseconds`. Annotate the switchover in your dashboards.

## Gateways

Leave `PRIMARY_GATEWAY` and `BACKUP_GATEWAY` empty unless an interface has a
static gateway that none of the sources below reports. An empty value is looked
up per interface, in this order:

1. the interface's default route in the main routing table
2. NetworkManager's `IP4.GATEWAY` for the device
3. the `routers` option of the DHCP lease NetworkManager holds for the device

The third source matters for the backup: route-guardian keeps
`ipv4.never-default=yes` on the backup connection, and with that setting
NetworkManager reports no `IP4.GATEWAY` and installs no default route, although
the lease still names the router. route-guardian repeats the lookup on every
pass, so a new lease with another gateway is followed.

If no source knows a gateway, nothing guesses one: route-guardian, the
emergency path of `nmcli-failover-monitor` and the emergency recovery in the
orchestrator add no route for that interface and log why. Up to v0.14.0 they
fell back to the documentation addresses `192.0.2.1` and `192.0.2.10`.

## Note on the emergency-failback variables

`EMERGENCY_FAILBACK_*` controls the escape hatch for "the backup is up but
end-to-end unusable". It bypasses `MIN_BACKUP_TIME` and
`MIN_STABLE_DURATION`, which makes it the one group where loosening a
default changes behaviour the most.

Two things are easy to get wrong:

- **`EMERGENCY_FAILBACK_MIN_BACKUP_TIME` is the real trigger rate.** If the
  degradation signal is present continuously — which it is whenever the
  backup is genuinely narrow rather than broken — the escape hatch fires
  the moment this timer expires, every time. Set too low against a
  *flapping primary*, it stops being an escape hatch and becomes the normal
  failback path, returning traffic to a link that is still broken. Raise
  this before lowering `EMERGENCY_FAILBACK_DNS_THRESHOLD_MS`.
- **`EMERGENCY_FAILBACK_DEGRADED_CHECKS` counts readings, not rounds.** The
  orchestrator ticks once per `CHECK_INTERVAL`, but the DNS value it reads comes
  from `failover-metrics-collector`, which refreshes on its own and slower cycle.
  Until 0.8.0 the counter advanced on every round, so the same sample was counted
  repeatedly and a single outlier could reach the threshold on its own. It now
  advances only when `wan_quality.prom` has actually been rewritten — one tick is
  one independent measurement. Measure your collector's actual cadence to convert
  the value into wall-clock evidence:

  ```bash
  sqlite3 /var/lib/linux-dual-wan-failover/failover-metrics-collector/failover-events.db \
    "SELECT ROUND(AVG(d),1) FROM (SELECT (julianday(timestamp) -
     julianday(LAG(timestamp) OVER (ORDER BY id))) * 86400 AS d
     FROM wan_quality_metrics WHERE interface = 'lte0');"
  ```

  If that prints ~50, the default of 6 readings is ~300 s of evidence. The same
  number meant something entirely different before 0.8.0: back then it counted
  rounds, so 6 was under two real samples and the 0.6.0 workaround raised it to
  20 to compensate. Both defaults describe the same intent — roughly five minutes
  of independent measurements — one just says so honestly.

A slow backup is not a dead backup. Before lowering the DNS threshold,
check whether the uplink is merely saturated: DNS-over-HTTPS needs a TLS
handshake (~3 RTT of small upstream packets), so a narrow *uplink* inflates
DNS timing long before the link stops carrying traffic. Comparing DNS timing
under downlink-saturation versus uplink-saturation separates the two cases.

## Note on `LOG_TO_FILE`

The services log through [bash-production-toolkit](https://github.com/fidpa/bash-production-toolkit)
when it is installed. Since toolkit v3.0.0 the log lines go to stderr, which
systemd turns into journal entries with the right priority
(`journalctl -u route-guardian -p warning` works), and the service log files
under `LOG_DIR` are written only with `LOG_TO_FILE=true`. The project sets that
default in `src/lib/common.sh`, so the files exist as they did with toolkit
v2.x, which wrote them unconditionally.

Set `LOG_TO_FILE=false` to keep the journal only. The files then stop growing;
[`trace-failover.sh`](../how-to/trace-failover.md) still works, because it
reads the journal first. With toolkit v2.x the variable has no effect, and
without the toolkit there are no files either way: the fallback logger in
`common.sh` writes to stderr, so everything is in the journal.

`install.sh` installs `/etc/logrotate.d/linux-dual-wan-failover`
(`systemd/failover-services.logrotate`): weekly, at the latest at 50 MB, eight
compressed generations. Rotation by move is safe: the loggers open the file for
every line.

## Reading order for a new operator

1. Start with the **Interfaces** section — these are the only required
   variables.
2. **Routing metrics** if your existing setup already uses non-default
   metrics; otherwise skip.
3. **Plugins (alerting, quota)** if you want either.
4. **Hysteresis** only when you've seen real-world data and want to
   tune the failover behaviour. The defaults are good for the
   "DSL primary, LTE backup" case.

## Validation

The orchestrator validates required variables on startup and refuses
to run if `PRIMARY_IFACE` or `BACKUP_IFACE` are unset. Most other
validation is done lazily — typos in `CHECK_IPS` show up as DNS or ping
failures during scoring, not as configuration errors.

For a runtime check:

```bash
sudo systemctl restart failover-monitor.service
journalctl -u failover-monitor -n 50 | grep -E '(FATAL|ERROR|loaded)'
```
