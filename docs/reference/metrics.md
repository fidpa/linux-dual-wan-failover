# Prometheus metrics

`failover-metrics-collector` writes **three** Prometheus textfiles into the
node_exporter textfile directory `/var/lib/node_exporter/textfile_collector/`
(fixed path). It also maintains a SQLite event history for after-the-fact
analysis, under
`/var/lib/linux-dual-wan-failover/failover-metrics-collector/`.

The collector runs as the system user `linux-dual-wan-failover`, and its unit
opens the textfile directory for writing only if it exists when the unit
starts (`ReadWritePaths=-…`); under `ProtectSystem=strict` the collector
cannot create it itself. `install.sh` creates a missing directory as
`root:linux-dual-wan-failover` with mode `2775`, the same as:

```bash
sudo install -d -m 2775 -g linux-dual-wan-failover /var/lib/node_exporter/textfile_collector
```

An existing directory, for example node_exporter's own, keeps its owner and
mode. If the collector cannot write to it, `install.sh` prints a warning;
give the group `linux-dual-wan-failover` write access to it then. After the
directory appears, restart `failover-metrics-collector` so its unit picks it
up.

Without it the textfiles are missing; the orchestrator then scores without
the end-to-end penalty from `wan_quality.prom`, and the emergency failback,
which reads its DNS values from there, does not trigger. The collector logs
this once at startup (`Cannot write to /var/lib/node_exporter/textfile_collector`)
and skips the export until the directory is writable.

`wan_quality.prom` also needs `bc`: without it `test_wan_quality()` prints
an empty `overall_score`, the collector rejects the sample, and no file is
written. `install.sh` warns when `bc` or another runtime command is missing.

| File | Written by | Contents |
|------|-----------|----------|
| `wan_quality.prom` | `test_wan_quality()` in `src/lib/network.sh` | Per-interface link quality |
| `failover_duration.prom` | failover-event detection | How long failovers took |
| `dns_performance.prom` | `measure_dns_detailed()` | Per-resolver DNS behaviour |

## Textfile metrics

### Failover events (`failover_duration.prom`)

| Metric | Type | Labels | Description |
|--------|------|--------|-------------|
| `failover_actual_duration_milliseconds` | gauge | `event_type`, `from`, `to` | Duration of `safe_route_change()` in `src/lib/routing.sh`, from its start to the release of the route lock (route backup, metric swap and connectivity check). Written only when the route change went through failover-monitor and the collector saw it within 60 s; otherwise the metric is not written for that event and the database column `actual_failover_duration_ms` is `NULL`. If the value is above 5000 ms, the collector sends an alert through the configured alerting backend. |
| `failover_actual_duration_seconds` | gauge | `event_type`, `from`, `to` | Same value in whole seconds, rounded down (5999 ms is `5`). Not used for the alert. |
| `failover_inter_event_seconds` | gauge | `event_type` | Time between consecutive failover events — low values mean flapping. |
| `failover_last_duration_seconds` | gauge | (none) | Last failover duration of any type. Legacy, kept for existing dashboards. |

### DNS performance (`dns_performance.prom`)

| Metric | Type | Labels | Description |
|--------|------|--------|-------------|
| `dns_success_rate_percent` | gauge | `interface` | Share of successful DNS queries. |
| `dns_failures_total` | counter | `interface`, `type` | Failures split by `timeout` and `servfail`. |
| `dns_quality_score` | gauge | `interface` | DNS-specific 0–100 score. |
| `dns_resolver_time_milliseconds` | gauge | `interface`, `resolver`, `resolver_ip` | Resolution time per resolver: `google` (`8.8.8.8`) via `dns.google`, `cloudflare` (`1.1.1.1`) via `cloudflare-dns.com`, each measured only against its own DoH endpoint. |

### WAN quality (`wan_quality.prom`)

Written from `test_wan_quality()` in `src/lib/network.sh`.

