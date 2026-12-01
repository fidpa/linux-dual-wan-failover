# Inspect core service availability

The service diagnostic reports systemd state for the four
core failover services.

Run:

    bash src/tools/diagnose-service-health.sh

The versioned JSON output includes:

- Load state.
- Active state and substate.
- Last reported service result.
- Automatic restart count.
- Aggregate running-service count.

The aggregate status is all-running, degraded or unknown.

Service availability does not establish WAN connectivity,
telemetry freshness or failover readiness.

Optional services are intentionally excluded from the
core availability summary.

The diagnostic performs no service mutations or restarts.
