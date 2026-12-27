# Why event-driven (not just polling)

A polling-only failover stack is correct, simple, and slow. This stack uses
polling **plus** event detection because the cost of slow failover is sometimes
worse than the cost of more code.

## Polling alone

How long polling takes depends on how clear the finding is. A primary that is
degraded but still carries traffic has to stay bad for five rounds:

```
T+0.0s   primary degrades, backup stays healthy
T+15.0s  next scoring round: primary score = 50
T+15.0s  consecutive_failures = 1 (need 5)
T+30.0s  consecutive_failures = 2
T+45.0s  consecutive_failures = 3
T+60.0s  consecutive_failures = 4
T+75.0s  consecutive_failures = 5 → trigger failover
T+76.0s  default route now via lte0
```

**Total: ~76 seconds** before the route switches. For a video call or an
SSH session, that's an end-of-call event, not a glitch.

A dead primary does not wait that long. No carrier, or a score below
`EMERGENCY_THRESHOLD` (15), switches in the first round that sees it, and
packet loss above 50 % in the first round after the metrics collector has
measured it, provided the backup is usable. The exact conditions are in
[scoring.md](../reference/scoring.md#decision). What remains is the wait for
that round: up to `CHECK_INTERVAL` (15 s) plus the time the round itself takes.

You could shorten the loop and tighten the threshold, but you'd start
chasing every transient: line-sync glitches at 03:00, brief packet-loss
spikes during BGP reconvergence, your modem deciding to reboot for a
firmware check. The threshold-of-5 exists for a reason.

## Adding event detection

NetworkManager reports state changes of an interface as they happen. The
event-driven monitor turns such an event into a `SIGUSR1` to the orchestrator,
which then does not wait for its next round or for the failure counter:

1. NetworkManager reports `eth0: disconnected`.
2. `nmcli-failover-monitor` polls the link every 500 ms for up to five seconds.
   If the link is down, it writes a correlation ID to `pending_failover_id` and
   sends `SIGUSR1`. If the link is still up after five seconds, it drops the
   event.
3. The orchestrator wakes from its pause between rounds, or finishes the round
   it is in, and scores both interfaces again.
4. It switches if the backup is the better link, under the conditions of
   `instant_event` in [scoring.md](../reference/scoring.md#primary-to-backup).

The fast path saves the waiting time, not the scoring. It does not write the
failover lockfile either: `safe_route_change` does that when the route changes.
Only if the monitor cannot reach the orchestrator at all does it create the
lockfile and switch the route itself. Established connections do not carry over
to the backup either way.

The link check matters: it filters out events where the interface only lost its
IP configuration or came straight back (as the modem re-DHCPs, for example).

### What the fast path does not catch

An unplugged Ethernet cable does not trigger it. NetworkManager waits a few
seconds for the carrier to return and then reports `eth0: unavailable`, not
`disconnected`, and the monitor does not act on that line. The orchestrator
reads the carrier itself and switches in its next round, without the failure
counter. `nmcli connection down` does not trigger it either: the event is
`disconnected`, but the link stays up.

When `nmcli-failover-monitor` starts, it also checks the primary once and
signals if NetworkManager already lists it as disconnected or unavailable.

## Why not skip polling entirely?

Three reasons:

1. **NM doesn't fire events for _quality_ changes.** A link that's up but
   rate-limited to 5 kbit/s is invisible to NM. Only the score-based
   monitor will notice and (eventually) fail over.
2. **NM doesn't always emit the events you'd expect.** Some firmware
   bugs cause an interface to drop packets without changing NM state.
   Suspend/resume can leave NM with stale state. Polling is the
   safety net.
3. **Quota-based capping is a polling phenomenon.** The quota provider
   updates a snapshot file every 15 minutes; the orchestrator only
   notices in its scoring loop. There's no NM event for "you've used 96 %
   of your data this month."

So: events are the fast path when NetworkManager reports a disconnect and the
link is down, and polling is the comprehensive path for everything else. The
event monitor hands over with SIGUSR1 and a correlation ID in
`pending_failover_id`; the decision stays with the orchestrator.
