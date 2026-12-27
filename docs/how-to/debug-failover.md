# How-to: debug a failover (or a failover that didn't happen)

> To reconstruct **one specific** failover across all four services by its
> Correlation-ID, see [trace-failover.md](trace-failover.md).

## "It failed over and I don't know why"

```bash
# Show the orchestrator's recent decisions.
sudo journalctl -u failover-monitor --since '15 minutes ago' | grep -iE 'failover:|failback|emergency|critical|degraded|carrier|USR1'

# Look at the metrics database (after-the-fact).
sudo sqlite3 /var/lib/linux-dual-wan-failover/failover-metrics-collector/failover-events.db \
    'SELECT timestamp, event_type, primary_score_before, backup_score_before, reason FROM failover_events ORDER BY timestamp DESC LIMIT 20'
```

The most informative log lines:

| Pattern | Meaning |
|---------|---------|
| `FAILOVER: eth0 → lte0 \| reason=…` | The route was switched, in either direction. `reason` names the rule, see [scoring.md](../reference/scoring.md#decision). |
| `USR1 signal received - processing instant failover check` | nmcli-failover-monitor signalled a link event. |
| `PRIMARY NO CARRIER: eth0 Layer-1 dead` | Cable unplugged or modem off; switches in the same round. |
| `CRITICAL PACKET LOSS on primary - forcing failover to backup` | Packet loss above `CRITICAL_PACKET_LOSS` (50 %); switches in the same round. |
| `EMERGENCY: eth0 score critical (0 < 15), lte0 available (100)` | Score below `EMERGENCY_THRESHOLD`; switches in the same round. |
| `SEVERELY DEGRADED: eth0=25 ≤30 with 5 failures` | Score of 30 or lower after `FAILURE_THRESHOLD` rounds; a mediocre backup is enough. |
| `Failover triggered: eth0=50, lte0=100 (delta >20, 5 consecutive failures)` | Score-based failover. |
| `BOTH INTERFACES DEGRADED: eth0=0, lte0=25 (threshold=25)` | Both links are bad; the daemon stays on the current WAN. |
| `Failover to lte0 blocked: quota hard block active` | `QUOTA_HARD_BLOCK` is on and the quota is used up — intended, see [configure-quota-tracking.md](configure-quota-tracking.md#hard-block-stop-all-backup-traffic-at-the-quota-opt-in). |
| `QUOTA-BLOCK FAILBACK` | The daemon was on the backup when the block became active and switched back at once. |
| `EMERGENCY FAILBACK: lte0 end-to-end degraded (DNS slow)` | The backup was up but its DNS stayed slow, so the daemon went back early. |
| `Failback triggered: eth0 recovered and stable` | The primary passed all gates of the regular failback. |
| `Failback suppressed by …` | A gate or cooldown is still running; the line names it and the time left. |
| `No failover: eth0=… lte0=… \| failures=2/5` | No rule matched in this round. |

## "It should have failed over and didn't"

```bash
# Are all four services running?
systemctl is-active failover-monitor nmcli-failover-monitor route-guardian failover-metrics-collector

# What did nmcli-failover-monitor see?
sudo journalctl -u nmcli-failover-monitor -n 200

# Is the orchestrator's PID still reachable?
systemctl show -p MainPID failover-monitor
cat /run/failover-monitor.pid               # what nmcli-failover-monitor signals
ps -p "$(cat /run/failover-monitor.pid)" -o pid,cmd

# Is there a stale lockfile blocking route-guardian?
# (It lives at /run root, not in the per-service RuntimeDirectory tree.)
ls -la /run/failover-in-progress.lock
cat /run/failover-in-progress.lock          # PID_TIMESTAMP — also the Event-ID
# If the file exists and the PID inside is dead → stale; remove it:
sudo rm -f /run/failover-in-progress.lock

# The second lock is a real flock and needs no cleanup — the kernel drops it
# when the holder dies. Check who holds it instead of deleting it:
sudo fuser -v /run/failover-route.lock       # no output = nobody holds it
```

If `fuser` shows a holder that is not currently changing routes, that is a bug
worth reporting: every region that takes this lock is a handful of `ip route`
calls and must release it within milliseconds.

## Score doesn't reflect reality

```bash
# What does the orchestrator currently think?
cat /run/linux-dual-wan-failover/wan-state/connection_metrics

# What's it actually measuring?
sudo journalctl -u failover-monitor --since '2 minutes ago' | grep -E 'latency|loss|dns|gateway'

# Manual check (same probes the scoring uses):
ping -c 3 -I eth0 8.8.8.8
ping -c 3 -I lte0 8.8.8.8

# DNS: the scoring uses DNS-over-HTTPS bound to the *device*, not `dig -b`.
# `dig -b` only sets the source address — packets still leave via the active
# default route, so a dead backup would report "DNS OK". Reproduce it properly:
curl -sS --interface lte0 --max-time 3 --connect-timeout 2 \
    --resolve dns.google:443:8.8.8.8 \
    -H 'Accept: application/dns-json' \
    'https://dns.google/resolve?name=google.com&type=A' | jq '.Status, (.Answer|length)'
# Healthy: Status 0 and at least one answer. The scoring treats anything else
# as a failure (999 ms), including a captive portal returning HTTP 200.
```

## Link is up, but the interface gets no DHCP lease

The primary shows a link at 1 Gbit/s, yet it gets no lease and scores 0. Check
whether any frames arrive at all. The MAC counter counts without an IP address:

```bash
# rx_frames must rise; if it stands still, nothing arrives on layer 2
ethtool -S eth0 | grep -E ' rx_frames| rx_crc_errors'; sleep 20; ethtool -S eth0 | grep ' rx_frames'
```

The counter name depends on the driver; `ethtool -S eth0 | grep -i rx` lists
what yours offers. A counter that stands still means the device at the other
end of the cable passes nothing on: no DHCP, no ARP, no broadcasts. A cable
fault is unlikely on a gigabit link without CRC errors, because 1000BASE-T
trains all four pairs in both directions. Before you restart the router, plug
a laptop into the same cable: if it gets no lease either, the fault is on the
upstream device, and a different port there is the next thing to try. A
restart of the router ends every session and cannot fix a fault upstream.

## Routes look wrong

```bash
ip route show
# Good (steady-state, primary up):
#   default via <PRIMARY_GW> dev eth0 metric 50
#   default via <BACKUP_GW> dev lte0 metric 200
#
# Good (during failover to backup):
#   default via <PRIMARY_GW> dev eth0 metric 500   ← demoted
#   default via <BACKUP_GW> dev lte0 metric 200   ← winning
#
# Bad (route-guardian asleep):
#   default via <PRIMARY_GW> dev eth0 metric 50   ← should be 500!
#   default via <BACKUP_GW> dev lte0 metric 200
#   default via <PRIMARY_GW> dev eth0 metric 100  ← duplicate from NM!
```

If the route-guardian seems asleep:

```bash
sudo journalctl -u route-guardian -n 100
# Look for: "Failover in progress - skipping route checks"
# If you see that for many cycles → stale lockfile (see above).
```

## Quota cap behaving unexpectedly

```bash
# What does the orchestrator see?
cat /var/lib/linux-dual-wan-failover/quota-snapshot.json

# When was it last updated?
stat -c '%y' /var/lib/linux-dual-wan-failover/quota-snapshot.json

# If older than QUOTA_SNAPSHOT_MAX_STALE_SEC, the cap is ignored — that's
# the safety mechanism, not a bug. An active hard block is NOT ignored.

# Is the hard block active?
sudo nft list table inet ldwf_quota_block
journalctl -u quota-hard-block.service -n 20

# Force a refresh.
sudo systemctl start quota-provider-netgear-lm1200.service  # or your provider
```

## Total connectivity loss

If you have **zero default routes**, you've hit a worst-case bug.
Recovery first, debug after:

```bash
# Restore manually with your real gateway IPs:
sudo ip route add default via <PRIMARY_GW> dev eth0 metric 50
sudo ip route add default via <BACKUP_GW> dev lte0 metric 200
ping -c 3 8.8.8.8

# Then look at why:
sudo systemctl restart failover-monitor route-guardian
sudo journalctl -u failover-monitor -u route-guardian --since '5 minutes ago'
```

Open a bug report with the full output.

## IPv4 works but IPv6 does not

Failover moves IPv4 default routes only. IPv6 routing stays as the kernel
and NetworkManager set it, so after a failover IPv6 traffic may still
leave through the primary, or have no default route at all.

An IPv6 address alone does not establish IPv6 Internet connectivity.
A host may have unique-local or global-unicast addresses without an
IPv6 default route.

Inspect both WAN interfaces using the read-only diagnostic tool. Without
arguments it reads `PRIMARY_IFACE` and `BACKUP_IFACE` from
`/etc/linux-dual-wan-failover/failover.conf`:

```bash
bash /usr/local/lib/linux-dual-wan-failover/tools/diagnose-dual-stack.sh
```

To include bounded, interface-bound ICMP probes:

```bash
sudo bash /usr/local/lib/linux-dual-wan-failover/tools/diagnose-dual-stack.sh \
    --probe
```

To inspect other interfaces than the configured ones, pass both names,
primary first:

```bash
bash /usr/local/lib/linux-dual-wan-failover/tools/diagnose-dual-stack.sh \
    eth0 wlan0
```

The tool reports:

- IPv4 and IPv6 default routes in the main routing table.
- Unique-local and global-unicast IPv6 address candidates. A notice
  appears only for a global address without an IPv6 default route; an
  interface with unique-local addresses only is not expected to have one.
- NetworkManager's IPv6 never-default policy, when available.
- Effective route selection for representative IPv4 and IPv6 destinations.
- Whether the quota hard block is active. While it is, nftables drops
  everything leaving `BACKUP_IFACE` except `QUOTA_HARD_BLOCK_ALLOW`, and
  the tool skips the backup probes instead of reporting them unreachable.
- Optional independent ICMP connectivity checks.

A global-unicast address does not guarantee Internet connectivity.
Likewise, an unsuccessful ICMP probe may reflect filtering rather than
an outage.

Different IPv4 and IPv6 outgoing interfaces may be intentional, but
operators should check whether this matches their intended WAN policy.

The tool does not modify routes, NetworkManager profiles, failover
scores or service state. It does not implement IPv6 failover.

Route lookups are snapshots for the selected destinations, not an
exhaustive audit of all policy-routing rules or application traffic.

Review and sanitise diagnostic output before posting it publicly.
