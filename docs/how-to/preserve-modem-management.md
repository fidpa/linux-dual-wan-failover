# Preserve routed modem management access during failover

## Problem

A successful WAN failover does not necessarily preserve access to management
endpoints on a different subnet behind the primary gateway. Without a more
specific route, traffic to these endpoints follows the preferred default route.

## Example topology

| Component | Example |
|---|---|
| Linux host | 192.168.178.50/24 |
| Primary interface and gateway | eth0, 192.168.178.1 |
| Backup interface and gateway | wlan0, 172.20.10.1 |
| Modem management address | 192.168.188.1 |
| Management API | TCP port 49000 |

## Diagnose the problem

Inspect the route to the management endpoint and the default routes:

```sh
ip route get 192.168.188.1
ip -4 route show default
```

During backup operation, an affected host may report:

```text
192.168.188.1 via 172.20.10.1 dev wlan0
```

## Add a temporary management route

Inspect existing routes first:

```sh
ip -4 route show exact 192.168.188.1/32
```

If no conflicting route exists, add a dedicated host route. Adapt the addresses
and interface to your deployment:

```sh
sudo ip route add 192.168.188.1/32 \
    via 192.168.178.1 dev eth0 metric 50
```

Verify the routing decision and confirm the default routes remain unchanged:

```sh
ip route get 192.168.188.1
ip -4 route show default
```

Expected management path:

```text
192.168.188.1 via 192.168.178.1 dev eth0
```

Verify TCP connectivity independently:

```sh
python3 -c 'import socket; socket.create_connection(("192.168.188.1", 49000), timeout=5).close(); print("TCP connection successful")'
```

For containerized services, repeat the connectivity check from inside the
container. TCP connectivity alone does not establish application-level health.

## Persist the route with NetworkManager

Identify the primary connection profile and inspect existing static routes:

```sh
nmcli device status
nmcli -g ipv4.routes connection show "Wired connection 1"
```

If the route is not already configured, append it:

```sh
sudo nmcli connection modify "Wired connection 1" \
    +ipv4.routes "192.168.188.1/32 192.168.178.1 50"
nmcli -g ipv4.routes connection show "Wired connection 1"
```

This saves the route in the profile. Verify it after the next planned connection
activation or reboot. Avoid disconnecting a primary interface during remote
administration.

## Rollback

Only remove entries you added. If you saved the route in NetworkManager, remove
that saved entry:

```sh
sudo nmcli connection modify "Wired connection 1" \
    -ipv4.routes "192.168.188.1/32 192.168.178.1 50"
```

If the temporary route is still present, remove it:

```sh
sudo ip route del 192.168.188.1/32 \
    via 192.168.178.1 dev eth0 metric 50
```

## Real-world validation

On 2026-11-30, this approach was tested on a Raspberry Pi 5 running Debian 13
with NetworkManager, a UniFi Cloud Gateway Ultra, a FRITZ!Box 5690 Pro, an iPhone
hotspot backup and a containerized Powerline monitoring collector.

Before the change, management traffic followed wlan0 and TCP connections timed
out. After adding the host route, traffic followed eth0 and the TCP connection
from the affected container succeeded. The primary and backup default metrics
remained 500 and 200 respectively. The backup remained preferred.

The temporary route and TCP recovery were verified. Persistence across reboot,
full failover/failback cycles and subsequent application-level recovery were not
verified in this test.

## Scope and limitations

The primary gateway must already forward traffic to the management network.
This approach cannot restore access if the primary physical link or management
endpoint is unavailable. A subnet route may suit deployments with multiple
management endpoints. This is administrator-managed routing, not an automatic
feature or a demonstrated defect in the failover services.

See also [Debug failover](debug-failover.md) and
[Safe failover testing](safe-failover-testing.md).