| Metric | Type | Labels | Description |
|--------|------|--------|-------------|
| `wan_latency_milliseconds` | gauge | `interface`, `type` | Average RTT to the probe target. |
| `wan_packet_loss_percent` | gauge | `interface` | Packet loss to the probe target. |
| `wan_jitter_milliseconds` | gauge | `interface` | RTT standard deviation (`mdev`) to the probe target. |
| `wan_gateway_latency_milliseconds` | gauge | `interface` | RTT to the next LAN hop (the interface's gateway). |
| `wan_gateway_reachable` | gauge | `interface` | 1 if the gateway answers ICMP, 0 otherwise. |
| `wan_dns_time_milliseconds` | gauge | `interface` | DNS-over-HTTPS resolution time. 999 means timeout. |
| `wan_http_time_milliseconds` | gauge | `interface` | HTTP connectivity-check time. 999 means failure. |
| `wan_quality_score` | gauge | `interface` | Weighted 0–100 composite: latency 25 %, packet loss 25 %, DNS 20 %, jitter 15 %, HTTP 15 %. The gateway metrics are reported alongside but do **not** feed this score. |

**Probe target vs. gateway.** The first three metrics measure the *internet*
path — the first `CHECK_IPS` entry that answers. The gateway is measured
separately because the two answer different questions: a dead gateway means the
modem or router is gone, while a healthy gateway paired with bad path metrics
means the uplink itself is degraded.

This distinction matters most on the backup interface. Measuring latency against
the gateway means measuring a LAN cable — it reports roughly 1 ms and 0 % loss
regardless of the uplink's true state, so an idle backup link scores high right
up to the moment it is promoted to active WAN. Set
`WAN_QUALITY_TARGET_MODE=gateway` to restore the old behaviour; expect a step
change in historical series when switching either way.

## Recording rules and alerts

Suggested Prometheus alert rules (open a PR to add them under `examples/prometheus/`):

```yaml
groups:
- name: linux-dual-wan-failover
  rules:
  - alert: FailoverFlapping
    # Short gaps between consecutive failovers are the flapping signature.
    expr: failover_inter_event_seconds < 900
    for: 1m
    annotations:
      summary: "Failovers less than 15min apart — link is flapping"

  - alert: BothLinksDegraded
    expr: max(wan_quality_score) < 50
    for: 2m
    annotations:
      summary: "No WAN interface scores above 50"

  - alert: UplinkDegradedButGatewayFine
    # The case the gateway probe alone cannot see: LAN hop healthy, path bad.
    expr: wan_gateway_reachable == 1 and wan_dns_time_milliseconds > 800
    for: 5m
    annotations:
      summary: "{{ $labels.interface }}: gateway reachable but DNS above 800ms"

  - alert: WanQualityStale
    expr: time() - timestamp(wan_quality_score) > 300
    for: 5m
    annotations:
      summary: "wan_quality.prom has not been updated for 5min"
```

> These reference the metric names the collector actually emits. Until v0.7.0
> this section listed a `linux_dual_wan_failover_*` namespace that was never
> implemented — those rules could not have fired.

## SQLite event log

```bash
sqlite3 /var/lib/linux-dual-wan-failover/failover-metrics-collector/failover-events.db <<'SQL'
.headers on
.mode column
SELECT
    datetime(timestamp) AS at,
    event_type,
    from_interface,
    to_interface,
    primary_score_before,
    backup_score_before,
    reason,
    event_id
FROM failover_events
ORDER BY timestamp DESC
LIMIT 20;
SQL
```

`timestamp` is stored as a local datetime string (not a Unix epoch), so it is
read back directly. `event_id` is the failover Correlation-ID — see
[../how-to/trace-failover.md](../how-to/trace-failover.md).

`reason` is the reason failover-monitor switched for (`score_based`,
`critical_packet_loss`, `instant_event`, `failback`, `manual_failover_force`
and so on). It falls back to `Score change: primary=…, backup=…` when the
route change did not go through failover-monitor, or when the collector saw
it more than 60 s later. `actual_failover_duration_ms` is the duration of the
route change (see `failover_actual_duration_milliseconds` above) under the
same conditions, else `NULL`.

The schema is intentionally simple — one row per failover/failback,
one row per anomaly (lockfile stale, score-cap-applied, etc.).
