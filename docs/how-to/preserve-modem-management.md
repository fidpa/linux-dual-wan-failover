# Preserve routed modem management access during failover

## Problem

A failover does not take the primary interface down. It demotes the primary's
default route to `PRIMARY_METRIC_DEMOTED` (500 by default, see
[config reference](../reference/config.md)), so the backup's default route at
`BACKUP_METRIC` (200) wins. The primary link and its directly connected subnet
stay reachable.

Networks behind the primary gateway that are not directly connected, such as
the management address of an upstream modem, have no route of their own. Their
traffic follows the preferred default route and leaves through the backup,
where the endpoint is unreachable. A dedicated route through the primary
gateway keeps them reachable in both states.

## Example topology

| Component | Example |
|---|---|
| Linux host | 192.168.178.50/24 |
| Primary interface and gateway | eth0, 192.168.178.1 |
| Primary NetworkManager connection | `Wired connection 1` |
| Backup interface and gateway | wlan0, 172.20.10.1 |
| Modem management address | 192.168.188.1 |
| Management API | TCP port 49000 |

Adapt the addresses, interface and connection name to your deployment.

## Diagnose the problem

Inspect the route to the management endpoint and the default routes:

```sh
ip route get 192.168.188.1
ip -4 route show default
```

During backup operation, an affected host reports:

```text
192.168.188.1 via 172.20.10.1 dev wlan0
```

## Add the route through NetworkManager

A route added with `ip route add` does not last. NetworkManager removes routes
on a device that it did not configure itself whenever it reapplies the running
connection, and the failover services reapply the active connection when a
failover or failback changes its route metric. Deactivating the connection, for example after a
loss of carrier, removes the route as well. Configure the route in
NetworkManager instead.

Identify the primary connection and inspect its static routes:

```sh
nmcli device status
nmcli -g ipv4.routes connection show "Wired connection 1"
```

If the route is not configured yet, add it to the stored profile and to the
running connection. `nmcli device modify` applies it without taking the link
down:

```sh
sudo nmcli connection modify "Wired connection 1" \
    +ipv4.routes "192.168.188.1/32 192.168.178.1 50"
sudo nmcli device modify eth0 \
    +ipv4.routes "192.168.188.1/32 192.168.178.1 50"
```

A `/32` host route is more specific than any default route, so it wins
regardless of the default route metrics. For several management endpoints in
one network, a subnet route such as `192.168.188.0/24` works the same way.

## Verify

Check the routing decision and confirm the default routes are unchanged:

```sh
ip route get 192.168.188.1
ip -4 route show default
nmcli -g ipv4.routes connection show "Wired connection 1"
```

Expected management path:

```text
192.168.188.1 via 192.168.178.1 dev eth0
```

Check TCP connectivity independently:

```sh
python3 -c 'import socket; socket.create_connection(("192.168.188.1", 49000), timeout=5).close(); print("TCP connection successful")'
```

For containerized services, repeat the check from inside the container. TCP
connectivity alone does not establish application-level health.

Run the routing check once in each state: while the primary is preferred and
after a failover. [Safe failover testing](safe-failover-testing.md) describes
how to trigger one without losing your SSH session.

## Rollback

Remove the route from the profile and from the running connection:

```sh
sudo nmcli connection modify "Wired connection 1" \
    -ipv4.routes "192.168.188.1/32 192.168.178.1 50"
sudo nmcli device modify eth0 \
    -ipv4.routes "192.168.188.1/32 192.168.178.1 50"
```

## Scope and limitations

- The primary gateway must already forward traffic to the management network.
- The route cannot restore access when the primary link or the management
  endpoint itself is down.
- This is administrator-managed routing. The failover services do not add or
  maintain such routes.
- Tested with NetworkManager 1.52 on Debian 13 (Raspberry Pi 5, smartphone
  hotspot as backup). The removal of `ip route add` routes on reapply and their
  persistence through the NetworkManager profile were confirmed in a container
  with NetworkManager 1.52.

See also [Debug failover](debug-failover.md).
