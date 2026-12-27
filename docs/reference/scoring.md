# Scoring algorithm and switching rules

`failover-monitor` scores each interface from 0 to 100 and decides from those
scores, plus the link state, packet loss, DNS time and quota state, when to
switch routes. This document describes how the score is computed and lists
every rule for switching to the backup and back
([Decision](#decision)). The other documents refer to it.

## Inputs

For each interface (independently, every `CHECK_INTERVAL`):

| Test | Implementation | Default weight |
|------|----------------|----------------|
| Connectivity | `ping` against each `CHECK_IPS` target, bound to `<iface>` | 0–25 |
| DNS | DNS-over-HTTPS via `curl --interface <iface>` | 0 or 25 |
| Gateway | `ping` to the auto-detected gateway for `<iface>` | 0 or 25 |
| HTTP | `curl --interface <iface>` against a known-good HTTP target | 0 or 25 |

Connectivity is **proportional** — the score scales with how many `CHECK_IPS`
targets answered. The other three tests are **binary**: the first successful
probe earns the full 25 points; total failure earns 0. Sum: 0–100.

> **On the DNS row**: the test binds with `curl --interface`, which is a real
> `SO_BINDTODEVICE` binding. An earlier implementation used `dig -b`, which only
> sets the *source address* — packets still left via the active default route, so
> the backup interface reported "DNS OK" even when it was unusable. If you
> reimplement this test, keep the device binding.

> **On the Gateway row**: this probe is deliberately a reachability check, not a
> quality one. The gateway is one LAN hop away and answers in about a
> millisecond regardless of uplink health, so it can only tell you "the modem or
> router is gone". Link quality comes from the connectivity, DNS and HTTP rows —
> and, for the graphs, from `wan_quality.prom` (see
> [metrics.md](metrics.md)).

## Modifiers

The raw score is then modulated:

### LTE bonus (cellular only)

If the interface name matches `lte*` or `wwan*` and its raw score ≥ 70:

> Note: the bonus is applied per interface name, not per the configured
> `BACKUP_IFACE`. An interface named `lte0` receives the bonus regardless
> of whether it is configured as primary or backup.

```
score += 15
```

This compensates for cellular's higher latency floor (~30–50 ms vs.
DSL's ~10–20 ms) so a "good" cellular link doesn't lose to a "barely
acceptable" DSL purely on the latency component.

### E2E penalty

If `wan_quality.prom` reports DNS or HTTP times above the latency thresholds,
a penalty is subtracted. This reflects "the link is up but everything
on top of it is slow" cases that the binary tests miss.

That file is written by `failover-metrics-collector`, which ships with this
repo — it is not something you have to supply. If the service is not running,
the file goes stale and the penalty is skipped after
`WAN_QUALITY_PROM_MAX_AGE` seconds (fail-safe: no penalty rather than a
penalty based on old data).

### Backup-link quota cap

If the backup interface and the quota provider plugin reports `limit_pct`
above one of the thresholds:

```
limit_pct ≥ 100   → cap = QUOTA_CAP_TIER_100   (default 0)
limit_pct ≥ 96    → cap = QUOTA_CAP_TIER_96    (default 10)
limit_pct ≥ 90    → cap = QUOTA_CAP_TIER_90    (default 40)
otherwise         → no cap
```

If the snapshot is older than `QUOTA_SNAPSHOT_MAX_STALE_SEC`, the cap is
ignored.

With the hard block enabled (`QUOTA_HARD_BLOCK=true`) the cap is 0 whenever
the block's state file exists (regardless of snapshot age), and already at
`limit_pct ≥ QUOTA_HARD_BLOCK_PCT` as a second floor. The block itself acts
at packet level; see
[configure-quota-tracking.md](../how-to/configure-quota-tracking.md#hard-block-stop-all-backup-traffic-at-the-quota-opt-in).

### Final clamp

```
score = max(0, min(100, score))
```

## Decision

Every round (`CHECK_INTERVAL`, 15 s by default), once both interfaces have a
score, `check_failover_conditions()` in
[`src/services/failover-monitor.sh`](../../src/services/failover-monitor.sh)
applies the rules below. Numbers next to a variable name are its default;
numbers without one are fixed in the code. The reason is the word that appears
in the `FAILOVER:` log line and in the
[events database](metrics.md).

### Primary to backup

The rules are checked from top to bottom, and the first match switches.

| Reason | Primary | Backup | Takes effect |
|---|---|---|---|
| `primary_no_carrier` | no carrier (cable unplugged, modem off) | carrier, score above 0 | same round |
| `critical_packet_loss` | packet loss above `CRITICAL_PACKET_LOSS` (50 %) | score above 50 | same round |
| `emergency` | score below `EMERGENCY_THRESHOLD` (15) | score above 50 | same round |
| `severely_degraded` | score 30 or lower | score above 25 | after `FAILURE_THRESHOLD` (5) rounds |
| `score_based` | score below `FAILOVER_THRESHOLD_DOWN` (60) | score above 70 and more than 20 points above the primary | after `FAILURE_THRESHOLD` (5) rounds |

- **The five rounds** are consecutive rounds with the primary below
  `FAILOVER_THRESHOLD_DOWN`. The other conditions only have to hold in the
  round that decides.
- **A backup that is not good enough means no switch.** With the primary at 45
  and the backup at 60, traffic stays on the primary however long that lasts.
  A primary at 0 with a backup at 40 switches after five rounds, not after one.
- **Packet loss** comes from `wan_quality.prom`, which
  `failover-metrics-collector` refreshes on its own, slower cycle, so the rule
  acts in the first round after a new reading. If the file is missing or older
  than `WAN_QUALITY_PROM_MAX_AGE` (300 s), the orchestrator measures the loss
  itself.
- **No cooldown** applies to these five rules.

A dead line does not always score 0. If the modem still answers, the gateway
test alone is worth 25 points, which is above `EMERGENCY_THRESHOLD`. The switch
then comes from the packet loss rule or, failing that, after five rounds.

Two more triggers do not wait for the regular round:

| Reason | Condition | Cooldown |
|---|---|---|
| `instant_event` | `SIGUSR1` from `nmcli-failover-monitor`. Both interfaces are scored again. Switches if the backup scores higher than the primary and either the primary is at 50 or lower or the backup is above 50. | `ANTI_FLAPPING_DELAY_INSTANT` (60 s) since the last switch |
| `manual_failover_force` | Button in the Web-UI. The scores are logged but not evaluated. | `MANUAL_ACTION_COOLDOWN` (60 s) since the last switch |

### Backup to primary

| Reason | Conditions, all required |
|---|---|
| `quota_block_failback` | the [quota hard block](../how-to/configure-quota-tracking.md#hard-block-stop-all-backup-traffic-at-the-quota-opt-in) is active; the primary has carrier. The primary's score is ignored, and there is no waiting time or cooldown. |
| `failback` (emergency) | DNS time on the backup above `EMERGENCY_FAILBACK_DNS_THRESHOLD_MS` (800 ms) in `EMERGENCY_FAILBACK_DEGRADED_CHECKS` (6) fresh readings in a row; primary score at least `EMERGENCY_FAILBACK_MIN_PRIMARY_SCORE` (60); on the backup for `EMERGENCY_FAILBACK_MIN_BACKUP_TIME` (1800 s); `EMERGENCY_FAILBACK_COOLDOWN` (3600 s) since the last emergency failback; `ANTI_FLAPPING_DELAY` (600 s) since the last switch |
| `failback` (regular) | primary at `FAILOVER_THRESHOLD_DOWN` (60) or above for `RECOVERY_THRESHOLD` (20) rounds in a row; on the backup for `MIN_BACKUP_TIME` (3600 s); primary stable for `MIN_STABLE_DURATION` (900 s); primary score at least `MIN_FAILBACK_SCORE` (60) in the deciding round; `ANTI_FLAPPING_DELAY` (600 s) since the last switch |
| `manual_failback` | Button in the Web-UI; `MANUAL_ACTION_COOLDOWN` (60 s) since the last switch. The scores are logged but not evaluated. |

The backup's score plays no part in the regular failback: a primary that meets
the conditions is preferred even if the backup scores higher. The emergency
failback skips `RECOVERY_THRESHOLD`, `MIN_BACKUP_TIME` and
`MIN_STABLE_DURATION`. It logs `EMERGENCY FAILBACK` but is recorded with the
same reason as the regular one. A restart of `failover-monitor` while on the
backup starts `MIN_BACKUP_TIME` and `EMERGENCY_FAILBACK_MIN_BACKUP_TIME` again.

### When nothing switches

- **Both interfaces at `BOTH_DEGRADED_THRESHOLD` (25) or lower:** the
  orchestrator stays on the current WAN, sends an
  [alert](../how-to/configure-mattermost.md#how-often-failover-monitor-alerts-when-both-links-are-degraded)
  and resets the counters. For 300 s after the last such round, the
  `emergency`, `severely_degraded`, `score_based` and both `failback` rules
  stay suspended, and the counters start only after that. Missing carrier,
  critical packet loss, the quota hard block, an instant event and manual
  actions are not suspended. The carrier rule still applies while both scores
  are low, for example with a dead primary and a backup at 20.
- **Quota hard block active:** no rule, event or button switches to the backup.
- **The new route fails its check:** after changing the metrics, the
  orchestrator verifies that the kernel routes through the new interface and
  that a ping over it gets an answer. If not, it restores the old routes and
  tries again in the next round in which a rule matches.

## Why these defaults?

- **5 consecutive failures × 15 s = 75 s tolerance.** Short enough for a
  real outage to trigger failover; long enough to ride through DSL line-sync
  events at 03:00 (a real-world false-positive source).
- **20 consecutive successes × 15 s = 5 min stability.** Short enough to
  recover usefully after a transient; long enough not to flap.
- **MIN_BACKUP_TIME=3600 (1 h).** After a failover, you've already paid
  the connection-disruption cost; staying on the working backup for at
  least an hour avoids ping-pong with a borderline primary.
- **MIN_STABLE_DURATION=900 (15 min).** Primary must be stable for the
  full 15-minute window before the orchestrator considers failback.

## Where the numbers actually live

The default values above are documented in
[`config/failover.conf.example`](../../config/failover.conf.example), except
`CRITICAL_PACKET_LOSS` and `ANTI_FLAPPING_DELAY_INSTANT`. Their defaults are in
`failover-monitor.sh`, and a line in `failover.conf` overrides them.
The score is computed in
[`src/lib/performance.sh::test_interface_comprehensive()`](../../src/lib/performance.sh),
the switching rules are in
[`src/services/failover-monitor.sh::check_failover_conditions()`](../../src/services/failover-monitor.sh).
