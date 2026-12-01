# Inspect runtime telemetry freshness

A running monitoring service does not guarantee that its
last published connection metrics are current.

Run:

    bash src/tools/diagnose-state-freshness.sh

The default diagnostic freshness threshold is 60 seconds.
Set MAX_AGE to a different positive number of seconds when
required by the deployment's update interval.

The tool evaluates the timestamp embedded in connection_metrics,
rather than treating every old runtime file as stale.

Possible states:

- fresh
- stale
- missing
- invalid
- unreadable
- future-timestamp

The active_wan file is intentionally not age-checked:
an unchanged active WAN may legitimately remain old.

This diagnostic neither restarts services nor alters state.
A clock adjustment can affect timestamp-based freshness.
