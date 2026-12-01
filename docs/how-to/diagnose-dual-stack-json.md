# Inspect effective WAN routes as JSON

The JSON diagnostic provides machine-readable effective
IPv4 and IPv6 route selection.

Run:

    bash src/tools/diagnose-dual-stack-json.sh

The output includes schema version 1, selected interfaces,
route availability and whether the two interfaces differ.

Unavailable routes are represented by JSON null.
Interface divergence is unknown if either route is unavailable.

The diagnostic performs no active connectivity probes.
Route availability does not establish Internet reachability.

This is a destination-specific routing snapshot, not a complete
policy-routing audit or an implementation of IPv6 failover.

The existing human-readable diagnostic remains unchanged.
