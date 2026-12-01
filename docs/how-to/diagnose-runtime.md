# Diagnose runtime WAN consistency

The runtime diagnostic compares the recorded active WAN with
the interface selected by the kernel for an IPv4 destination.

Run it using:

```bash
sudo bash /usr/local/lib/linux-dual-wan-failover/tools/diagnose-runtime.sh
```

The diagnostic is read-only and performs no active network probes.

## Interpreting the results

Routing consistency:

- `consistent`: recorded and selected interfaces match.
- `mismatch`: recorded and selected interfaces differ.
- `unknown`: one or both observations are unavailable.

Reported redundancy:

- `degraded`: exactly one reported WAN score is zero.
- `unavailable`: both reported WAN scores are zero.
- `both-links-scored`: both scores are greater than zero.
- `unknown`: metrics are missing or invalid.

## Limitations

This is a point-in-time snapshot, not an atomic transaction.
A route mismatch may be transient during a legitimate failover.

Scores can be affected by quota policies and may be stale.
A non-zero score does not guarantee Internet reachability.

The route lookup represents a single IPv4 destination and
does not validate arbitrary policy-routing configurations.

The tool changes no routes, profiles, services or state files.
