# How-to: install from source

This is the manual install procedure. The repo ships an `install.sh` that
automates these steps; this document is for operators who want to know
exactly what gets placed where, or who need to install on a distro the script doesn't cover.

## Prerequisites

- Linux (any distro with `systemd` ≥ 245 and `iproute2`).
- Bash 4.0+.
- NetworkManager (`nmcli`) for the event-driven monitor. Failover-monitor
  also works in polling-only mode without NM; a link that drops is then
  caught by the scoring loop instead of the link-down event.
- Python 3.10+ for the metrics collector, the LM1200 quota provider and,
  with `--with-web-ui`, the Web-UI (which also needs the `venv` module).
- `ping`, `dig`, `curl`, `bc` and `jq` for the scoring and the WAN-quality
  probe (on Debian: `iputils-ping bind9-dnsutils curl bc jq`). `install.sh`
  warns about each one it does not find.
- Root (for installing systemd units, writing to `/usr/local/lib`,
  manipulating `ip route`).

Recommended (but optional):
- [`bash-production-toolkit`](https://github.com/fidpa/bash-production-toolkit)
  installed to `/usr/local/lib/bash-production-toolkit/`. The failover
  services auto-detect it and use its levelled logging: journal entries with
  their real priority, plus the service log files under
  `/var/log/linux-dual-wan-failover/` (`LOG_TO_FILE`, see
  [config.md](../reference/config.md#note-on-log_to_file)). Toolkit v3.x
  needs Bash 4.2+. Without the toolkit the services log to the journal only.

## Layout

```
/usr/local/lib/linux-dual-wan-failover/
├── lib/                  # sourced libraries
├── services/             # daemons (Bash + Python)
├── tools/                # operator CLIs (trace-failover.sh, diagnose-dual-stack.sh)
├── plugins/
│   ├── alerting/
│   └── quota-providers/
│       └── _schema/      # quota-snapshot JSON schema
└── web/                  # only with --with-web-ui (src/ + venv/)

/etc/linux-dual-wan-failover/
├── failover.conf         # main config, readable for group linux-dual-wan-failover (metrics collector)
└── lm1200.env            # mode 0600, only if you use the LM1200 plugin

/etc/systemd/system/
├── failover-monitor.service
├── nmcli-failover-monitor.service
├── route-guardian.service
├── failover-metrics-collector.service
├── failover-monitor-health-check.service
├── failover-monitor-health-check.timer
├── quota-hard-block.service          # opt-in, see configure-quota-tracking.md
└── quota-hard-block.timer

/var/lib/linux-dual-wan-failover/    # persistent state (auto-created by systemd StateDirectory=):
                                     #   failover-metrics-collector/ (events DB, owned by the
                                     #   linux-dual-wan-failover system user), route-guardian/,
                                     #   failover-monitor/ (alerts not delivered yet)
/var/lib/linux-dual-wan-failover-quota-block/   # quota hard block state (only with QUOTA_HARD_BLOCK=true)
/var/log/linux-dual-wan-failover/    # logs (auto-created by systemd LogsDirectory= of the root
                                     #   services); failover-metrics-collector/ holds the
                                     #   collector's own log
/etc/logrotate.d/linux-dual-wan-failover   # rotation for the service logs
/run/linux-dual-wan-failover/        # runtime, owned by failover-monitor (RuntimeDirectory=):
                                     #   wan-state/ holds active_wan and connection_metrics
```

## Manual install

```bash
git clone https://github.com/fidpa/linux-dual-wan-failover.git
cd linux-dual-wan-failover

# 1. Libraries, services and operator tools.
sudo install -d /usr/local/lib/linux-dual-wan-failover/lib
sudo install -d /usr/local/lib/linux-dual-wan-failover/services
sudo install -d /usr/local/lib/linux-dual-wan-failover/tools
sudo install -m 644 src/lib/*.sh        /usr/local/lib/linux-dual-wan-failover/lib/
sudo install -m 755 src/services/*.sh   /usr/local/lib/linux-dual-wan-failover/services/
sudo install -m 755 src/services/*.py   /usr/local/lib/linux-dual-wan-failover/services/
sudo install -m 755 src/tools/*.sh      /usr/local/lib/linux-dual-wan-failover/tools/

# 2. Plugins.
sudo install -d /usr/local/lib/linux-dual-wan-failover/plugins/alerting
sudo install -m 644 plugins/alerting/*.sh /usr/local/lib/linux-dual-wan-failover/plugins/alerting/

sudo install -d /usr/local/lib/linux-dual-wan-failover/plugins/quota-providers/_schema
sudo install -m 644 plugins/quota-providers/_schema/* \
    /usr/local/lib/linux-dual-wan-failover/plugins/quota-providers/_schema/

# Quota plugins ship per-provider; install only the one you'll use.
# Example for netgear-lm1200:
sudo install -d /usr/local/lib/linux-dual-wan-failover/plugins/quota-providers/netgear-lm1200
sudo install -m 755 \
    plugins/quota-providers/netgear-lm1200/collect-quota.py \
    /usr/local/lib/linux-dual-wan-failover/plugins/quota-providers/netgear-lm1200/

# 3. systemd units.
# Skip failover-web.service unless you also install the optional Web-UI;
# it is easier to let `install.sh --with-web-ui` handle that whole branch
# (venv, failover-web user, sudoers, tmpfiles, logrotate).
sudo install -m 644 systemd/*.service systemd/*.timer /etc/systemd/system/

# Rotation for the service logs (failover.log, nmcli-monitor.log,
# route-guardian.log, route-guardian-alerts.log).
sudo install -m 644 systemd/failover-services.logrotate /etc/logrotate.d/linux-dual-wan-failover

# 4. Config.
sudo install -d -m 755 /etc/linux-dual-wan-failover
sudo install -m 644 config/failover.conf.example /etc/linux-dual-wan-failover/failover.conf
sudo $EDITOR /etc/linux-dual-wan-failover/failover.conf

# 5. Activate.
sudo systemctl daemon-reload
sudo systemctl enable --now \
    failover-monitor.service \
    nmcli-failover-monitor.service \
    route-guardian.service \
    failover-metrics-collector.service \
    failover-monitor-health-check.timer
```

## Verifying the install

```bash
# All four core services should be active.
systemctl is-active failover-monitor nmcli-failover-monitor route-guardian failover-metrics-collector

# Health-check timer should be active and have a NextElapseUSec in the future.
systemctl status failover-monitor-health-check.timer

# Initial state files should exist (active_wan within one scoring round,
# the events DB once the collector has started).
ls -l /run/linux-dual-wan-failover/wan-state/
ls -l /var/lib/linux-dual-wan-failover/failover-metrics-collector/

# Logs should be flowing.
journalctl -u failover-monitor -n 50
```

## Upgrading

Read the *Upgrade notes* of every version in between in
[`CHANGELOG.md`](../../CHANGELOG.md), then run the installer again. It keeps
your `failover.conf` and puts the current example next to it as
`failover.conf.example.new`.

```bash
git pull
sudo ./install.sh                  # add --with-web-ui if you use the Web-UI
sudo systemctl restart nmcli-failover-monitor failover-metrics-collector
sudo systemctl restart failover-web    # only with the Web-UI
```

`failover-monitor` and `route-guardian` need no manual restart. They notice
that their script file was rewritten and restart themselves, with the default
intervals within about five minutes. This happens on every run of the
installer, even when their code did not change.

A restart of `failover-monitor` clears `wan-state/`. If the backup link is in
use at that moment, `MIN_BACKUP_TIME` starts again, see
[state-file-ownership.md](../explanation/state-file-ownership.md).

## Uninstalling

```bash
sudo systemctl disable --now \
    failover-monitor.service \
    nmcli-failover-monitor.service \
    route-guardian.service \
    failover-metrics-collector.service \
    failover-monitor-health-check.timer \
    quota-hard-block.timer

# Only if you used the quota hard block: drop the live table and the include line.
sudo nft delete table inet ldwf_quota_block 2>/dev/null
sudo sed -i '\#include "/var/lib/linux-dual-wan-failover-quota-block/\*.nft"#d' /etc/nftables.conf

sudo rm -f /etc/systemd/system/{failover-monitor,nmcli-failover-monitor,route-guardian,failover-metrics-collector,failover-monitor-health-check,quota-hard-block}.{service,timer}
sudo rm -f /etc/logrotate.d/linux-dual-wan-failover
sudo rm -rf /usr/local/lib/linux-dual-wan-failover
sudo rm -rf /var/lib/linux-dual-wan-failover /var/lib/linux-dual-wan-failover-quota-block /var/log/linux-dual-wan-failover

# Optional: also remove your config.
sudo rm -rf /etc/linux-dual-wan-failover

sudo systemctl daemon-reload
```

If you installed the Web-UI, it leaves a few things outside those paths:

```bash
sudo systemctl disable --now failover-web.service
sudo rm -f /etc/systemd/system/failover-web.service \
           /etc/sudoers.d/failover-web \
           /etc/tmpfiles.d/failover-web.conf \
           /etc/logrotate.d/failover-web \
           /usr/local/sbin/install-failover-conf
sudo userdel failover-web
sudo systemctl daemon-reload
```
