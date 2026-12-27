# Changelog

All notable changes to `linux-dual-wan-failover` are documented here.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.19.1] - 2026-12-27: The documented switching rules match the code

The documentation described one way to the backup in detail (a score below 60
for five checks) and mentioned the emergency score. `failover-monitor` has
further rules: missing carrier, packet loss above 50 %, a rule for scores of 30
or lower, and a minimum score of the backup for each of them. Several documents
also quoted log lines that the code does not print, so an operator searching
the journal for them found nothing. Found while drawing a diagram of the rules
from `check_failover_conditions()` in `src/services/failover-monitor.sh`.

This release changes documentation only.

#### Documentation corrected against the code

- **All rules for switching to the backup and back are now in one place.** The
  "Decision" section of `docs/reference/scoring.md` lists each rule with its
  conditions, its waiting time and the `reason` it leaves in the log and the
  events database. It also covers when nothing switches: a backup that is not
  good enough, both links at `BOTH_DEGRADED_THRESHOLD` or lower, and an active
  quota hard block. The README, `docs/explanation/anti-flapping.md`,
  `docs/reference/config.md` and the how-tos link there.

- **An unplugged Ethernet cable is detected by the scoring loop, not by the
  NetworkManager event.** The README and `docs/explanation/why-event-driven.md`
  said the event path covers it. Measured in a container with NetworkManager
  1.52.1, a lost carrier is reported as `eth0: unavailable`, and
  `process_network_event()` in `src/services/nmcli-failover-monitor.sh` does not
  act on that line. The orchestrator reads the carrier itself and switches in
  its next check, provided the backup has carrier and a score above 0. The
  documentation now describes this behaviour; the code is unchanged.

- **The event path re-scores both interfaces and does not write the failover
  lockfile.** `docs/explanation/why-event-driven.md` said it skips scoring and
  creates the lockfile before the signal. Only the emergency path of
  `nmcli-failover-monitor`, for an orchestrator that cannot be reached, writes
  it. The diagrams in the README and `docs/reference/architecture-overview.md`
  are corrected too.

- **A dead primary does not wait for five checks.** The polling example in
  `docs/explanation/why-event-driven.md` counted five checks for a score of 0.
  A score below `EMERGENCY_THRESHOLD` switches in the first check if the backup
  scores above 50. The example now shows a degraded primary.

- **The test instructions describe what `nmcli connection down` does.** It
  leaves the Ethernet link up, so no `SIGUSR1` is sent, and the switch comes
  from the next check with `reason=emergency` or `reason=critical_packet_loss`.
  `docs/how-to/safe-failover-testing.md` and `docs/tutorial/01-quickstart.md`
  promised a handover by signal or a failback after five minutes.

- **The quoted log lines are the ones the services print.** This affects the
  table and the `grep` command in `docs/how-to/debug-failover.md`, the test
  how-to and the startup output in the quickstart.

- **`docs/reference/config.md` lists three variables it left out:**
  `CRITICAL_PACKET_LOSS` (default 50), `ANTI_FLAPPING_DELAY_INSTANT` (default
  60) and `EMERGENCY_FAILBACK_MIN_PRIMARY_SCORE` (default 60). The first two
  are not in `config/failover.conf.example`; a line in `failover.conf` sets
  them.

## [0.19.0] - 2026-12-26: The Web-UI shows scores and counters, and the API names the link in use

The dashboard showed `N/A` for both scores and a dash for every failure and
recovery counter, and `/api/state` returned `null` for them, since the Web-UI
was added in v0.2.0. The daemon and the Web-UI used different key names in the
`connection_metrics` file. Failover decisions were not affected, because the
daemon does not read that file back.

### Added

- **`/api/state` names the interface that internet traffic uses right now.**
  The new field `active_interface` comes from a kernel route lookup on every
  request (`src/web/readers/route_reader.py`). `current_wan` is written by the
  daemon after it has switched and trails by about one check interval, so a
  client that asked right after a failover got the old link. The field is
  `null` without a route. If the lookup itself fails or takes longer than one
  second, `active_interface_error` names the reason. IPv4 only. The event
  stream carries both fields too.

### Fixed

- **Scores and counters reach the dashboard and the API.** `read_snapshot()`
  in `src/web/readers/state_reader.py` looked for `scores.<interface>` and
  `counters.<interface>`, while `export_metrics_json()` in
  `src/lib/performance.sh` writes `primary_score`, `backup_score` and
  `counters.primary` / `counters.backup`. The reader now uses the keys of the
  writer. The file format is unchanged.

### Added (tests)

- **`src/web/tests/unit/test_writer_reader.py`** runs the real bash writer and
  the real reader against each other.
- **`src/web/tests/unit/test_route_reader.py`** covers the route lookup,
  including a missing route, a missing binary and a lookup that hangs.

#### Documentation corrected against the code

- `docs/explanation/state-file-ownership.md` and
  `docs/reference/architecture-overview.md` list `failover-web` as a reader of
  `connection_metrics`. The file is written once per check (`CHECK_INTERVAL`,
  default 15 s), not every 5 s.
- `docs/how-to/install-from-source.md` has a section on upgrading: which
  services restart themselves after `install.sh` and which need a manual
  restart.

### Upgrade notes

- **Run `sudo ./install.sh --with-web-ui` again and restart `failover-web`.**
  The code of the daemons is unchanged, but the installer rewrites their
  scripts. `failover-monitor` and `route-guardian` notice that
  (`src/lib/script-watch.sh`) and restart themselves once, with the default
  intervals within about five minutes.

## [0.18.0] - 2026-12-24: An alert counts as sent only after the webhook accepted it

If the webhook did not answer, an alert was lost and nothing said so. Both
bundled plugins returned 0 for every outcome, as the plugin contract asked
them to, and `send_notification()` returned 0 once more. The services then
marked the alert as sent. A lasting fault was alerted again after the rate
limit, but a single event such as `PREFLIGHT_CRITICAL` never arrived. Found by
reading the code and reproduced with a `curl` stub that always fails.

### Fixed

- **An alert that could not be delivered is sent again until it arrives.**
  The alerts of `route-guardian`, and those that `failover-monitor` and
  `quota-hard-block` raise only once or once per interval, are now stored on
  disk before the first attempt (`queue_notification()` and
  `flush_alert_outbox()` in `src/lib/common.sh`). A failed attempt is repeated
  after 60 seconds at the earliest, also after a restart of the service. A
  late message ends with the time it is from. While an alert waits, later ones
  of the same type are only logged. If the queue directory cannot be written,
  the alert is sent once, with a warning in the journal.

- **A recovery message no longer arrives without its alert.**
  `rg_recovery_alert()` reported "route restored" even if the alert before it
  had failed, and a recovery that failed itself was lost. The recovery now
  waits until its alert is delivered. If the fault returns first, the outdated
  recovery is dropped.

- **A redirect no longer counts as a delivery.** `mattermost.sh` and
  `webhook.sh` relied on `curl -f`, which exits 0 on a 301. They now require a
  2xx answer.

- **A failover after a lost carrier no longer waits for the webhook.**
  `check_failover_conditions()` in `failover-monitor` sent the alert before it
  switched the route, over the link that had just failed, and waited up to the
  plugin's time limit of 5 seconds for it. The alert is now queued and sent
  after the switch. The same applies to the emergency failback.

- **A slow webhook no longer delays the checks of `route-guardian`.** The
  monitor loop waited for all background jobs at the end of each cycle, and
  with them for the delivery, up to the plugin's time limit of 5 seconds. It
  now waits for its own pause only.

- **Failed deliveries are visible in the journal.** They were logged at DEBUG
  level. The first failure of an alert is now a warning, and a late delivery
  is logged with its delay. The "Failed to send critical packet loss alert"
  branch in `failover-monitor` could not run before.

- **The example plugin in `plugins/alerting/README.md` can no longer end a
  service.** It loaded its URL with `${ALERT_PAGER_URL:?...}`, which ends the
  shell when the variable is missing, and it built its JSON without escaping.

### Changed

- **`send_alert` reports the result.** `0` means delivered, `78` means that
  the plugin is not configured, anything else means not delivered.
  `send_notification()` passes the result on as `0`, `78` or `1`.

- **A missing webhook URL or plugin file is reported once per service start.**
  The warning reads `Alerts are not delivered`. Such alerts are not repeated,
  because only a changed configuration can help. Before, they were dropped
  without a message or with one at DEBUG level.

### Added (tests)

- **`tests/unit/test_alert_delivery.bats`** covers the plugin results and the
  queue, including a plugin written for the old contract.
- **`tests/unit/test_failover_monitor_alert_delivery.bats`** and new cases for
  `route-guardian` and `quota-hard-block` cover failed deliveries. Two of them
  run the `route-guardian` loop itself.

### Upgrade notes

- **Custom plugins that always return 0 keep working unchanged.** Their alerts
  count as delivered, so a failed one is still lost. To get the retries,
  return the real result; `plugins/alerting/README.md` has the contract and an
  example.
- **Check a custom plugin that can end with another code after a successful
  delivery.** Its alert would now be sent again and again. Make sure that
  `send_alert` returns 0 on success.
- **After an outage of the webhook, several late alerts can arrive at once**,
  at most one per alert type and one per recovery.
- **The alerts sent directly are still tried once**: critical packet loss, the
  emergency route recovery, the SLA alert of the metrics collector and the
  Web-UI.
- **Run `sudo ./install.sh` again and restart `route-guardian` and
  `failover-monitor`.**

## [0.17.2] - 2026-12-18: Each DNS resolver column measures its own resolver, and a successful restart reports success

Two readings did not match what had happened. The detailed DNS metrics named
two resolvers, `8.8.8.8` and `1.1.1.1`, but both were measured against
`dns.google` as long as it answered. And `POST /api/restart-monitor` answered
500 `restart_failed` even when `systemctl restart` had succeeded. Both were
found by reading the code.

### Fixed

- **The `cloudflare` DNS time now comes from Cloudflare.**
  `measure_dns_detailed()` in `src/lib/network.sh` labeled its two columns by
  resolver but did not pass the resolver on, so `measure_dns_doh()` asked
  `dns.google` first for both and `cloudflare-dns.com` only as a fallback.
  `measure_dns_doh()` now takes the resolver as an optional third argument:
  `8.8.8.8` queries only `dns.google`, `1.1.1.1` only `cloudflare-dns.com`,
  and any other value returns `999` with an error. Callers that pass no
  resolver, including the connectivity test of the failover monitor, keep
  the fallback from one endpoint to the other. With `DNS_TEST_METHOD=dig`
  the detailed measurement now queries both addresses too, instead of
  `8.8.8.8` twice. The DoH path had this behavior since v0.1.1.

- **A successful restart from the Web-UI is reported as a success.**
  `api_restart_monitor()` in `src/web/app.py` compared a `status` field that
  `restart_target_service()` does not return; the result carries a boolean
  `ok`. Every call since v0.9.0 therefore took the failure branch: the API
  answered 500, and the audit log recorded `restart_monitor_failed`. A
  failure now names `stderr` or the return code in the alert.

- **The restart alerts use a severity that the alerting plugins know.** They
  were sent as `WARNING_SERVICE` and `INFO_SERVICE`, which are not part of
  the `INFO_FAILOVER` / `WARN_FAILOVER` / `CRIT_FAILOVER` contract. Both
  cases now send `WARN_FAILOVER`.

### Changed

- **The Web-UI requires dependency versions without a known advisory.**
  `src/web/requirements.txt` raises the lower bounds to `Flask>=3.1.3`,
  `Jinja2>=3.1.6` and `Werkzeug>=3.1.9`. A fresh install already resolved to
  current releases; an existing venv that holds an older version is upgraded
  by the next `install.sh --with-web-ui`.

#### Documentation corrected against the code

- `docs/reference/metrics.md` lists all three labels of
  `dns_resolver_time_milliseconds` (`interface`, `resolver`, `resolver_ip`).
- `docs/reference/web-api.md` shows the actual 500 body of
  `POST /api/restart-monitor` and names its alert type.
- `README.md` and `docs/how-to/install-from-source.md` name the Web-UI among
  the parts that need Python 3.10+, and the `venv` module it needs.

### Added (tests)

- **`tests/unit/test_dns_resolvers.bats`** checks the endpoint that each
  resolver argument queries, with a stubbed `curl`.
- **`src/web/tests/integration/test_api_restart_monitor.py`** covers the
  success, failure and rate-limit responses of `POST /api/restart-monitor`.

### Upgrade notes

- **`dns_success_rate_percent` and `dns_quality_score` can drop on a network
  that blocks one of the two DoH endpoints.** Before, the other endpoint
  answered in its place and the rate stayed high. Now the queries of the
  blocked resolver count as failures: with one endpoint unreachable the rate
  is 50 and the score 20. Neither value feeds the failover decision.
- **The `cloudflare` time series and the `cloudflare_dns_time_ms` column can
  step on the day of the upgrade.** Earlier values were usually Google's.
- **Run `sudo ./install.sh` again, with `--with-web-ui` if you use the
  Web-UI, and restart `failover-web` afterwards.**

## [0.17.1] - 2026-12-01: The Web-UI starts after a fresh install

A fresh `install.sh --with-web-ui` on a Raspberry Pi 5 with Debian 13 and
v0.16.1 left a `failover-web` service that failed with
`ModuleNotFoundError: No module named 'web'`. Reported with a fix by
Christoph Komenda ([@ChristophKomenda](https://github.com/ChristophKomenda))
in #21, who confirmed `/health`, `/api/state` and `/api/history` after the
fix. The cause dates back to v0.2.0, the release that introduced the
installer step.

### Fixed

- **A first install with `--with-web-ui` now puts the Web-UI package where
  `failover-web.service` imports it.** `install_web_app()` in `install.sh`
  ran `cp -r src/web .../web/src`. `cp -r` copies into a target directory
  only if it exists; on a fresh install `.../web/src` did not, so `cp`
  created it as a flat copy (`web/src/wsgi.py` instead of
  `web/src/web/wsgi.py`). gunicorn runs with `--pythonpath .../web/src` and
  loads `web.wsgi:app`, so the service could not start. A second run of the
  installer happened to copy into the then existing directory, which is the
  layout the service expects. The installer now creates `.../web/src` first
  and copies into it.

  The copy still overwrites without cleaning the target first, so
  `htmx.min.js`, which the operator drops into the installed
  `static/vendor/`, survives a re-install.

- **`docs/how-to/configure-web-ui.md` names the right target directory**,
  `/usr/local/lib/linux-dual-wan-failover/web/src/web/`, instead of
  `.../web/src/`. The comment above the copy in `install_web_app()` no longer
  describes a symlink that the installer never created.

### Added (tests)

- **`tests/unit/test_web_install_layout.bats`** (two of its three cases from
  #21) runs `install_web_app()` with a stubbed `python3 -m venv`: a fresh
  install yields an importable `web` package, a second run does not nest it
  twice, and a vendored file in `static/vendor/` survives a re-install. The
  first case fails against v0.17.0.

### Upgrade notes

- **An existing install from v0.17.0 or earlier is repaired by running
  `sudo ./install.sh --with-web-ui` again.** An install that already ran the
  installer twice has the right layout. Either way the flat copy from the
  first run stays in `.../web/src/` next to `.../web/src/web/`; the service
  does not load it. Restart `failover-web` afterwards.

## [0.17.0] - 2026-12-01: One both-degraded alert per situation, with reminder and all-clear

In the production installation the primary link was dead for about ten hours:
the port on the upstream device kept a 1 Gbit/s link but passed no frames, so
the primary got no DHCP lease. The backup score oscillated around
`BOTH_DEGRADED_THRESHOLD` (25). Every time both scores were at or below the
threshold, `handle_both_interfaces_degraded()` sent a critical alert, held back
only by a fixed 300 s rate limit. The operator received 36 identical critical
alerts (counted in the journal) for one unchanged situation. Replayed against
the same journal, the logic in this release sends 10 messages instead.

### Changed

- **A both-degraded situation now raises one critical alert, then at most one
  reminder per hour, and ends with an all-clear.** The first time both scores
  are at or below `BOTH_DEGRADED_THRESHOLD`, `handle_both_interfaces_degraded()`
  in `src/services/failover-monitor.sh` opens a situation and alerts at once.
  While both links stay degraded, it sends a reminder at most once per
  `BOTH_DEGRADED_ALERT_COOLDOWN` (default 3600 s); the reminder headline names
  the time the situation began, with the date if that was before today. The
  new `resolve_both_degraded_if_quiet()`, called at the start of
  `check_failover_conditions()`, closes the situation with one message at info
  level once a full interval has passed without both scores at or below the
  threshold. The next degradation after that alerts at once again.

  The end of the 300 s stabilization period after a both-degraded state is
  deliberately not an all-clear: with an oscillating score it ends over and
  over, and each all-clear would have been followed by a new alert.

  Its limits: the intervals run on the monotonic clock (`get_monotonic_time()`),
  so an NTP step after boot neither closes nor stretches a situation. The
  situation lives in memory only, so after a restart of `failover-monitor` an
  ongoing situation is alerted again at once. A `BOTH_DEGRADED_ALERT_COOLDOWN`
  that is not a whole number or is below 60 falls back to 3600 with a warning
  in the journal; leading zeros are read as decimal.

- **The both-degraded alert text is English.** It read "Beide
  WAN-Interfaces degraded!" and "System bleibt auf aktuellem WAN". It now
  reads "FAILOVER ALERT: both WAN interfaces degraded" and "Staying on the
  current WAN", and names the interfaces from `PRIMARY_IFACE` and
  `BACKUP_IFACE` as before.

### Added

- **`BOTH_DEGRADED_ALERT_COOLDOWN`** (default 3600 s) in
  `config/failover.conf.example` and `docs/reference/config.md`. The example
  config now also lists `BOTH_DEGRADED_THRESHOLD` (default 25), which the
  daemon read before but no example or reference page mentioned.

- **Troubleshooting for a link that is up but gets no DHCP lease** in
  `docs/how-to/debug-failover.md`: read the `rx_frames` counter from
  `ethtool -S` twice, and test a laptop on the same cable before restarting
  the router. `docs/how-to/configure-mattermost.md` gained a section on how
  often `failover-monitor` alerts when both links are degraded.

- **Tests**: `tests/unit/test_failover_monitor_both_degraded.bats` covers the
  default, one alert per situation, the reminder with its start time and date,
  the all-clear after a full quiet interval and its call from
  `check_failover_conditions()`, a wall-clock step, the English text with the
  configured interface names, and the fallback for invalid cooldown values
  (10 cases, all failing against v0.16.1).

### Upgrade notes

- **Alert filters on the German text no longer match.** A chat rule or
  mail filter on "Beide WAN-Interfaces" needs to match "both WAN interfaces
  degraded" instead. The journal lines changed as well: "Mattermost alert sent
  for both-interfaces-degraded scenario" is now "Alert sent for
  both-interfaces-degraded scenario".

- **Expect fewer critical messages and a new info message.** A situation that
  used to repeat every 300 s now repeats once per hour and ends with an
  all-clear. Setting `BOTH_DEGRADED_ALERT_COOLDOWN=300` shortens both the
  reminder interval and the quiet interval before the all-clear; it does not
  bring back the former behaviour exactly.

## [0.16.1] - 2026-12-01: SLA alerts at millisecond precision, and the Web-UI takes interface names from failover.conf

The metrics collector checked the five-second SLA of a route change after
dividing the measured milliseconds down to whole seconds, so a route change
that took 5001 to 5999 ms raised no alert. Reported with a fix by Christoph
Komenda ([@ChristophKomenda](https://github.com/ChristophKomenda)) in #19. He
also contributed regression tests in #15, #17, #18 and #20; the ones taken
into this release are listed under "Added (tests)".

Separately, the Web-UI learned the WAN interface names and the card labels
only from its own environment, and the shipped `failover-web.service` sets
none of them. A setup whose interfaces are not named `eth0` and `lte0`, such
as a smartphone hotspot on `wlan0` as backup, got a diagnostics whitelist and
a label mapping for interfaces it does not have. `FAILOVER_WEB_LABEL_PRIMARY`
and `FAILOVER_WEB_LABEL_BACKUP` in `failover.conf`, where
`docs/how-to/configure-web-ui.md` told operators to set them, had no effect.

### Fixed

- **A route change slower than 5000 ms now raises the SLA alert; until now it
  had to reach 6000 ms.** `record_failover_event()` in
  `src/services/failover-metrics-collector.py` compared
  `actual_duration_ms // 1000` with 5. It now compares the milliseconds with
  `SLA_MAX_DURATION_MS` (5000), which is a constant, not a config variable.
  The alert and the log line state the duration in milliseconds; in whole
  seconds, a 5500 ms alert would have read "(5s)" next to "Expected: <5s".

- **A measured duration of 0 ms counts as a measurement.** The collector
  treated 0 as "no duration" when it derived the seconds value, so
  `failover_actual_duration_seconds` was not written for such an event, the
  database column `duration_seconds` stayed `NULL` and the log said no Bash
  duration was available. `safe_route_change()` in `src/lib/routing.sh`
  rounds microseconds down, so a change under 1 ms yields 0.

- **The Web-UI takes `PRIMARY_IFACE`, `BACKUP_IFACE` and the two
  `FAILOVER_WEB_LABEL_*` labels from `failover.conf`.** `wan_interfaces()` and
  `wan_labels()` in `src/web/config.py` read them from
  `FAILOVER_WEB_CONFIG_PATH`, the file the daemons source. A variable of the
  same name in the Web-UI unit's environment still takes precedence, and
  without either the Web-UI falls back to `eth0`/`lte0` and `Primary`/`Backup`
  as before. With `FAILOVER_WEB_DIAG_INTERFACES` unset, the diagnostics
  whitelist follows the same two names.

  Its limits: the Web-UI parses plain assignments, with or without `export`,
  and evaluates nothing. A value that contains `$` or a backtick, or that is
  not a valid interface name (at most 15 characters from `A-Z a-z 0-9 _ . : -`,
  no leading dash), counts as unset, and the fallback applies. The names are
  read at start, so `failover-web` needs a restart after a change.

### Added (tests)

- **Route transaction failure paths** (from #17): five cases in
  `tests/unit/test_failover_event_fields.bats` cover `safe_route_change()`
  when the route lock cannot be taken, the route backup fails, no gateway is
  found, the execution fails or the verification fails: rollback, the order of
  rollback and lock release, and that no duration is saved.
- **Emergency route restoration** (from #18): three cases in
  `tests/unit/test_gateway_recovery.bats` cover `emergency_restore_any_route()`
  falling back to the backup after the primary route add fails, failing when
  both adds fail, and not using a backup without link.
- **Dual-stack diagnostic edge cases** (from #20): nine cases in
  `tests/unit/test_dual_stack.bats` for invalid and option-like interface
  names, an incomplete interface pair, `--help`, failed IPv6 route and address
  inspection, an unavailable route lookup, an unavailable interface under
  `--probe`, and the quota hard block.
- **Unspecified gateway** (from #15): two cases in
  `tests/unit/test_gateway_discovery.bats` for `0.0.0.0` from NetworkManager
  (falls back to the DHCP router) and from DHCP (rejected).
- **SLA boundary** (from #19): 4999, 5000, 5001, 5999 and 6000 ms, the alert
  text, and a 0 ms duration, in `tests/unit/test_failover_event_fields.bats`.
- **Web-UI interface names and labels**: 17 cases in
  `src/web/tests/unit/test_config_ifaces.py`, including computed values,
  `export` and invalid names.

### Changed (documentation)

- **The README covers a smartphone hotspot as backup.** "Why this exists" and
  "Perfect for" name it, the Compatibility table lists Debian 13 (trixie) on a
  Raspberry Pi 5 as tested by a contributor, and a paragraph says what to set
  (`BACKUP_IFACE`, `BACKUP_NM_CONNECTION`, `FAILOVER_WEB_LABEL_BACKUP`) and
  what differs from a modem: no cellular score bonus for an interface outside
  `lte*` and `wwan*`, no quota provider for phones, and route-guardian alerts
  that call the backup "LTE".
- `docs/reference/metrics.md` names the 5000 ms limit and says that
  `failover_actual_duration_seconds` is rounded down and not used for the
  alert. `docs/how-to/configure-web-ui.md` and `docs/reference/web-api.md`
  describe where the Web-UI takes the interface names from.

## [0.16.0] - 2026-12-01: A read-only dual-stack diagnostic, and the README states that failover is IPv4-only

Maintenance and reboot checks on two Raspberry Pi 5 hosts (Debian 13,
NetworkManager 1.52.1, Ethernet primary, smartphone hotspot as backup, 0.15.6)
showed working IPv4 while IPv6 addresses existed without an IPv6 default route.
On one host the backup profile had `ipv6.never-default=yes`. Nothing in the
failover path was broken, but nothing reported the state either.

Reading the code behind it showed that the gap is wider than these two hosts.
Failover moves IPv4 default routes only: no service, library or plugin calls
`ip -6`. On a dual-stack uplink, IPv6 traffic keeps the route the kernel and
NetworkManager gave it, so it does not follow a failover. The documentation
never said so. Contributed by Christoph Komenda
([@ChristophKomenda](https://github.com/ChristophKomenda)) in #9; the four
extensions listed below were added before the release.

### Added

- **`src/tools/diagnose-dual-stack.sh` shows, per WAN interface, whether IPv4
  and IPv6 have a way out, and which interface the kernel picks for each.** It
  reports IPv4 and IPv6 default routes in the main table, global-unicast and
  unique-local IPv6 addresses, NetworkManager's `ipv6.never-default` for the
  active profile, and the interface `ip route get` selects for `1.1.1.1` and
  `2606:4700:4700::1111`, with a notice when the two differ. `--probe` adds one
  interface-bound ICMP probe per address family and interface (one packet,
  `-W 2 -w 4`). The tool is read-only: it changes no route, profile, state file
  or service. `install.sh` installs it with the other tools under
  `/usr/local/lib/linux-dual-wan-failover/tools/`.

  Its limits: route lookups are snapshots for these two destinations, not an
  audit of policy routing; a failed ICMP probe can be filtering rather than an
  outage; and a global address does not prove Internet reachability.

- **Without arguments, the tool inspects `PRIMARY_IFACE` and `BACKUP_IFACE`
  from `failover.conf`.** It reads the file through `load_failover_config()`
  in `src/lib/config.sh`, without the Web-UI overrides. Two interface names on
  the command line override the config. If neither is available, it exits 1
  and says so.

- **The tool reports an active quota hard block and skips the backup probes
  while it lasts.** With the block active, nftables drops everything leaving
  `BACKUP_IFACE` except `QUOTA_HARD_BLOCK_ALLOW`, for IPv4 and IPv6 alike, so
  both probes would fail by design. The check is the one
  `_backup_quota_blocked()` in `src/lib/performance.sh` uses: the existence of
  `quota-block.nft` under `QUOTA_HARD_BLOCK_STATE_DIR`. Probes on an interface
  other than `BACKUP_IFACE` run as usual.

- **The notice "global IPv6 address without IPv6 default route" appears only
  for a global-unicast address.** An interface that carries only unique-local
  addresses (`fc00::/7`) is not expected to have an IPv6 default route and gets
  no notice.

- **Tests:** `tests/unit/test_dual_stack.bats` with 14 cases against mocked
  `ip`, `nmcli` and `ping`. The test environment points `FAILOVER_CONF_PATH`
  and `QUOTA_HARD_BLOCK_STATE_DIR` into a temp directory, so it never reads the
  host's config or quota state.

### Added (documentation)

- **The README states under Compatibility that failover covers IPv4 only**
  and that IPv6 traffic does not follow a failover on a dual-stack uplink.
- **`docs/how-to/debug-failover.md` has a section "IPv4 works but IPv6 does
  not"** with the calls, what the tool reports, and its limits. It is linked
  from the README and from `docs/README.md`.
- `docs/how-to/install-from-source.md` lists the tool in the install layout;
  `docs/explanation/state-file-ownership.md` and
  `docs/reference/architecture-overview.md` list it as a reader of
  `quota-block.nft`.

## [0.15.6] - 2026-11-30: How-to for keeping a modem's management address reachable during failover

A failover demotes the primary's default route to `PRIMARY_METRIC_DEMOTED`
and leaves the primary link up. A host whose upstream modem has its
management address in a network behind the primary gateway, not on the
primary's own subnet, lost access to it while the backup was preferred: the
traffic followed the backup's default route and the TCP connection to the
management API timed out. A dedicated host route through the primary gateway
restored it. Contributed by Christoph Komenda
([@ChristophKomenda](https://github.com/ChristophKomenda)) in #8, measured on a
Raspberry Pi 5 with Debian 13, NetworkManager and a smartphone hotspot as
backup.

Checking the guide against the code showed that a route added with
`ip route add` does not survive the next failover or failback. Since 0.15.3,
`nm_set_property` in `src/lib/nm-apply.sh` applies the metric change to the
running connection with `nmcli device modify`. NetworkManager then reapplies
the connection and removes routes on that device it did not configure itself.
Routes in the profile's `ipv4.routes` are kept. Both were confirmed in a
container with NetworkManager 1.52. This release changes documentation and a
code comment only.

### Added (documentation)

- **A how-to explains how to keep a management address behind the primary
  gateway reachable in both states.** `docs/how-to/preserve-modem-management.md`
  covers diagnosis, a route in the NetworkManager profile and in the running
  connection (`nmcli connection modify` plus `nmcli device modify`), verification
  while the primary is preferred and after a failover, rollback, and the limits:
  the primary gateway must forward to the management network, and the route
  does not help when the primary link or the endpoint is down. It is linked from
  `docs/README.md` and the documentation list in `README.md`.

- **Routes added with `ip route add` on an uplink interface are removed when a
  failover or failback changes the metric of the active connection.** This
  applies to any route NetworkManager did not configure, not only management
  routes, and has been the case since 0.15.3 (until then the metric change
  touched only the stored profile). The how-to
  and the header comment of `src/lib/nm-apply.sh` state it; routes that must
  persist belong in the connection's `ipv4.routes`.

## [0.15.5] - 2026-11-28: CONTRIBUTING.md describes how pull requests are actually handled

`CONTRIBUTING.md` had not changed since 0.3.0. Handling #1 to #7 showed that
it described a workflow this repository does not use: it asked contributors
for a changelog entry and their own commit messages, while every release here
is a single commit and pull requests are carried into a release rather than
merged. Its test commands had drifted from CI as well; one of them pointed at
a directory that does not exist. This release touches documentation only.

### Changed (documentation)

- **What happens to a pull request is now written down.** A new section
  "What Happens to Your PR" in `CONTRIBUTING.md` explains that each release is
  one commit named after the version, so pull requests are not merged: the
  change goes into the next release, sometimes adjusted, the changelog entry
  credits the contributor with the PR number, and the PR is closed with a
  comment that links the release. The pull-request steps no longer ask for a
  `CHANGELOG.md` entry and ask for a test that fails without the change.

- **Contributors are credited in the changelog, not the README.**
  `CONTRIBUTING.md` said contributors are listed in the README, which has no
  such list. They are named in the release's changelog entry, as in the 0.14.0,
  0.15.0, 0.15.2 and 0.15.3 entries.

- **The documented checks are the ones CI runs.** `ruff check src/collectors/`
  failed, because the collector lives in
  `src/services/failover-metrics-collector.py`. The ShellCheck call lacked the
  CI flags, and the bashate flags, `ruff format --check`, pytest for the web UI
  and `TOOLKIT_TEST_LIB` were not mentioned. A new section "Running the Checks"
  lists the commands from `.github/workflows/ci.yml` and names that file as the
  reference.

- **The development setup works on current Debian and Raspberry Pi OS.**
  `pip3 install --user` stops there with "externally-managed-environment"
  (PEP 668). The setup now creates a `.venv/` and installs bashate, ruff and
  `src/web/requirements.txt` into it.

- Smaller corrections in the same file: the project tree no longer shows
  `src/collectors/` and now shows `src/tools/` and `src/web/`; the reference to
  a feature-request template that does not exist is gone; the plugin steps
  separate quota providers (copy `custom-template/`) from alerting plugins (a
  single file, documented in its header comment); bug reports ask for the
  installed version, the route-guardian journal and `ip -4 route show default`,
  and security reports point to `SECURITY.md`; the release process states the
  0.x rule from the README, under which breaking changes ship as MINOR with
  upgrade notes.

## [0.15.4] - 2026-11-28: route-guardian notices when NetworkManager runs the primary at another metric

A review of the 0.15.3 changes, ported to an internal install of this code,
found that nothing detects the condition behind #6 once it exists:
`check_networkmanager_configuration` and `init_routing_state` compare only
the profile (`nmcli connection show`), never the connection NetworkManager is
running. On that install the profile of the primary said 50 and the running
connection 500, read over D-Bus, and a restart of failover-monitor did not
change it. 0.15.3 keeps both in step on every swap, but a running connection
that differs anyway (one activated between the profile change and
`nmcli device modify`, or a `nmcli device modify` that failed with the
warning) stayed unnoticed until the next swap. The same review found that a
failed swap reset only the kernel route.

### Fixed

- **route-guardian sets the running connection when NetworkManager's DHCP
  route shows the wrong metric.** The new `_rg_sync_running_primary_metric` in
  `src/services/route-guardian.sh` runs at the start of each check cycle,
  before the duplicate cleanup that may delete the route it looks at. A
  `proto dhcp` default route on the primary is NetworkManager's own and
  carries the running connection's metric; when that differs from the metric
  the state expects (50, or 500 while failed over), the guardian calls
  `nm_set_property` under the route lock, after reading the state and the
  failover marker again. Reproduced with NetworkManager 1.52: with the running
  connection left at 50 while failed over, the next lease renewal put
  `proto dhcp metric 50` back, the guardian applied 500, and NetworkManager
  moved its route to 500 itself. It tries once per pair of metrics, so a
  `nmcli device modify` that keeps failing is logged once, not every cycle.
  The check needs NetworkManager's route to be present. A differing running
  connection is therefore found when NetworkManager next re-adds its route
  and fixed within that check cycle (10 s by default); until then it has no
  effect on routing.

- **A failed metric swap puts NetworkManager back as well.** When
  `ip route replace` fails, `_swap_primary_metric` in `src/lib/routing.sh`
  restores the kernel route at the old metric and now also sets the profile
  and the running connection back with `nm_set_property`. Until now both
  stayed at the new metric. The restore itself uses `ip route replace` instead
  of `ip route add`.

### Changed

- `nm_set_property` in `src/lib/nm-apply.sh` reads the active connection's id
  and UUID with one `nmcli -g GENERAL.CONNECTION,GENERAL.CON-UUID device show`
  instead of two calls.

## [0.15.3] - 2026-11-28: While failed over, NetworkManager no longer puts the primary back in front

Two reports from a Raspberry Pi 5 with Debian 13, NetworkManager 1.52 and an
iPhone hotspot as the backup, both against v0.15.1 (#6 and #7 by
[@ChristophKomenda](https://github.com/ChristophKomenda)). In #6 a DHCP
default route on the primary with metric 50 came back four times during one
three-minute failover and stayed between 0.3 s and 9.6 s each time, in front
of the backup at metric 200, until route-guardian removed it. During the
longest one the kernel routed through the primary, whose connectivity had
just come back, while `active_wan` named the backup and the failback was
still held back by the stability rules. In #7 every failover and failback row had
`actual_failover_duration_ms` set to `NULL` and the reason
`Score change: primary=100, backup=100`, although failover-monitor had logged
`reason=critical_packet_loss`.

### Fixed

- **A failover now demotes the primary in the connection NetworkManager is
  running, not only in its profile.** `_swap_primary_metric` in
  `src/lib/routing.sh` changed the metric with `nmcli connection modify`,
  which only edits the stored profile. The connection active on the device
  kept the metric it was activated with, and NetworkManager re-adds its own
  DHCP route from those settings when it re-commits them, for instance on a
  lease renewal. Reproduced with NetworkManager 1.52 and a DHCP server with a
  2-minute lease: after the swap of v0.15.2 the profile said 500, the running
  connection 50, and the next renewal put `proto dhcp metric 50` back. The new
  `nm_set_property` in `src/lib/nm-apply.sh` also calls `nmcli device modify`
  when the connection is the one active on the interface. In the same test
  NetworkManager then moved its own route to 500 itself (adding the new route
  before removing the old one, address and lease kept), and two renewals later
  no metric-50 route had come back. When `nmcli device modify` fails, a
  warning is logged and the profile still applies from the next activation.

- **The kernel half of the swap no longer collides with NetworkManager's
  route.** `_swap_primary_metric` deleted every default route on the primary
  and added its own with `ip route add`. NetworkManager may now already have
  a route with the target metric, or add one in between, and `ip route add`
  would fail on it and take the restore branch back to the old metric. The
  swap now deletes only the routes with another metric and uses
  `ip route replace`.

- **failover-monitor uses the configured NetworkManager connection.**
  `routing.sh` read `NM_PRIMARY_CONNECTION`, while the config, the README and
  `config/failover.conf.example` set `PRIMARY_NM_CONNECTION`. With a
  connection named other than the interface (the documented `WAN-Primary`, for
  example), every metric change went to a connection called `eth0` and failed
  with `Failed to persist metric`, since v0.1.0. `PRIMARY_NM_CONNECTION` now
  wins; `NM_PRIMARY_CONNECTION` is still read if it is the only one set.

- **route-guardian's NetworkManager repairs reach the running connection.**
  The metric repair and the `ipv4.never-default=yes` repair on the backup in
  `check_networkmanager_configuration` go through `nm_set_property` as well,
  and so does the boot-time metric reset in `init_routing_state`.

- **Failover events record their duration.** No service wrote
  `/run/linux-dual-wan-failover/wan-state/last_failover_duration_ms`, which
  the collector reads for `actual_failover_duration_ms` and the
  `failover_actual_duration_*` metrics. `safe_route_change` now writes the time
  from its start to the release of the route lock, measured with
  `EPOCHREALTIME`. On the maintainer's router, where the internal predecessor
  of this code has written the file since September 2026, 158 recorded
  switches took between 97 ms and 1484 ms. With the duration present, the
  collector's existing alert for switches slower than 5 s can fire for the
  first time.

- **Failover events record failover-monitor's reason.** The reason column
  held the string `Score change: ...`, built by the collector itself.
  failover-monitor now writes the reason it switched for to
  `last_failover_reason` before `active_wan`, and the collector stores it
  (`score_based`, `critical_packet_loss`, `failback` and so on).

  The collector uses both files only when they are younger than 60 s
  (`FAILOVER_STATE_MAX_AGE`), so a switch that did not go through
  failover-monitor does not inherit the values of an earlier one; it then
  records `NULL` and the `Score change` text as before.

#### Documentation corrected against the code

- `docs/reference/metrics.md` named only the `event_type` label for
  `failover_actual_duration_*`; the collector also writes `from` and `to`. It
  now says what the duration covers and when it is missing, and what `reason`
  holds. `docs/explanation/state-file-ownership.md` and
  `docs/reference/architecture-overview.md` list the two new state files.

### Upgrade notes

- On an install that already ran failovers, the connection NetworkManager is
  running may still differ from its profile until the next failover or
  failback, which sets both. `nmcli device reapply <primary interface>` brings
  it in line at once; the measurement above used `nmcli device modify`, which
  takes the same reapply path.

## [0.15.2] - 2026-11-28: A fresh install writes wan_quality.prom, which the emergency failback depends on

On a Raspberry Pi 5 with Debian 13 and v0.15.1, the metrics collector logged
`[Errno 30] Read-only file system: '/var/lib/node_exporter'` with a traceback
on every WAN-quality export, every 30 s (reported in #5 by
[@ChristophKomenda](https://github.com/ChristophKomenda)). node_exporter was
not installed, so `/var/lib/node_exporter/textfile_collector` did not exist,
and the collector cannot create it: its unit runs under
`ProtectSystem=strict`, at least since 0.13.0. The impact goes further than
the Prometheus export: failover-monitor reads `wan_quality.prom`
from that directory for the end-to-end penalty in its scoring and for the
DNS values of the emergency failback. Without the file both stay off, and
nothing said so apart from the traceback.

### Fixed

- **`install.sh` creates the textfile directory when it is missing.** The
  new `ensure_textfile_dir` creates `/var/lib/node_exporter/textfile_collector`
  as `root:linux-dual-wan-failover` with mode `2775`, the step that
  `docs/reference/metrics.md` described as manual. An existing directory,
  such as node_exporter's own, keeps its owner and mode; if the collector
  user cannot write to it, `install.sh` prints a warning naming the
  consequence.

- **The collector warns once instead of logging a traceback every 30 s.**
  `_writable_textfile_dir()` in `failover-metrics-collector.py` checks the
  directory before each of the three exports (`wan_quality.prom`,
  `failover_duration.prom`, `dns_performance.prom`). The first miss logs one
  warning that names what stops working; later misses skip the export
  silently. The `mkdir` that could not succeed under the unit is gone.

- **`install.sh` warns about missing runtime commands.** `bc` is not
  installed on minimal Debian systems. Without it `test_wan_quality()` in
  `src/lib/network.sh` printed an empty `overall_score`, the collector
  rejected the JSON for every interface, and no `wan_quality.prom` was
  written even with the directory in place. `warn_missing_commands` checks
  `ip`, `ping`, `dig`, `curl`, `bc`, `jq` and `python3` and names the missing
  ones; the install continues.

- **failover-monitor's log lines name the configured interfaces.** The score
  labels were the literal strings `eth0` and `lte0` in 28 log and alert
  texts, so a `wlan0` backup appeared in the journal as `lte0`
  (`No failover: eth0=100 lte0=100`). They now print `PRIMARY_IFACE` and
  `BACKUP_IFACE`.

#### Documentation corrected against the code

- The Requirements table in `README.md` lists `bc` and `jq`, and names the
  Debian package for `dig` correctly (`bind9-dnsutils`, not `bind9-utils`).
  `docs/how-to/install-from-source.md` lists the runtime commands.

### Upgrade notes

- Re-run `install.sh`, then restart `failover-metrics-collector`: its unit
  only opens the textfile directory for writing if it exists when the unit
  starts.

## [0.15.1] - 2026-11-28: While failed over, a rate-limited repair no longer keeps the primary in front

A review of the route-guardian changes in 0.15.0 found two cases where the
new rules chose wrongly. Both are reproduced in unit tests that fail against
0.15.0 and pass now.

### Fixed

- **While failed over, a primary route ahead of the backup is removed even
  when the repair is rate-limited.** 0.15.0 moved the rate-limit check in
  `monitor_default_routes` in front of the delete, so a rate-limited repair
  left every primary route alone. That is right in normal operation, where
  deleting would leave the primary without a default route. While failed
  over it is not: a leftover primary route with metric 50 (from an emergency
  restore, or a reconnect after a failed `nmcli connection modify`) stayed in
  front of the backup (`BACKUP_METRIC`, 200) until the 60 s limit expired.
  0.14.0 deleted it in this case. The new `_rg_drop_primary_routes_ahead_of_backup`
  removes primary routes with a metric below `BACKUP_METRIC` without adding
  one; the regular repair adds the demoted route in the next allowed pass.
  It reads the state and the failover marker again under the route lock, so
  a failback that ran in the meantime keeps its metric-50 route.

- **Of two routes with the expected metric, the one via the known gateway
  stays.** `cleanup_interface_duplicate_routes` kept the first one. When a
  route via another gateway came first, the route via `DSL_GATEWAY` was
  deleted, and `monitor_default_routes` replaced it in the same pass, which
  also set the repair rate limit. Now the route via `DSL_GATEWAY` (or
  `LTE_GATEWAY` for the backup) is kept, else the first one with the expected
  metric.

## [0.15.0] - 2026-11-28: Gateways are found without configuration, and a failover keeps the demoted primary route

An install on a Raspberry Pi 5 with an iPhone hotspot as the backup WAN
showed two faults that v0.14.0 still has. The backup connection runs with
`ipv4.never-default=yes`, which route-guardian enforces; NetworkManager then
reports no `IP4.GATEWAY`, and with `BACKUP_GATEWAY` empty the three services
that change routes fell back to a documentation address. And while failed over, route-guardian's
duplicate cleanup deleted the demoted primary route. Both were reproduced in
the systemd test container against v0.14.0 and measured again after the
change. The DHCP options of a real lease cannot be produced there; unit tests
cover that part, and the reporter checked it against a live hotspot lease.

Reported, with first fixes, by @ChristophKomenda in #3 and #4. The same
reporter's test of v0.14.0 on that Pi (in #1) also found the three faults at
the end of the list below.

### Fixed

- **An empty `PRIMARY_GATEWAY` or `BACKUP_GATEWAY` no longer stands for a
  made-up gateway.** route-guardian, the emergency path of
  nmcli-failover-monitor and `emergency_restore_any_route` in `routing.sh`
  fell back to `192.0.2.1` and `192.0.2.10`. route-guardian therefore never
  recognised the real backup route (in the test container it treated the
  existing default route on `lte0` as missing) and pinged an address that
  does not exist. The emergency recovery in `routing.sh` used those addresses even
  with both gateways configured, because it read `DSL_GATEWAY` and
  `LTE_GATEWAY`, which only route-guardian sets; it could not restore a route
  unless the real gateway happened to be one of them. All
  three now share `src/lib/gateway.sh`: the interface's default route, then
  NetworkManager's `IP4.GATEWAY`, then the DHCP `routers` option.
  route-guardian repeats the lookup on every pass, so a new lease is followed.
  With no gateway known, no route is added and the log says why.

- **A backup with `ipv4.never-default=yes` has a gateway.**
  `get_gateway_from_nm` reads the `routers` option of the DHCP lease when
  `IP4.GATEWAY` is empty. It accepts both the pipe-separated and the
  line-per-option output of `nmcli` and only valid IPv4 addresses.

- **During a failover route-guardian keeps the demoted primary route.**
  `cleanup_interface_duplicate_routes` kept the lowest metric. With
  `active_wan` on the backup and both 50 and 500 on the primary, it deleted
  500 and put the failed primary back in front of the backup (measured in the
  test container). It now keeps the metric the current state expects
  (`get_expected_primary_metric`, `BACKUP_METRIC` for the backup), deletes
  nothing while that route is missing, takes the route lock only when an
  interface has more than one default route, and checks the failover marker
  again once it holds the lock. The `ROUTE_CLEANUP` alert is sent after the
  lock is released.

- **A rate-limited primary repair no longer removes the primary route.**
  `monitor_default_routes` deleted every default route of the primary and then
  let `add_missing_route` refuse the re-add because of the 60 s repair rate
  limit, which left the primary without a default route until the limit
  expired. The rate limit is now checked before anything is deleted.

- **The metrics collector reads a `failover.conf` that is closed to other
  users.** Since v0.14.0 the collector runs as `linux-dual-wan-failover`. A
  config with `root:root 0600` was unreadable for it, and it carried on with
  the default interface names (`lte0` instead of the configured backup) and a
  WAN-quality probe that failed with `Permission denied`. `install.sh` now
  gives such a file to the group `linux-dual-wan-failover` and adds group
  read (0600 becomes 0640) and says so; the other permission bits stay. The
  collector logs a warning at startup when it cannot read the file.

- **Empty `LAN_*` and `MGMT_*` settings no longer cause errors every pass.**
  `config.md` documents them as optional, empty meaning disabled, but
  route-guardian checked the empty subnets anyway and logged a failed repair
  of an empty interface for each of the two pairs on every pass (every 10 s
  with the default `ROUTE_GUARDIAN_CHECK_INTERVAL`). An empty pair is skipped
  now.

- **A `RUNTIME_DIR` line from an older config no longer raises a bash error
  in the orchestrator.** `failover-monitor.sh` made `RUNTIME_DIR` readonly
  before loading the config, so the legacy line hit a readonly variable
  instead of being ignored. The value was right either way; the error line in
  the journal is gone.

### Changed

- The emergency routes of `routing.sh` and nmcli-failover-monitor use
  `BACKUP_METRIC` instead of a fixed 200.

### Upgrade notes

- With `BACKUP_GATEWAY` empty, route-guardian could not add the backup
  default route before, because it looked for `192.0.2.10`. After the update
  it finds the real gateway and adds `default via <gateway> dev <backup>
  metric 200` when that route is missing, as the metric scheme intends. A
  setup that ran without a backup default route will have one after the
  first pass.
- `install.sh` changes the group of an existing `failover.conf` to
  `linux-dual-wan-failover` and adds group read when the collector cannot
  read the file, and prints the old and new owner and mode. Nothing changes
  for a file the collector can already read (the 0644 that `install.sh` has
  always created).
- route-guardian logs one `[GATEWAY]` line per interface when a gateway is
  first found or changes, and a warning when none is known.

## [0.14.0] - 2026-11-28: A fresh install runs under its own systemd units

An install of v0.13.0 on a Raspberry Pi 5 with Debian 13 showed that the
metrics collector did not start. The core units loaded `failover.conf`
through systemd's `EnvironmentFile=`, which does not parse shell syntax:
`LOG_DIR="${LOG_DIR:-/var/log/linux-dual-wan-failover}"` arrived as the
literal text, the collector built a relative path from it and crashed. The
same install, repeated in a container with systemd 257 (no network, dummy
`eth0` and `lte0`, set up with `install.sh`), showed that this was one of
several faults of the same kind: the units had never run a fresh install end
to end. Every fix below was measured there against v0.13.0 and again after
the change. Limits of that test: without internet access a route change ran
up to its verification step and was rolled back, and the Web-UI application
itself was not installed (only its unit and tmpfiles fragment).

Reported, with first fixes, by @ChristophKomenda in #1 and #2.

### Fixed

- **The metrics collector starts.** Besides the verbatim `LOG_DIR`, the unit
  ran with `DynamicUser=yes`: the random UID could not enter
  `/var/lib/linux-dual-wan-failover` (mode 0750, owned by root) and stopped
  with `PermissionError` on its RRD directory. The collector now runs as the
  system user `linux-dual-wan-failover` and keeps its events DB, RRD file and
  persistence file in its own `StateDirectory=` (`$STATE_DIRECTORY`,
  `/var/lib/linux-dual-wan-failover/failover-metrics-collector/`), the path
  `failover-web.service` and `trace-failover.sh` already read. The
  persistence file used to point into `wan-state/`, which the unit binds
  read-only.

- **route-guardian pauses between its passes.** Under `EnvironmentFile=`,
  `ROUTE_GUARDIAN_CHECK_INTERVAL=10  # seconds ...` set the value
  `10  # seconds ...`. `sleep` rejected it, and the main loop in
  `src/services/route-guardian.sh` ran without a pause: 38 `invalid time
  interval` errors in the first 30 s or so after start. The guardian now reads
  the config with bash before its defaults, so the interval is 10 s again.

- **The orchestrator's state reaches the services that read it.**
  `route-guardian`, the metrics collector, the Web-UI and the health check
  read `active_wan` and `connection_metrics` from
  `/run/linux-dual-wan-failover/wan-state/`. The orchestrator wrote them to
  `$STATE_DIR`, which was `/var/lib/linux-dual-wan-failover` in the example
  config, `/run/wan-state` as code default in `src/lib/common.sh` and
  `src/lib/event-id.sh`, and under `EnvironmentFile=` the literal guard
  expression, so `save_state` failed. Both defaults now point to the
  `wan-state/` directory, and the directory keeps its mode 2775 with group
  `wan-state`, which the Web-UI needs to drop `manual_action.json`.

- **The health-check timer no longer stops the orchestrator for good.**
  `failover-monitor-health-check.sh` looked for the PID file in the runtime
  directory, while `failover-monitor.sh` writes `/run/failover-monitor.pid`.
  Each run therefore restarted the orchestrator, and because the check unit
  had `Requires=failover-monitor.service`, systemd passed that restart back to
  the check, which ran again and restarted the orchestrator once more. About
  one second after a single manual start of the check, systemd hit the
  orchestrator's start limit and left it stopped. All three users of the PID
  file now use `/run/failover-monitor.pid`, the check unit orders itself with
  `After=` only, and the orchestrator unit drops its unused `PIDFile=`. With
  the fix, three runs over 13 minutes (two of them from the timer) reported
  `ok` and the orchestrator kept its PID.

- **Restarting route-guardian or nmcli-failover-monitor no longer wipes the
  orchestrator's state.** Three units declared
  `RuntimeDirectory=linux-dual-wan-failover`, and systemd removes such a
  directory when any of its units stops, even while another keeps running. A
  restart of `route-guardian` removed `wan-state/` underneath the running
  orchestrator. Only `failover-monitor.service` owns the directory now;
  `nmcli-failover-monitor.service` writes into it through
  `ReadWritePaths=-/run/linux-dual-wan-failover`.

- **Log files keep their owner.** systemd hands a `LogsDirectory=`
  recursively to the user of the unit that starts. `failover-web.service`
  (user `failover-web`) shared `/var/log/linux-dual-wan-failover` with the
  root services, so each start of the Web-UI handed every log file to
  `failover-web`, and the next start of a root service handed them all back to
  root, the Web-UI's own logs included. The Web-UI unit no longer declares the
  directory; its tmpfiles fragment creates it (root) and the two Web-UI log
  files (`failover-web`). The collector logs into its own
  `LogsDirectory=linux-dual-wan-failover/failover-metrics-collector`.

- **route-guardian starts without a "readonly variable" error.** It declared
  `LOG_FILE` readonly before `src/lib/common.sh` assigns it while setting up
  logging.

### Changed

- **The core services read `failover.conf` with bash instead of through
  `EnvironmentFile=`.** `load_failover_config()` in the new
  `src/lib/config.sh` sources the base config and then
  `failover-overrides.conf`. `failover-monitor`, the health check,
  `route-guardian` and `nmcli-failover-monitor` call it, the collector's bash
  subshells (WAN quality and alerts) source the file, and the five core units
  have no `EnvironmentFile=` any more. Operator values such as webhook URLs no
  longer show up in `/proc/<pid>/environ` of these services.
  `FAILOVER_CONF_PATH` and `FAILOVER_OVERRIDES_PATH` point it elsewhere.

- **`LOG_DIR`, `STATE_DIR` and `RUNTIME_DIR` are no longer configurable.**
  Every reader has these paths built in, so a different value only split
  writers from readers. A line in the config is ignored with a warning in the
  journal (`... is not configurable, ignoring ...`); a value from the
  environment still applies, which is what the tests use. The lines are gone
  from `config/failover.conf.example`.

- **The example configs keep to what bash and `EnvironmentFile=` read the
  same way.** The quota-provider units still load the file through
  `EnvironmentFile=`. Both examples now have one literal value per line,
  comments on their own line, and `DNS_TEST_METHOD=doh` instead of a guard
  expression. `tests/unit/test_config.bats` checks both files against these
  rules, together with the shared paths and the unit settings above.

- **The metrics collector runs as its own system user.** `install.sh` creates
  `linux-dual-wan-failover` (no login, no home), `failover-monitor.service`
  sets `/var/lib/linux-dual-wan-failover` to mode 0755 so the collector and
  the Web-UI can reach their subdirectories, and the collector unit opens
  `/var/lib/node_exporter/textfile_collector` for writing when it exists.

#### Documentation corrected against the code

- `docs/reference/config.md` said the systemd units set the directory
  variables; none did. It now has a section on the file format.
- `docs/reference/metrics.md` named a `PROM_TEXTFILE_DIR` override that the
  collector never read; the textfile path is fixed.
- `docs/how-to/debug-failover.md` and `docs/reference/architecture-overview.md`
  gave the PID file as `/run/linux-dual-wan-failover/failover-monitor.pid`.
- `docs/explanation/state-file-ownership.md` describes who owns the runtime
  directory, and that the locks under `/run` work only because the units set
  `ProtectKernelTunables=` or `ProtectControlGroups=`: with
  `ProtectSystem=strict` alone, `/run` is read-only in the service namespace
  (measured on systemd 252 and 257).

### Upgrade notes

- **An existing `failover.conf` keeps working without an edit.** Guard
  expressions and trailing comments are read as intended now. `LOG_DIR`,
  `STATE_DIR` and `RUNTIME_DIR` lines draw a warning on every start; delete
  them to silence it. If you run a quota-provider unit, rewrite lines with
  `${...}` or trailing comments anyway, because that unit still reads the file
  through `EnvironmentFile=`.
- **Run `install.sh` again** (with `--with-web-ui` if you use the Web-UI), then
  restart the services. It creates the collector's user, installs the changed
  units and reloads systemd; the Web-UI run also re-applies the tmpfiles
  fragment, which gives the Web-UI log files back to `failover-web`.
- **Leftovers you can delete:** `/var/lib/private/linux-dual-wan-failover/`
  and the symlink `/var/lib/linux-dual-wan-failover/metrics` (from
  `DynamicUser=yes`), and `/var/log/linux-dual-wan-failover/failover-metrics-collector.log`
  (the collector now logs into `failover-metrics-collector/`). With the
  v0.13.0 example config the collector did not start, so such an install has
  no events DB to migrate.
- **Prometheus textfiles need a writable directory.** The collector writes
  them as `linux-dual-wan-failover`; see `docs/reference/metrics.md`. Without
  them the orchestrator scores without the end-to-end penalty from
  `wan_quality.prom`, and the DNS-based emergency failback does not trigger.

## [0.13.0] - 2026-11-27: Manual failback no longer waits out the automatic cooldown

After a manual failback the primary WAN link dropped again about a minute
later, and the daemon switched to the backup on its own. That automatic path
back to the backup has no cooldown. Shortly afterwards the primary was fully
healthy again and the backup almost unusable (DNS lookups close to 1 s), yet
the 600 s `ANTI_FLAPPING_DELAY` rejected three manual failback attempts, and
the router stayed on the backup for 39 minutes. The long cooldown locked out
only the operator.

### Changed

- **Manual failback and force-failover from the Web-UI wait 60 s after the
  last switch instead of 600 s.** `perform_failover()` in
  `src/services/failover-monitor.sh` gives `manual_failback` and
  `manual_failover_force` their own branch with the new
  `MANUAL_ACTION_COOLDOWN` (default 60) and logs a suppressed request as
  "suppressed by manual-action cooldown". The automatic `failback` keeps
  `ANTI_FLAPPING_DELAY` (600 s). The 60 s catch a click right after a switch;
  repeated clicks are still capped by the Web-UI rate limit (one failback per
  60 s, one force-failover per 120 s per source IP).

- **The Web-UI's cooldown pre-check uses the same value as the daemon.**
  `_anti_flapping_remaining_seconds()` in `src/web/app.py` reads
  `MANUAL_ACTION_COOLDOWN` instead of `ANTI_FLAPPING_DELAY`, so the HTTP 409
  "cooldown" answer of `/api/failback` and `/api/force-failover` reports the
  remaining seconds of the 60 s window. `config/failover.conf.example`,
  `config/examples/dual-wan-dsl-lte.conf` and the docs name both cooldowns
  separately.

### Upgrade notes

- **Manual actions switch after 60 s on every install that does not set the
  new variable.** `install.sh` keeps an existing `failover.conf`, so the
  variable is absent after the update, and both the daemon and the Web-UI fall
  back to the default of 60 s. To keep the previous behaviour, add
  `MANUAL_ACTION_COOLDOWN=600` to `failover.conf` by hand. The Web-UI config
  editor does not list the variable, so it cannot be set from the dashboard.
- **Log filters need the new message.** A suppressed manual action now logs
  `manual_failback suppressed by manual-action cooldown` (or
  `manual_failover_force ...`) instead of `Failback suppressed by
  anti-flapping`. The automatic failback keeps the old message.

## [0.12.0] - 2026-10-03: route-guardian alerts reach the alerting plugin

Following up on the v0.11.0 findings showed that `route-guardian` had never
delivered an alert through the alerting plugin. It defined its own
`send_alert`, the function name every plugin provides. `send_notification()` in
`common.sh` loads the plugin only while no `send_alert` exists and then calls
`send_alert`, so with `ALERTING_BACKEND` set the plugin was never loaded and
each alert called back into the guardian: in a test unit, one alert produced
129 calls of `send_notification()` within 3 s and no delivery, and the chain
ran until the process was stopped. Every ERROR line the guardian logs starts
such an alert. With the default `ALERTING_BACKEND=none` nothing was sent and
nothing looped.

The alert path also relied on `sa_track_event`, `sa_resolve_event`,
`sa_get_downtime` and `sa_check_pending_events`, the API of a private library
that neither this repository nor bash-production-toolkit provides. On every
install, `DSL_ROUTE_MISSING` and `LTE_ROUTE_MISSING` died on the unset variable
`SA_EVENTS_DIR` before they reached delivery, every recovery alert was
suppressed, and the guardian loop logged "command not found" on every check
(10 s by default). Both defects date back to v0.1.0.

### Fixed

- **route-guardian alerts are delivered through the configured plugin.** The
  guardian's functions are now `rg_alert` and `rg_recovery_alert`; it no longer
  defines `send_alert` or `send_recovery_alert`, and delivery runs through
  `send_notification()` in the background. Measured with the webhook plugin:
  one alert, one POST. `CRITICAL` alert types go out at level critical,
  recoveries and completed repairs at info, everything else at warning.

- **Route-missing alerts and recoveries work without a private library.**
  `src/services/route-guardian.sh` keeps one marker file per open alert type
  under `<state>/alerts/events/`. An alert type is sent at most once per
  `ALERT_RATE_LIMIT_SECONDS` (default 300); repeats are logged instead. A
  recovery is sent only for an open event and reports the downtime since the
  first alert. Losing both default routes is one `BOTH_WANS_DOWN` alert at
  critical level, decided by checking the other route instead of reading marker
  files. A route that comes back without the guardian's repair (NetworkManager,
  failback) now also closes its event. There is no grace period any more: the
  first occurrence is alerted at once.

- **route-guardian can write its state files without the toolkit.**
  Without bash-production-toolkit it had no `sfu_write_file`, so the 30-minute
  cooldown of preventive alerts, the repair counters and the LTE state file were
  never written, and a preventive alert went out again on every check for as
  long as its condition lasted. The local
  fallback moved from `src/lib/routing.sh`, which only `failover-monitor`
  loads, to `src/lib/common.sh`.

- **nmcli-failover-monitor writes its own log file.** `LOG_FILE` was set after
  `common.sh` had already set its default, so the service wrote into
  `failover.log`. It now writes `nmcli-monitor.log`, as `trace-failover.sh`
  expects; for older lines in `failover.log` see the trace how-to.

- **The latency columns of the metrics collector hold measured values.**
  `failover-metrics-collector.py` filled the primary and backup latency of the
  RRD, of `failover_events` (`*_latency_before`) and of the metrics summary by
  parsing `Latency=` lines from `failover-enhanced.log`. No code in this
  repository writes that file or that line format, so the values were 0.0. They
  now come from the collector's own WAN-quality probe (every 30 s); a value is
  0.0 until the first probe of an interface succeeded, and 999.99 while no
  probe target answers.

- **The fallback `log_debug` returns 0 when debug output is off.** It returned
  1, which ended `set -e` callers.

### Added

- **A logrotate policy for the service logs:** `systemd/failover-services.logrotate`,
  installed by `install.sh` as `/etc/logrotate.d/linux-dual-wan-failover`.
  `failover.log`, `nmcli-monitor.log`, `route-guardian.log` and
  `route-guardian-alerts.log` rotate weekly or at 50 MB, eight compressed
  generations, by move (the loggers open the file per line). The collector's
  own log and the Web-UI logs keep their existing rotation. CI checks the
  policy with `logrotate -d`.

- **Tests for the guardian's alert path** (`tests/unit/test_route_guardian_alerts.bats`):
  no `send_alert` defined, `sfu_write_file` present without the toolkit, single
  delivery, rate limit, `BOTH_WANS_DOWN`, recovery with downtime. The guardian's
  state directory can be redirected for tests with `ROUTE_GUARDIAN_STATE_DIR`.

### Changed

- **The guardian no longer loads the toolkit's `smart-alerts.sh`**, and neither
  does `nmcli-failover-monitor`. Its API does not match the calls above, and it
  brings its own `send_alert`. The `send_mattermost_alert_lib` shim and the
  `load_mattermost_config` hook are gone with it.
- **`plugins/alerting/mattermost.sh` no longer looks for `send_mattermost_alert`**,
  a function bash-production-toolkit does not have. It always posts with `curl`.

#### Documentation corrected against the code

- **`docs/how-to/configure-mattermost.md`** added the webhook env file to
  `failover-monitor.service` only; `route-guardian` then had no webhook URL and
  dropped its alerts. Both units are now listed. The section on toolkit
  delegation is replaced by how often the guardian alerts.
- `ALERT_RATE_LIMIT_SECONDS` is listed in `config/failover.conf.example` and
  `docs/reference/config.md`, and `plugins/alerting/README.md` states that code
  sourcing `common.sh` must not define `send_alert`.

### Upgrade notes

- **With `ALERTING_BACKEND` set, route-guardian sends alerts for the first
  time.** Expect messages for missing routes, recoveries and NetworkManager
  issues, each type at most every `ALERT_RATE_LIMIT_SECONDS`. Make sure
  `route-guardian.service` reads the same webhook env file as
  `failover-monitor.service`.
- **`nmcli-monitor.log` appears** next to `failover.log`, which gets fewer
  lines in turn. Re-run `install.sh` or copy the logrotate policy by hand
  (see `docs/how-to/install-from-source.md`).
- **Grace-period settings of a private smart-alerts library have no effect.**
  Delayed alerting is gone; the rate limit replaces the deduplication.

## [0.11.0] - 2026-10-03: Log files and failover traces under bash-production-toolkit v3

bash-production-toolkit v3.0.0, released on 2026-10-03, reworked the output
channels of `logging.sh`. Log lines now go to stderr, which under systemd is the
journal with a real priority per line, and `LOG_FILE` is written only with
`LOG_TO_FILE=true`. With v0.10.1 on top of it, the service log files under
`/var/log/linux-dual-wan-failover/` stay empty: a test unit started with
`systemd-run` against v3.0.0 logged INFO, WARNING and ERROR at journal
priorities 6, 4 and 3 and created no file. `trace-failover.sh` reads nothing but
those files, so on such an install it finds no line for any Event-ID. The test
suite could not notice, because `tests/helpers.bash` unsets `TOOLKIT_LIB` and
every test ran the in-tree fallback logger.

Checking the trace with a made-up Event-ID showed that it had been mostly blind
before v3 as well. Since it shipped in v0.5.0, `trace-failover.sh` has looked
for the orchestrator's lines in `failover-enhanced.log` and for
`nmcli-failover-monitor`'s in `nmcli-monitor.log`. No code in this repository
writes either file: `common.sh` sets `LOG_FILE` to `failover.log` before
`nmcli-failover-monitor.sh` applies its own default, so both services write
`failover.log`. With toolkit v2 only the `route-guardian` lane could match;
without the toolkit, which means no files at all, none could.

### Fixed

- **The service log files are written again under toolkit v3.**
  `src/lib/common.sh` now sets `LOG_TO_FILE=true` before it sources the toolkit,
  so `failover.log` and `route-guardian.log` grow as they did under toolkit v2,
  which wrote them unconditionally. With toolkit v2 the variable has no effect.
  Without the toolkit there are still no files: the fallback logger writes to
  stderr, which systemd sends to the journal.

- **`trace-failover.sh` finds the lines of all three services.** Per service it
  now searches the journal first, selected by the unit's `SyslogIdentifier`
  (`nmcli-failover-monitor`, `failover-monitor`, `route-guardian`), and falls
  back to the service's log file when the journal has no hit. The orchestrator's
  file is now `failover.log`. A `Sources:` line names where each lane came from.
  From the journal, `nmcli-failover-monitor`'s lines are attributed to it; from
  the file they appear in the `[monitor]` lane, since that service shares
  `failover.log`. Reading the system journal needs root or the `adm` or
  `systemd-journal` group; without it the tool uses the files only, as before.

- **An Event-ID no longer matches a longer one with the same prefix.** The grep
  for `FAILOVER_EVENT_ID=123_45` also returned the lines of `123_456`; the match
  now requires a non-digit or the end of the line after the ID.

- **The waterfall is sorted by time in every locale.** `show_log_waterfall`
  sorted on the text after the lane tag, including the padding spaces, which
  differ per tag. Under the C locale that grouped the lines by service instead
  of by timestamp. The sort now skips leading blanks and runs with `LC_ALL=C`.

- **A SIGHUP no longer takes `route-guardian`'s logging out of the journal.**
  `handle_sighup` ran `exec 1>>"$LOG_FILE" 2>&1` to "reopen the log after
  rotation". That moved the daemon's stdout and stderr, which are the journal,
  into the file; under toolkit v3 every later line then went to the file twice,
  once with its `<6>[INFO]` journal prefix, and nothing more reached the journal
  until a restart. Nothing needs reopening, because the loggers open the file for
  every line, and nothing in this repository sends the signal. The handler now
  only logs, and stays installed so a stray SIGHUP does not end the daemon.

- **`src/tools/trace-failover.sh` is executable in the repository.** The README
  and the how-to run it as `src/tools/trace-failover.sh`, which failed with
  "Permission denied" on a fresh clone; `install.sh` already installed it 0755.

### Added

- **A test that loads the real toolkit.** `tests/unit/test_toolkit_logging.bats`
  sources `common.sh` against the toolkit named by `TOOLKIT_TEST_LIB` and checks
  that stdout stays clean, the lines reach stderr, `LOG_FILE` is written by
  default and not with `LOG_TO_FILE=false`, sourcing sets no EXIT trap, and
  `trace-failover.sh` finds an Event-ID the toolkit wrote. Without
  `TOOLKIT_TEST_LIB` the tests are skipped. The CI `bats` job clones the toolkit
  at tag `v3.0.0` and fails if the tag no longer points at commit `e998d5c`.
  Against the v0.10.1 `common.sh` two of the seven tests fail.

- **Tests for `trace-failover.sh`** (`tests/unit/test_trace_failover.bats`)
  with a stubbed `journalctl`: lane attribution and order, the prefix match,
  the file fallback, the journal winning over the file, and a malformed ID.

### Changed

- **Dead `LOG_TO_JOURNAL` assignments are gone** from `common.sh`,
  `nmcli-failover-monitor.sh`, `route-guardian.sh` and `tests/helpers.bash`.
  Toolkit v2 defaulted it to false, and v3 removed the variable; set to true,
  v3 prints a one-time warning.

#### Documentation corrected against the code

- **Comments that described toolkit v2 as the only case** now describe both
  versions and the fallback logger: the logging block in `common.sh` ("stdout is
  the only path into the journal"), the `LOG_TO_STDOUT=false` exports in
  `nmcli-failover-monitor.sh` and `route-guardian.sh`, and the
  `route-guardian.sh` signal section, which relied on an EXIT trap from
  `logging.sh` that v3 sets only with `LOG_PERFORMANCE=true`.
- **`docs/how-to/trace-failover.md`** said the daemons write `FAILOVER_EVENT_ID`
  to their file logs without the toolkit; without it they write no files. It
  now has a table of which logger writes where, journal commands for the manual
  trace, the corrected file names, and the attribution limit above.
- **`docs/reference/config.md`** documents `LOG_TO_FILE` (new "Note on
  `LOG_TO_FILE`"), `config/failover.conf.example` lists it commented out, and
  `docs/how-to/install-from-source.md` notes that toolkit v3 needs Bash 4.2+.

### Upgrade notes

- **With toolkit v3, `failover.log` and `route-guardian.log` grow again.** They
  stopped when the toolkit was upgraded to v3; with toolkit v2 nothing changes.
  The project ships no logrotate policy for these files. Rotation by move is
  safe, since the loggers open the file per line. To keep the journal only, set
  `LOG_TO_FILE=false` in `/etc/linux-dual-wan-failover/failover.conf`.
- **Under toolkit v3, `nmcli-failover-monitor` and `route-guardian` log to the
  journal** even though both export `LOG_TO_STDOUT=false`, which v3 ignores
  under systemd. With v2 their `log_*` lines went only to the files, so
  `journalctl -u route-guardian` shows more than it used to.

## [0.10.1] - 2026-09-28: Failover time as measured in production, not as designed

The README promised "Sub-10s WAN failover" and a typical failover latency of
4 to 6 s. Neither number was ever measured. 4 to 6 s is the design of the
link-down path (the link drops and `nmcli-failover-monitor` confirms it within
its five-second window), and the 60 to 90 s quoted for polling is five failed
checks times 15 s, computed. Measured on the production deployment, from the
last healthy check to a verified route over the backup, the median is under a
minute and the longest outage took 90 s (43 outages since May 2026, taken from
the monitor log). The time goes into detection. The DSL modem there keeps its
Ethernet link up when the line behind it fails, so there is no link-down event
and the scoring loop has to notice the outage itself; 42 of the 43 outages were
detected that way.

Documentation, comments and tests only. No code path, configuration or on-disk
format changed.

#### Documentation corrected against production measurements

- **The headline and the comparison table no longer claim a failover time
  nobody measured.** "Sub-10s WAN failover" in the README headline,
  "4 to 6 s (event-driven)" in the comparison table, and the two "Typical
  failover latency" rows under Real-World Results (4 to 6 s event path, 60 to
  90 s polling) are replaced by the measured value: median under 1 min, longest
  90 s, 43 outages since May 2026. The end of an outage is the log line
  "Route change successful and verified", which `verify_route_change` writes
  only once `ip route get` points at the backup and a ping bound to the backup
  reaches the internet. The route change itself stays listed on its own, at
  under 1 s. "Under a minute" holds for the median, not for every outage. The
  v0.9.7 section below calls the 4 to 6 s "measured"; that was wrong, and it is
  corrected here rather than in that section.

- **The README no longer says established connections survive the switch.**
  The daemon changes the route metric only and has no conntrack handling, and
  the public address changes with the route. `docs/explanation/why-event-driven.md`
  said a TCP connection with data in flight "will likely survive"; it now says
  established connections do not carry over.

- **The event count now counts switches to the backup.** "447 failover events"
  counted failovers and failbacks separately. The README now lists at least 347
  switches to the backup between August 2025 and September 2026, taken from the
  event DB. "At least", because the metrics collector missed at least two
  switches in February 2026.

- **The link-down path is described the way it runs.** `why-event-driven.md`
  presented "Total: ~5 seconds" as a result; it is the design. `failover-monitor`
  picks up the SIGUSR1 flag only at the start of its next loop iteration and
  re-scores both interfaces before it switches, so a signal that arrives during
  a check round waits for that round to finish. `architecture-overview.md`
  ("Sub-second on event", "sub-5-second reaction"), the gate table in
  `safe-failover-testing.md`, `install-from-source.md` ("~5 s to ~15 s" without
  NetworkManager) and the header comments of `nmcli-failover-monitor.sh`,
  `failover-monitor.sh` and `src/lib/event-id.sh` now describe that sequence
  instead of a sub-second or five-second figure. The `event-id.sh` comment
  justified the 45 s `FAILOVER_EVENT_ID_PENDING_MAX_AGE` with "sub-second"
  processing; the window still covers the up to about 25 s measured from signal
  to route change.

- **The quickstart promised a failback after five minutes of stable DSL.**
  Failback is gated by `MIN_STABLE_DURATION` (900 s) and `MIN_BACKUP_TIME`
  (3600 s), so on the normal path the box stays on the backup for at least an
  hour. The tutorial now says so, and its diagram and first paragraph drop the
  "in <5 s" and "within ~5 seconds".

### Changed (tests)

- **A quota-provider test that CI skipped on every run now runs.**
  `custom-template: produces a valid snapshot` in
  `tests/unit/test_quota_schema.bats` required the template to be executable,
  but `plugins/quota-providers/custom-template/collect-quota.sh` ships as 0644
  on purpose, since users copy it before scheduling it. The test now runs the
  template through `bash`, parses the snapshot as JSON instead of grepping for
  field names, and checks that no temp file is left beside it.

- **The web-UI integration tests read the CSRF cookie through the public
  test-client API.** Four helpers in `src/web/tests/integration/` read
  `client._cookies`, a private Werkzeug attribute; they now call
  `client.get_cookie()`.

- **pytest against a too-old Flask stops with one clear message.** With a
  distro Flask below the `requirements.txt` floor (Debian 12 ships 2.2), 27
  tests failed on the test-client cookie API and read like regressions.
  `src/web/tests/conftest.py` now checks Flask and Werkzeug against 3.1 and
  exits with a usage error that names the installed version and the venv
  command.

## [0.10.0] - 2026-09-23: The quota that a score cap never enforced

A score cap is not a quota limit. With the backup link at 96-99 % of its
quota, the carrier pre-check still failed over, because it only asked for
`score > 0` and the 96 % tier caps to 10. And no cap ever stops the kernel:
it keeps the backup default route, and when the primary loses carrier it
routes over the backup without any failover decision. This release enforces
the quota where the traffic actually flows.

### Added

- **Quota hard block (opt-in, `QUOTA_HARD_BLOCK=true`).** New
  `src/services/quota-hard-block.sh`, run as root by `quota-hard-block.timer`.
  Once the quota snapshot reaches `QUOTA_HARD_BLOCK_PCT` (default 99), it
  loads the nftables table `inet ldwf_quota_block`, which drops every packet
  leaving via `BACKUP_IFACE` except to `QUOTA_HARD_BLOCK_ALLOW` and the DHCP
  broadcast. The state is a self-contained nftables script under
  `/var/lib/linux-dual-wan-failover-quota-block/`; an `include` of that
  directory in `/etc/nftables.conf` keeps the block across reboots and
  reloads. Lifting requires a fresh snapshot below the threshold that looks
  like a new billing cycle; stale or missing snapshots never lift it.
- **All paths honour the block.** `failover-monitor` refuses every switch to
  the backup (gate in `perform_failover`, covering score-based, carrier
  pre-check, instant-event and manual-force paths) and switches back at once
  if it is on the backup (`quota_block_failback`, bypassing
  `MIN_BACKUP_TIME`). `nmcli-failover-monitor` skips its emergency route
  switch. The web UI shows a banner, reports `quota_hard_block` in
  `/api/state` and answers `POST /api/force-failover` with
  `409 quota_hard_block`. The "failover blocked" alert repeats at most every
  `QUOTA_BLOCK_NOTIFY_INTERVAL` seconds (default 3600).
- **`billing_cycle_days_left` in the quota snapshot** (optional schema field,
  written by the `netgear-lm1200` provider). The block drops the keepalive
  traffic that would otherwise lift the counter above 0 after a reset; a
  rising days-left value is how it still recognises the new cycle.

### Changed

- **The carrier pre-check checks the hard block** in addition to
  `score > 0`, which alone let the 96 % tier through.
- **`_backup_quota_cap` returns 0 while the block is active**, regardless of
  snapshot age, and already at `QUOTA_HARD_BLOCK_PCT` when the block is
  enabled (second floor if the enforcer fails).
- `failover-monitor` reads carrier state from `SYS_CLASS_NET`
  (default `/sys/class/net`), so the carrier paths are testable.

### Fixed

- **Without the logging toolkit, 27 log calls were "command not found".**
  The in-tree fallback logger in `common.sh` defined only `log_info`,
  `log_warning`, `log_error` and `log_debug`, while the services also call
  `log_notice`, `log_critical` and the `log_*_structured` variants, among
  them the "Failover completed" and route-change lines. Each such call
  returned 127 and the line was lost. The fallback now defines all of them
  (structured fields are appended to the message) and fills in single
  functions a partial toolkit may lack.

### Removed

- **Last-resort failover** (`LAST_RESORT_ENABLED`,
  `LAST_RESORT_PRIMARY_THRESHOLD`, `LAST_RESORT_COOLDOWN`,
  `is_last_resort_failover_needed`, `_backup_quota_exhausted`). It traded a
  known outage for an overage bill; nobody wants the bill.

### Upgrade notes

- If your `failover.conf` sets `LAST_RESORT_ENABLED=true`, that setting is
  now ignored: with an exhausted quota the backup stays unused.
  Remove the three `LAST_RESORT_*` lines.
- The hard block is off by default. To use it: set `QUOTA_HARD_BLOCK=true`
  and `QUOTA_HARD_BLOCK_ALLOW` (your modem's LAN, e.g. `192.168.0.0/24` for an
  LM1200), enable `quota-hard-block.timer`, and add the include line to
  `/etc/nftables.conf` (see `docs/how-to/configure-quota-tracking.md`).

## [0.9.8] - 2026-08-29: The failback nobody waited long enough for

`safe-failover-testing.md` had not been touched since v0.3.0 while
`failover-monitor.sh` and `routing.sh` moved through eight releases. The
runbook still promised a failback "within 5 minutes", quoted log lines the
daemon does not emit, and closed with a reset recipe that does the opposite of
what it claims. Anyone following it would conclude their failback was broken
about 55 minutes before it was due.

Documentation only. No code, configuration or on-disk format changed.

#### Documentation corrected against the code

- **The runbook told operators to expect a failback in five minutes; the
  daemon will not consider one for an hour.** It named only
  `RECOVERY_THRESHOLD` x `CHECK_INTERVAL` (about 5 min) and omitted the two
  gates that dominate: `MIN_BACKUP_TIME` (3600 s) and `MIN_STABLE_DURATION`
  (900 s), both enforced in `is_failback_needed()`. The document now opens with
  a table of all four gates, states that they are cumulative, and quotes the
  suppression line the daemon logs each round
  ("Failback suppressed by MIN_BACKUP_TIME") so the wait is recognisable as the
  system working. A new section shows how to lower the two time gates for the
  duration of a test, and how to put them back.

- **Its "reset after testing" recipe does the opposite of what it says.** It
  called `systemctl restart failover-monitor route-guardian` a "hard-reset all
  routes to the example-config baseline". The daemon deliberately re-reads the
  active WAN from the kernel routing table on startup, precisely so a restart
  during an in-flight failover does not reset the demoted metric. After a test
  you stay on the backup. The section now says so and gives three real ways
  back: wait for the failback, request a manual one through the Web-UI, or
  restore the metric by hand.

- **Three quoted log lines did not exist.** "USR1 received: instant failover",
  "Failover triggered: eth0 -> lte0" and "Recovery threshold reached: eth0
  stable" were paraphrases. The actual strings are
  "USR1 signal received - processing instant failover check",
  "Failover triggered: eth0=<score>, lte0=<score> (delta >20, ...)" and, on the
  failback side, "Stability requirements met: ..." followed by
  "PREFER PRIMARY: ...". A runbook whose grep patterns do not match is worse
  than one that quotes nothing.

- **The PID file it named is not the one the daemon writes.**
  `failover-monitor.sh` writes `/run/failover-monitor.pid`, which is also what
  `nmcli-failover-monitor` reads before signalling. The runbook pointed at
  `/run/linux-dual-wan-failover/failover-monitor.pid`, following the `PIDFile=`
  directive in the unit rather than the code. It now names the file the daemon
  writes and prefers `systemctl show -p MainPID` for the liveness check. The
  divergence between unit, code and the remaining documents is a separate open
  finding, not fixed here.

- **The score-collapse trigger worked, but for reasons the document got
  wrong.** It presented blocking the four `CHECK_IPS` as an unexplained recipe.
  The score is a sum of four probes of 25 points each, and blocking those four
  addresses removes two of them at once, because the DoH resolvers sit at
  8.8.8.8 and 1.1.1.1. The result is 50, just under the threshold of 60. The
  document now shows that arithmetic, because it also shows the failure mode:
  with `CHECK_IPS` that exclude the DoH addresses, the total is 75 and nothing
  happens. The cleanup advice changed too: a dedicated `inet failover_test`
  table instead of `nft flush ruleset`, which took out every other rule on the
  box.

- **The README described a scoring loop the daemon does not run.** It listed
  "latency, packet loss, DNS time, gateway reachability". The active path is
  `calculate_interface_score()` in `performance.sh`: `CHECK_IPS` reachability
  (0 to 25, proportional) plus DNS-over-HTTPS, gateway ping and HTTP fetch
  (25 each), then the cellular bonus, the end-to-end penalty and the backup
  quota cap. The weighted 40/30/30 variant in `network.sh` reads like the real
  formula and is not: nothing calls `calculate_weighted_score()`. The README
  now summarises the four probes and points at
  `docs/reference/scoring.md`, which had it right all along.

## [0.9.7] - 2026-08-29: The README measured against the code

The detailed documentation under `docs/` has been kept honest release by
release. The README had not: it still described the failback design of v0.8.x,
three timings that no code path produces, and a Web-UI security posture that
listed every defence except the missing one. This section is the result of
reading it line by line against `src/`, the way `docs/explanation/` was read in
v0.9.1 and v0.9.3.

Documentation only. No code, configuration or on-disk format changed.

#### Documentation corrected against the code

- **The README told operators to wait for a primary score above 80 that the
  daemon never checks.** Its "Asymmetric thresholds prevent flapping" section
  described a 20-point hysteresis gap: fail over below 60, fail back above 80.

  That path was removed in v0.4.0. It required a primary score above 90 while
  the `MIN_FAILBACK_SCORE` gate above it already returned for every score of 60
  or more, so it was unreachable before it was deleted. Failback is governed by
  `RECOVERY_THRESHOLD` (20), `MIN_BACKUP_TIME` (3600 s), `MIN_STABLE_DURATION`
  (900 s) and `MIN_FAILBACK_SCORE` (60), which the section now lists as a table
  of gates.

  `docs/explanation/anti-flapping.md` was corrected in that same release and has
  described the time-domain gates correctly ever since. The README kept the
  score-domain version through the fifteen tags that followed, so anyone
  debugging a failback that would not fire had two documents in front of them
  and no way to tell which one the daemon agreed with.

- **Three timing claims were faster than the code that produces them.** Event
  detection was described as having "confirmed the link is really down" within
  500 ms. 500 ms is the poll interval of `wait_for_link_down()` in
  `nmcli-failover-monitor.sh`, which polls against a five-second timeout and
  writes the event off as a false alarm if the link returns first.
  `route-guardian` was said to delete duplicate routes "within one second of
  them appearing"; it sweeps once per `ROUTE_GUARDIAN_CHECK_INTERVAL` (10 s by
  default) and removes what it finds in that same pass. The comparison table
  claimed a failover time of under 5 s while the results table two sections
  below reported the measured 4 to 6 s.

- **The Web-UI section listed the dashboard's defences and omitted that it has
  no login.** It enumerated the CSRF check, the rate limit and the audit log,
  which reads as a security posture rather than as what it is: defence in depth
  behind a perimeter the reverse proxy has to provide. The section now states
  that there is no authentication, that the proxy is the boundary, and what to
  terminate there when the deployment is not a trusted LAN. The reasoning was
  already written down in `docs/explanation/web-ui-architecture.md`; the README
  simply never pointed at it. The rate limit was also given as a flat
  "1 / 60 s per source-IP": the buckets are per (endpoint, source IP) and run
  from 10 s on `/api/diag` to 300 s on a monitor restart.

- **Production runtime was stated twice with numbers that contradicted each
  other.** "8+ months" appeared in the introduction and the compatibility
  table, against "12 months (Aug 2025 to Aug 2026)" in the results table. All
  three now derive from the August 2025 start date.

- **The comparison table treated pfSense and UniFi as one closed product.**
  pfSense CE is Apache-2.0 and mwan3 is shell rather than the kernel-tied C the
  table claimed. The failover-time row also mixed one measured column with
  three taken from other projects' documentation without saying so; a sentence
  above the table now says which is which.

#### Editorial

- **Typography and repetition.** Em-dashes, en-dashes, arrows and the
  multiplication sign are gone from the prose, bringing the README in line with
  the changelog convention adopted in v0.9.2. The ASCII-art diagram keeps its
  box-drawing characters, which that convention exempts. Removed with them: the
  maintained `~12.5 kLOC` figure, the "~3x higher" failback failure rate that
  named no counting basis, a duplicated hardware description, and the second of
  two "contributions welcome" closings. The two plugin directory listings now
  show what those directories actually contain.

## [0.9.6] - 2026-08-28: Release titles come from the changelog headings

Every published release carries a headline in its title, but no changelog
heading did. The titles were typed by hand at `gh release create` and existed
only on GitHub, so a corrected section left its title untouched, and nothing in
the repository recorded what the title was supposed to say. The headlines are
now part of the headings they belong to, and a `release.yml` reads them from
there.

Documentation and CI only. No code, configuration or on-disk format changed.

### Added

- **Pushing a version tag publishes the release.** `.github/workflows/release.yml`
  cuts the changelog section for the tag, uses it as the body, and takes the
  title from the same heading, so the two can no longer disagree. It refuses to
  publish when the section is empty, warns in the workflow log when a heading
  carries no headline instead of quietly falling back to the bare tag name, and
  stops at the link-reference block so the oldest section does not paste those
  links into its body.
- **A tag whose number the `VERSION` file does not carry fails the workflow.**
  `VERSION` has been the single source for the running version since 0.7.1;
  the check runs before the release is cut, so a mismatch stops the publication
  rather than shipping a release that reports the previous version at runtime.

### Changed

- **Each section heading carries the headline of its release.** The form is
  `## [X.Y.Z] - YYYY-MM-DD: <headline>`. The headlines are the ones already
  published on the release pages, moved into the repository unchanged; none was
  invented for this release.
- **The 0.7.1 section sits above 0.7.0**, where its date places it. It was the
  only section out of order.

### Upgrade notes

Nothing to do. This release changes changelog text and adds a workflow.

## [0.9.5] - 2026-08-27: Editorial sections state what holds, not how much did not

A release page says what now holds. How long something was wrong and how many
statements a check did not survive address the maintainer, not the reader, and
they push the corrections themselves into the background. The rule this project
follows now is that the tally stays out of the release page and its title, while
every correction keeps its own entry, with its effect and its anchor in the code.

Documentation only. No code, configuration or on-disk format changed.

### Changed

- **The editorial sections open with what was put right, not with a count of
  what was wrong.** The introduction to 0.9.3 no longer carries the number of
  corrected statements or the observation that earlier passes had missed them,
  its entry on code anchors no longer reports how many entries carried one
  before, and the 0.9.2 note about the comparison links drops the aside on where
  the omission came from. Every individual correction stays exactly where it
  was, with its effect and its file, function or tag reference.

- **The published title of v0.9.3 names the pass, not its yield.** It carried a
  count of corrected facts, which made the tally the first thing a visitor read
  in the release list and on the release page. The title now reads
  `v0.9.3: Entries lead with the effect`.

### Upgrade notes

Nothing to do. This release changes changelog text and one release title.

## [0.9.4] - 2026-08-27: Threat-model note no longer names a private repo

Documentation only. One sentence in the web-UI architecture document named a
private predecessor repository by name, which told the reader where a document
they cannot open used to live.

### Fixed

- **A public document no longer points readers at a repository they cannot
  reach.** The threat-model section of
  `docs/explanation/web-ui-architecture.md` named the private predecessor
  repository as the place where the full model lived. It now says the model was
  developed in a predecessor project and is not public: the same information
  without the dead end, and without publishing the name of a repository nobody
  outside can open. The eight scenarios and their mitigations are unchanged,
  and the table below that sentence still carries the ones that matter here.

## [0.9.3] - 2026-08-27: Entries lead with the effect

A second editorial pass, this time against a written style guide rather than by
feel. 0.9.2 had removed the typographic clutter; this one changes what the
sentences say first. It also corrects statements of fact where the code
contradicted them; they are listed below.

The rules now live outside this repo and apply to all of them. They were settled
after reading Common Changelog, the Kubernetes release-notes guide and Keep a
Changelog, and after an external review of a sample section.

### Fixed

#### Statements corrected against the code

- **The 0.7.0 entry claimed four log calls where the code had one.** It read
  "All four of its `log` calls wrote to stdout". Counting them in
  `git show v0.6.0:src/lib/network.sh` gives exactly one, in the branch that
  runs when `get_gateway()` finds no default route. The rewritten entry names
  that branch as the condition, because the failure needed it: the warning line
  and the fallback JSON went to the same stream, and the collector's
  `json.loads()` then saw the warning first.

- **The same entry overstated who was affected.** It implied the failure applied
  wherever `LOG_TO_STDOUT` was active, which is the default. It applied only to
  an interface with no default route. The entry now says so.

### Changed

- **Entries lead with what changed for the operator, not with what changed in
  the code.** The bold first sentence of each entry now states the effect and the
  paragraph below it gives the cause; previously many entries opened with a
  function name and left the consequence to the reader. The clearest case is the
  0.4.0 emergency-recovery entry, which used to begin "Emergency route recovery
  was a silent no-op" and now begins "Emergency route recovery always ended at
  'Could not restore any route'".

- **Tense follows what is being described.** Past tense for what went wrong,
  present tense for what now holds, instead of forcing both into one form.

- **Entries about code name a place in the code.** A file, a function or a config
  variable, with public names before internal ones, so a claim can be checked
  against the source.

- **Three entries in 0.5.0 and 0.2.0 that were bare identifiers got a sentence.**
  "`event_id` column" and "`src/lib/event-id.sh`" said what was added but not
  what it did.

- **The 0.7.0 entry about the metrics collector was folded into the entry above
  it.** It described a defect that existed and was fixed within the same release,
  so measured against 0.6.0 there was nothing to report. New rule: an entry
  describes a difference from the last published tag.

- **New behaviour states its limits.** 0.7.0 now says what happens when no
  `CHECK_IPS` address answers (sentinel values, no fallback to the gateway) and
  gives the `PING_TIMEOUT` default that makes its 50-second worst case add up.

### Upgrade notes

Nothing to do. No code, configuration, on-disk format or documentation outside
`CHANGELOG.md` changed in this release, and all 16 GitHub release bodies were
re-published from the rewritten sections.

## [0.9.2] - 2026-08-27: Changelog and release notes rewritten for readability

Editorial pass over the changelog and every GitHub release. No code, config or
documentation outside this file changed.

### Changed

- **Every changelog entry was rewritten for readability.** The em dash had been
  standing in for colons, parentheses, causal clauses and mid-sentence asides,
  often several times in one paragraph, so a reader had to guess which function
  was meant each time. All of them are gone, along with the remaining
  typographic characters (en dashes, ellipses, arrows), leaving plain ASCII.
  Long sentences were split and passages that restated the preceding line were
  cut. Every measured number, file path, function name and threshold is
  unchanged: this is a rewording, not a revision of the record.

- **Section headings use `## [X.Y.Z] - YYYY-MM-DD`** with a plain hyphen,
  matching the Keep a Changelog examples. They previously used an em dash.

- **All 15 GitHub releases were re-published from the rewritten sections,**
  restoring the convention that a release body is its changelog section
  verbatim. Release titles changed from `vX.Y.Z - Headline` to `vX.Y.Z:
  Headline`, and the two releases that carried no headline at all (0.1.0 and
  0.1.1) got one. The v0.1.0 release had an empty body and now carries its
  section.

  Two releases keep hand-written bodies for reasons that predate this pass:
  v0.2.1 has no changelog section of its own by design, since the feature is
  documented under 0.2.0, and v0.5.1 keeps its note about having been published
  retroactively.

### Fixed

- **The comparison links at the foot of the file skipped 0.9.1.**
  `[Unreleased]` still pointed at `v0.9.0...HEAD` and no `[0.9.1]` line existed.

## [0.9.1] - 2026-08-27: The failback stability window does not survive a dip

Documentation only. An audit of the anti-flapping docs against the code found
that `STABILITY_RESET_THRESHOLD` does not do what the comments, the prose and
the web UI all said it did: it never affects when failback happens. The daemon
behaves exactly as before. Only the descriptions change, and they were wrong in
a way that would have sent an operator tuning the wrong knob mid-incident.

### Fixed

#### Documentation corrected against the code

- **Tuning `STABILITY_RESET_THRESHOLD` never changed when failback happened.**
  The docs described a two-tier design in which scores between the reset
  threshold (50) and `FAILOVER_THRESHOLD_DOWN` (60) kept the failback stability
  window open, so a borderline dip would not cost the primary its accumulated
  stability.

  The code never worked that way. Any round in which the primary scores below 60
  zeroes `consecutive_recoveries`, and that counter is the first gate in
  `is_failback_needed()`. It has to climb back to `RECOVERY_THRESHOLD` (20)
  before the stability window is read at all. Once the primary recovers, the
  window restarts from that moment whatever the threshold did. All the threshold
  decides is whether a warning gets logged.

  The real behaviour is stricter than the old description, since the window
  restarts after every dip below 60 rather than only below 50. That is the safe
  direction, which is why this is documented instead of "fixed": making the
  window genuinely survive a dip would shorten the stability actually required
  before returning to the primary. Corrected in
  `docs/explanation/anti-flapping.md`, in the comment block in
  `failover-monitor.sh`, and in the field description in `config_reader.py` that
  the web UI shows next to the input. The "what not to touch" list now points at
  `MIN_STABLE_DURATION`, which does change failback timing.

- **The journal told operators the stability window survived a dip.** The
  per-round debug line printed `window_kept=yes` whenever the primary scored
  between 50 and 59, which is the one thing that is not true. The field is now
  `reset_warning=` and reports what the comparison actually decides. Log text
  only; no gating or state transition is affected.

- **A code comment still promised a 15-minute emergency cooldown.** The
  preconditions block for `is_emergency_failback_needed()` said `(15min)` while
  `EMERGENCY_FAILBACK_COOLDOWN` has defaulted to 3600 seconds since 0.6.0, which
  raised it from 900. It was the last place in the repo still saying 900. The
  same block now states `EMERGENCY_FAILBACK_DEGRADED_CHECKS` in the unit it
  counts (fresh collector readings, not poll intervals) and gives
  `EMERGENCY_FAILBACK_MIN_BACKUP_TIME` its default of 1800 seconds.

## [0.9.0] - 2026-08-25: Failback guard, dead code removed, restart button

Code quality: one bug fix, dead code removed, some DRY work across the Bash
daemons and the Flask web UI. The only new feature is a restart-monitor button.

### Fixed

- **A service restart could let failback happen immediately.**
  `is_failback_needed()` defaulted `failover_to_backup_time` to `0` when the
  state file was gone, which made "time on backup" the seconds since the Unix
  epoch and satisfied `MIN_BACKUP_TIME` on the spot. The sister function
  `is_emergency_failback_needed()` already guarded against this. Both now share
  the same "unknown means block" logic.

- **`is_numeric()` accepted or rejected trailing dots depending on which file
  was sourced last.** Two definitions coexisted, one in `common.sh` and one in
  `network.sh`, with different semantics. Unified into a single definition in
  `common.sh`.

- **A `chmod` failure was reported as an unset `STATE_FILE`.**
  `[[ ... ]] && { mkdir; chmod; } || log_warning` fires the warning branch when
  anything inside the group fails, not only when the test fails (SC2015).
  Replaced with a plain `if/then/else`.

### Added

- **Restarting the monitor no longer requires an SSH session.**
  `POST /api/restart-monitor` with rate limiting (one call per 5 minutes), CSRF
  protection and audit logging, plus a dashboard button. Replaces the previous
  "run `systemctl` on the CLI" instruction.

### Removed

- **The cache framework had never cached anything.** Its functions
  (`cached_ping`, `init_cache_structures`, `invalidate_cache` and the rest) ran
  inside `$(...)` subshells, so every write to the in-memory cache was discarded
  when the subshell exited. Verified in production: a permanent "0% hit rate
  (0/0), 0 entries". Callers now use `perform_ping_test` directly, and
  `performance.sh` lost 349 lines.

- **Four functions in `network.sh` had no callers** outside their own
  definitions: `compare_interfaces`, `measure_dns_time`, `measure_http_time`,
  `test_bandwidth`.

### Changed

- **`_lock()` became `flock_path()`** and moved out of `config_writer.py` and
  `manual_action_writer.py` into `writers/__init__.py`.

- **SSE slot reservation lives in one place.** `_try_reserve_sse()` in `app.py`
  replaces two identical ten-line blocks.

## [0.8.1] - 2026-08-11: Executable bit restored on install.sh and the service scripts

Ten scripts had lost their executable bit. Mode-only change, no content diff.

### Fixed

- **A fresh clone could not run `install.sh`.** It is meant to be started
  directly (`sudo ./install.sh`, as the README says) and would have failed with
  "Permission denied". `chmod 755` is restored on it, on the four
  systemd-invoked service scripts (`failover-monitor.sh`,
  `nmcli-failover-monitor.sh`, `route-guardian.sh`,
  `failover-monitor-health-check.sh`), on `failover-metrics-collector.py`, on
  `plugins/quota-providers/netgear-lm1200/collect-quota.py` and on the three
  `tests/mocks/{ip,nmcli,ping}` stand-ins. Confirmed with `git diff --summary`:
  `mode change 100644 => 100755` only.

## [0.8.0] - 2026-08-08: Real mutual exclusion for route changes

Four processes mutate the same routing table, and until now nothing actually
stopped them doing it at the same time. The `failover-in-progress` marker looked
like it did, since route-guardian checks it and skips its cycle. But the check
happens once, at the top, and the guardian keeps changing routes for the rest of
that cycle. A failover starting a few milliseconds after the check runs inside
the guardian's window, and the guardian then restores the old metric or deletes
the new route as a duplicate, working from state it read before the swap.

This release puts a real `flock` underneath the marker and fixes three latent
bugs found while auditing the same code paths. Latent in the precise sense: each
one is currently masked by an unrelated implementation detail and would start
firing the moment that detail changed.

No incident prompted this. It came out of a review, which is worth saying
plainly, because the project's own documentation had described the marker as
sufficient. The argument in `docs/explanation/state-file-ownership.md` was
internally consistent and still wrong: it reasoned about contention over the
file, where the contention is over the routing table.

### Added

- **Route changes are now mutually exclusive across all four services.**
  `/run/failover-route.lock` is held with `flock` on a fixed descriptor. The
  orchestrator holds it across its whole route transaction; route-guardian and
  the nmcli emergency path take it around each `ip route` call. A guardian that
  cannot get the lock skips its repair rather than waiting, so a stuck holder
  delays repairs instead of queueing them.

  The marker file stays. It still runs the 30-second settle window against
  NetworkManager DHCP stragglers and still carries the failover event id that
  `trace-failover` correlates on. The `flock` is the fine-grained net underneath
  it, not a replacement, and unlike the marker it needs no stale detection
  because the kernel releases it when the holder dies.

  Two constraints shaped the implementation and are written into the code as
  rules. Locked regions contain no forks, because `flock` lives on the open file
  description and a backgrounded `send_alert` child would inherit it. And
  delete-then-re-add sits inside one region, because locking only the add would
  let the lock change hands in between and leave an interface with no default
  route at all.

### Fixed

- **Setting `RuntimeDirectoryPreserve=restart` would have killed failback and
  every manual action.** The `active_wan` file holds interface names (`eth0`,
  `lte0`), because route-guardian, `routing.sh`, the metrics collector and the
  shell aliases all expect them. The restart path loaded that value verbatim
  into `current_wan`, where every guard compares against `primary` and `backup`.
  Today this stays harmless only because `RuntimeDirectory=` wipes the state
  directory on every restart, so the detection branch runs instead. The value is
  now translated on read.

- **A second primary event could restart `MIN_BACKUP_TIME` from zero while
  already on backup.** Every branch of the USR1 handler switched primary to
  backup unconditionally, so an event arriving after the 60-second instant
  cooldown re-ran the whole transaction and rewrote `last_failover_to_backup`.
  The new guard sits after the both-degraded branch, so that alert still fires
  while on backup.

- **A frozen collector reading kept forcing instant failovers after the link had
  recovered.** `get_interface_packet_loss` read `wan_quality.prom` with no age
  check, unlike every other consumer of that file, and its value feeds
  `is_critical_packet_loss`, which bypasses `FAILURE_THRESHOLD`. It now honours
  `WAN_QUALITY_PROM_MAX_AGE` and falls back to live measurement.

- **A failed emergency route change re-armed route-guardian mid-transaction.**
  The success path checked marker ownership before removing it; the failure path
  removed whatever marker happened to be there, including one belonging to
  another process.

- **Losing both default routes at once left the backup unrepaired for 60
  seconds.** A NetworkManager restart does exactly that, and with one shared
  marker, repairing the primary locked out repairing the backup, which is the
  window where the backup path matters. Rate limiting is now per interface.

### Changed

- **`EMERGENCY_FAILBACK_DEGRADED_CHECKS` counts collector readings, not
  orchestrator rounds. Default 20 becomes 6.** The counter advanced once per
  cycle (15 s) while the DNS value it reads refreshes every 36 to 52 seconds, so
  the same sample was counted up to four times and a single outlier could reach
  the threshold alone. The 20 from 0.6.0 was a workaround for exactly this,
  picked to approximate six independent samples. The counter now advances only
  when `wan_quality.prom` has been rewritten, so the number means what it says.
  Both defaults encode the same intent: roughly five minutes of evidence.

- **Setting `PING_TIMEOUT` in the config finally has an effect.** It,
  `DNS_TIMEOUT` and `HTTP_TIMEOUT` were declared `readonly` in `network.sh`,
  which silently overwrote whatever the operator set, because the units pass
  `failover.conf` through `EnvironmentFile` and those values arrive as
  environment variables before the script runs. Setting `PING_TIMEOUT=7`
  produced no warning and no change. Defaults are unchanged (2, 3 and 5
  seconds), so runtime behaviour is identical.

  One caveat before raising it: `PING_TIMEOUT` acts as a multiplier, not a
  wrapper. `measure_packet_loss` caps at `PING_TIMEOUT` times the count and
  `measure_path_quality` at samples plus twice `PING_TIMEOUT`, both of which push
  against the metrics collector's 30-second subprocess budget.

## [0.7.1] - 2026-08-03: Version single-sourced, documentation corrected against the code

The orchestrator had been announcing `Failover Monitor v0.1.1` on every start
since May. Nine releases of drift, because `failover-monitor.sh` carried its own
`readonly SCRIPT_VERSION="0.1.1"` literal that nobody bumped alongside the tag.
A journal naming a version that has not existed for months cannot answer the
first question of any incident review: which code is running here?

The same review prompted an audit of the docs against the code. It turned up a
wrong path in the stale-lock recovery procedure and a debugging recipe that
reproduced the exact false positive the 0.1.1 DoH migration was written to
eliminate.

### Fixed

- **The daemon now logs the version it actually is.** A `VERSION` file at the
  repo root is the single source; `common.sh` resolves it into
  `PROJECT_VERSION`, `failover-monitor.sh` derives `SCRIPT_VERSION` from that,
  and `install.sh` ships the file into `${LIB_DIR}`. The resolver probes the
  repo layout and the installed layout, and falls back to `unknown` rather than
  failing, because a missing version file must never stop the failover daemon
  from starting.

- **The stale-lock recovery step in the runbook operated on a path that never
  exists.** README, `docs/how-to/debug-failover.md` and
  `docs/explanation/state-file-ownership.md` all gave the lockfile as
  `/run/linux-dual-wan-failover/failover-in-progress.lock`. It is
  `/run/failover-in-progress.lock`, deliberately at the `/run` root, because four
  services with four different `RuntimeDirectory=` trees have to see it. That
  placement also means the lockfile survives a restart, which is what its
  `PID_TIMESTAMP` staleness check is for. Both facts are now documented where the
  path is.

- **The runbook's DNS probe would have reported a healthy primary as dead.** It
  recommended `dig -b`, the measurement error the DoH migration removed in 0.1.1:
  `dig -b` sets the source address but cannot force the outgoing interface, so on
  a demoted primary the packets leave through the active backup and time out.
  Replaced with the `curl --interface` DoH call the scoring actually performs,
  including the `Status` and `Answer` validation that filters captive portals.

### Changed (documentation)

Corrected against the implementation:

- `state-file-ownership.md` credited the lockfile to `nmcli-failover-monitor`
  "only on emergency failover", true until 0.4.0, when `safe_route_change()`
  began writing the lock on every route change.
- `web-ui-architecture.md` claimed a 16-key config whitelist. It is 15, in both
  `config_reader.py` and `install-failover-conf.sh`.
- `metrics.md` described `wan_quality_score` as a composite "of the five metrics
  above" while seven rows preceded it. Replaced with the configured weights
  (latency 25 %, loss 25 %, DNS 20 %, jitter 15 %, HTTP 15 %) and a note that the
  gateway metrics are reported but do not feed the score.
- `architecture-overview.md` predated 0.5.0 and listed neither the
  correlation-id state files nor the optional `failover-web` unit and
  health-check timer.
- The `/api/history` sample in `web-api.md` predated the `event_id` column.
- `install-from-source.md` omitted `src/tools/`, so a manual install left
  `trace-failover.sh` absent. It now also covers the `_schema` directory and the
  web UI leftovers (sudoers, tmpfiles, logrotate, sbin helper, system user) in
  the uninstall procedure.
- `01-quickstart.md` referred to a Docker simulation that
  `safe-failover-testing.md` does not contain.
- `docs/README.md` promised "see Explanation docs below" with no such list and
  omitted the web UI documentation entirely.
- `config.md` documented neither `DNS_TEST_METHOD`, which `scoring.md` relies on,
  nor `WAN_QUALITY_PROM_MAX_AGE`. Both added, with a note on why `dig` is a
  rollback path and not a fix.
- `failover.conf.example` carried an unfilled placeholder ("Default since
  v0.x."). DoH became the default in 0.1.1.
- README: the static `Status: Alpha` badge became a shields.io badge tracking the
  latest tag, the Status section no longer hardcodes a version (it claimed 0.1.1
  while contradicting its own runtime table), and the source size was corrected
  from about 8.5 to about 12.5 kLOC, tests excluded.

### Added

- `.gitignore` now covers the private working files the publishing rules require
  to stay out of the repository (`CLAUDE.md`, `.claude/`, `TODO.md`, `*_POST.md`).
  It previously caught only `LINKEDIN_POST.md`.

### Upgrade notes

No configuration or on-disk format changes. Existing installations keep working.
Re-running `install.sh` is what places the `VERSION` file; until then the daemon
logs `v unknown` instead of a number, and nothing else reads it.

## [0.7.0] - 2026-08-02: WAN quality measured on the real internet path

WAN quality was measured against the wrong endpoint. `test_wan_quality()` probed
the interface gateway, which on this router is the DSL modem or the LTE stick one
hop away, so latency, packet loss and jitter described the link to that device
rather than the uplink behind it.

Measured on the production router: the LTE backup reported 1.32 ms, 0 % loss and
0.54 ms jitter, the DSL primary 0.23 ms, 0 % and 0 ms. Over the same period the
DNS probe, which does traverse the uplink, timed out on 5.7 % of its attempts
against that same backup and showed a p95 of 973 ms.

Latency, loss and jitter are configured at 25 %, 25 % and 15 % of the composite
score, so those three inputs decide 65 % of it. An idle backup could therefore
sit near the top of the scale until a failover put real traffic on it.

### Changed

- **The backup link no longer scores near 100 while its uplink is degraded.**
  `test_wan_quality()` now probes the first responding `CHECK_IPS` entry instead
  of the interface gateway, so latency, loss and jitter describe the internet
  path. `WAN_QUALITY_TARGET_MODE` accepts `internet` (new default) or `gateway`
  and restores the old target selection; it does not restore the other two
  changes in this section. The metrics collector now sources the operator config,
  without which neither that switch nor a custom `CHECK_IPS` would have reached
  its measuring subprocess.

  If no `CHECK_IPS` address answers, `_pick_probe_target()` returns empty and
  `measure_path_quality()` reports its sentinel values (999.99 ms, 100 % loss)
  rather than falling back to the gateway. An interface that cannot reach any
  probe target scores as unreachable, which is the safe direction but will look
  like an outage on a link that only blocks ICMP.

- **A slow link no longer risks stalling the metrics collector.**
  `measure_path_quality()` derives latency, loss and jitter (`mdev`) from one
  `ping` run against the chosen target. The three previous series (5, 10 and 10
  sequential `ping -c 1` calls) described three different moments, and at the
  default `PING_TIMEOUT` of 2 seconds their worst case of 25 timeouts came to
  50 seconds, past the collector's 30-second subprocess budget. When that budget
  was exceeded the run produced nothing and `wan_quality.prom` kept its previous
  contents until the next successful pass.

### Fixed

- **WAN quality metrics were dropped for any interface whose gateway could not
  be determined.** In that branch `test_wan_quality()` logged a warning to stdout
  and then emitted its fallback JSON on the same stream. The metrics collector
  parses that stdout with `json.loads()`, so the warning line preceded the
  document and raised `JSONDecodeError: Extra data`. The branch is reached
  whenever `get_gateway()` finds no default route on the interface. `common.sh`
  states the rule this broke: a function whose stdout is captured must not log
  without `>&2`. All log calls on this path now redirect to stderr, covered by a
  regression test that asserts the payload starts with `{` and carries no log
  markers.

## [0.6.0] - 2026-08-02: Emergency-failback recalibration and manual-failback feedback

A flapping primary link in production, meaning repeated WAN-session loss with
layer 1 intact, exposed the emergency-failback path as far too eager. Separately,
a manual failback that "did nothing" turned out to be three defects stacked on
top of each other.

The measurements behind the recalibration: the backup uplink was not throttled
(0.7 % of quota used, 27 Mbit/s down). Its 2.4 Mbit/s upstream saturated under
load, and only the upstream direction moved DNS latency at all. Idle it ran 164
to 244 ms, downlink-saturated 182 to 252 ms, uplink-saturated 321 to 1231 ms.

### Changed

- **The emergency escape hatch had become the normal failback path.** With the
  old defaults every cycle on a flapping primary ended exactly at the 600-second
  floor, handing traffic back to a link that was still broken.
  `EMERGENCY_FAILBACK_MIN_BACKUP_TIME` goes from 600 to 1800 s,
  `EMERGENCY_FAILBACK_DEGRADED_CHECKS` from 6 to 20 and
  `EMERGENCY_FAILBACK_COOLDOWN` from 900 to 3600 s. The original "backup is up
  but end-to-end dead" case stays covered: that degradation ran for over 90
  minutes without a break.

- **`EMERGENCY_FAILBACK_DEGRADED_CHECKS` did not mean what its name suggested.**
  The counter ticks once per `CHECK_INTERVAL` but reads a value refreshed on the
  collector's slower cycle, so the old default of 6 checks, nominally 90 seconds,
  covered fewer than two independent samples. Documented here; corrected in
  0.8.0.

### Fixed

- **Manual failback and force-failover ignored the anti-flapping cooldown.** The
  shipped config had always documented `ANTI_FLAPPING_DELAY` as covering failback
  and manual actions, but the code matched only `reason == "failback"`, so
  `manual_failback` and `manual_failover_force` bypassed it.

- **For ten minutes after a reboot, every failback and manual action was
  suppressed.** `last_failover_mono` starts at zero and `get_monotonic_time()`
  reads `/proc/uptime`, so with no failover yet the daemon computed `uptime - 0`
  and logged a misleading "last failover was N seconds ago". Now guarded with
  `[[ $last_failover_mono -gt 0 ]]`, mirroring the emergency path.

- **A service restart satisfied every minimum-time-on-backup gate at once.**
  `RuntimeDirectory=`, without `RuntimeDirectoryPreserve=`, wipes the state
  directory including `last_failover_to_backup`, and readers defaulted the
  missing value to `0`, turning "time on backup" into "seconds since the epoch".
  That cleared both `MIN_BACKUP_TIME` and `EMERGENCY_FAILBACK_MIN_BACKUP_TIME`
  and made the prolonged-backup alert fire immediately claiming roughly 496 000
  hours. The daemon now reseeds the timestamp at startup when it comes up on
  backup, and the emergency path refuses to act on an unknown value.

- **The web UI promised actions the daemon then discarded.** `POST /api/failback`
  and `POST /api/force-failover` returned `202 "submitted"` for requests the
  daemon dropped with nothing but a journal line. Both now return
  `409 {"status": "cooldown", "remaining_seconds": N}` while the cooldown runs.
  The check is advisory, the daemon stays authoritative, and it fails open on a
  missing or unreadable timestamp.

- **Error responses produced no visible reaction in the dashboard.** htmx swaps
  response bodies on 2xx only, and the handler set a CSS class without writing
  the body, so `403` (expired CSRF token), `409` and `429` looked like nothing
  had happened. The pane now renders the response text for any status of 400 or
  above.

### Added

- `config_reader.effective_int()`, a single-key config lookup with the daemon's
  base-then-override precedence, so the web layer reasons about the same numbers
  the daemon uses.
- Three integration tests covering the cooldown branch: active cooldown returns
  409 without writing a request file, expired cooldown returns 202, unreadable
  timestamp fails open to 202.

## [0.5.1] - 2026-07-16: Logging defaults ordering fix

A field incident in production, where a captured function's log line corrupted a
`sed` expression during a real DSL outage, prompted an audit of the logging setup
here. The code was clean, but the audit surfaced one latent ordering bug.

### Fixed

- **`LOG_TO_STDOUT` ran as `true` while the code claimed a `false` default.** In
  `common.sh` the logging defaults (`LOG_FILE`, `LOG_TO_JOURNAL`,
  `LOG_TO_STDOUT`) were assigned after the toolkit's `logging.sh` was sourced,
  and the toolkit initialises them with `:=` at source time, so those assignments
  were dead code wherever the toolkit was installed. They now run before the
  `source` line.

  The effective default is now an explicit, documented `true`. The systemd units
  use `StandardOutput=journal`, and stdout is the only path into the journal when
  the toolkit is loaded, which is how the debug guide reads logs. No behaviour
  change: this pins what the services have always relied on and keeps it stable
  against future toolkit defaults. Overrides via environment or `EnvironmentFile`
  work as before.

## [0.5.0] - 2026-06-29: Failover correlation-id tracing

Correlation-id tracing for failovers. Every failover now carries a single id that
travels through all four services and the metrics database, so one event can be
reconstructed end to end.

### Added

- **One failover can now be reconstructed from a single id.**
  `src/tools/trace-failover.sh` takes an event id and prints the event-DB row for
  the symptom plus a time-merged service-log waterfall for the cause. It supports
  `--list`, `--last` and a specific id, with device-agnostic paths overridable
  through `LOG_DIR`, `STATE_DIR` and `EVENTS_DB`. `install.sh` places it in
  `${LIB_DIR}/tools/`.

- **The id survives the signal hand-off between two daemons.**
  `src/lib/event-id.sh` mints, propagates and persists it in
  `PID_TIMESTAMP` form, identical to the lockfile format.
  `nmcli-failover-monitor` mints it at detection and writes `pending_failover_id`
  before sending USR1, which keeps the receiver's trap free of I/O.
  `failover-monitor` adopts it in its main loop, or mints a fresh one for
  health-check, failback and manual failovers. `routing.sh` publishes
  `last_failover_id` for the collector.

- **Past failovers carry their id in the events database.** An `event_id`
  column on `failover_events`, added by an idempotent `ALTER TABLE` migration.
  The web reader degrades to `NULL` against a not-yet-migrated database rather
  than failing.

- A **Trace column** in the web UI event history exposing the id, with a
  copy-ready `grep` command in the cell tooltip.

- New how-to at [`docs/how-to/trace-failover.md`](docs/how-to/trace-failover.md),
  a "Key Concepts" section in the README, and CI lint coverage for `src/tools/`.

### Changed

- `nmcli-failover-monitor`, `failover-monitor`, `routing.sh` and `route-guardian`
  stamp `FAILOVER_EVENT_ID=<id>` into their logs at the four lifecycle points:
  detection, orchestration, route change, guardian pause.
- The lockfile now contains the event id. The on-disk format stays
  `PID_TIMESTAMP`, so route-guardian's stale detection still parses it. Fully
  backward compatible.

## [0.4.1] - 2026-06-12: Production-review fixes and CI overhaul

The first live run of the 0.4.0 CI pipeline caught two runner-environment issues
in the new jobs themselves. All the code checks had passed.

### Fixed

- **The logrotate gate failed with `unknown group 'failover-web'`.** The
  unit-verify step created the user with `wan-state` as primary group but never
  created a `failover-web` group, which the logrotate policy's
  `create 0644 failover-web failover-web` line requires. The step now creates
  both groups, matching what `install.sh` does: a dedicated primary group plus
  `wan-state` as supplementary.

- **gitleaks flagged `.gitleaksignore` itself.** The 0.4.0 revision of the
  allowlist quoted the placeholder-credentials example verbatim in its own
  comment and thereby matched the `curl-auth-user` rule. The comment now
  describes the example without reproducing the matchable pattern, and a
  fingerprint covers the old blob still in git history.

  The local pre-push scan had run before the file was committed, so the history
  scan never saw it. The lesson: verify gitleaks against the actual commit, not
  the working tree.

## [0.4.0] - 2026-06-12: Code-review fixes across routing, systemd and the web UI

Findings from a full code review of the production deployment, ported here. Three
of these fixes concern paths that had never worked: the unit tests mocked
`subprocess.run` and route changes, so only a live end-to-end test could expose
them.

### Fixed

- **Emergency route recovery always ended at "Could not restore any route".**
  `emergency_restore_any_route()` in `routing.sh` called
  `check_interface_status()`, which is defined only in `route-guardian.sh`, a
  different process. Inside the orchestrator that meant `command not found` and
  both restore attempts were skipped. It now uses a local `_interface_link_up()`
  helper based on `ip link` and the sysfs carrier.

- **The web UI config editor could never install a config.** The root helper
  `install-failover-conf` requires every line of the staged file to be a
  whitelisted integer tunable, but the staged file was the full `failover.conf`,
  whose interfaces, test targets and other lines always failed validation. Fixed
  by the override design, see Changed below.

- **Every `sudo` call from the web UI failed with "no new privileges".** The
  unit's seccomp-implying hardening options (`SystemCallArchitectures`,
  `MemoryDenyWriteExecute` and friends) force `NoNewPrivileges=yes` for non-root
  services, overriding the explicit `NoNewPrivileges=false`. Those options are
  removed; the mount-based sandbox stays and escalation remains scoped to two
  commands via sudoers. `ReadWritePaths=/etc/<project>` is added because sudo
  children inherit the unit's mount namespace, where `ProtectSystem=strict` made
  `/etc` read-only for the root helper too.

- **The web UI log froze permanently once it hit 10 MB.**
  `RotatingFileHandler` with two gunicorn workers sharing one file is not
  multiprocess-safe, so `doRollover()` failed on every subsequent record.
  Observed in production: 1076 logging errors in 3 days with the log frozen. On
  top of that, gunicorn's `--access-logfile` and `--error-logfile` pointed at the
  same file as the app handler. Now `WatchedFileHandler` plus a logrotate policy
  (`systemd/failover-web.logrotate`, installed by `install.sh --with-web-ui`),
  and gunicorn logs to stderr and on to journald.

- **Route-guardian could revert a fresh metric swap.** The lockfile
  `/run/failover-in-progress.lock` was only ever created by the nmcli emergency
  path, so regular score-based and manual failovers ran without pausing the
  guardian in the window before `active_wan` is persisted. `safe_route_change()`
  now creates the lock (`PID_TIMESTAMP`, 30-second hold with an ownership check,
  immediate release on error). The guardian check also moved from
  `monitor_default_routes()` to the top of
  `comprehensive_route_health_check()`, because duplicate cleanup, NM-metric
  repair and conflict resolution also mutate routes and previously kept running
  during a failover.

- **The USR1 instant failover could wait a full check interval.** Bash runs traps
  only after the current foreground command finishes, so a USR1 arriving during
  `sleep 15` waited up to 15 seconds. The main loop now uses `sleep ... & wait
  $!`, which returns immediately on any trapped signal, the same pattern
  route-guardian already used.

- **`systemctl stop route-guardian` took 90 seconds and ended in SIGKILL.** The
  SIGTERM trap returned without ending the `while true` loop. A shutdown flag now
  ends the loop at the top of the next iteration.

- **An empty gateway lookup escalated into a false "manual intervention
  required" cascade.** `safe_route_change()` had an ERR trap in addition to
  explicit `rollback_route_change` calls, so both fired, the second against an
  already-deleted backup file. The ERR trap is gone; the explicit error paths
  cover every failure mode.

- **Rollback could fail with "File exists".**
  `restore_routes_from_backup()` deleted only one default route before
  `ip route restore`, so with both WAN routes present the restore collided with
  the remaining one. All default routes are removed first now.

- **A stale PID file sent the nmcli trigger straight to the raw emergency
  path.** Its `pgrep -f` fallback matched against the install path while the
  process cmdline shows the path systemd executed. That emergency path also added
  the backup route with metric 100, a pre-metric-demotion relic that created a
  duplicate route the guardian had to clean up. It now only adds the route if
  missing, with metric 200.

- **The DHCP-lease gateway fallback never found a lease.**
  `get_gateway_from_dhcp()` parsed `/var/lib/dhcp/dhclient.<iface>.leases`, which
  does not exist on NetworkManager systems because of its internal DHCP client.
  Replaced with `get_gateway_from_nm()` using `nmcli -g IP4.GATEWAY`.

- **The web test suite would have started failing on a fixed date.** Seeded
  history events used hardcoded dates that fall out of the default 30-day query
  window. Fixtures now seed relative to now.

- **A slowly dripping `traceroute` could stream for 60 to 90 seconds despite the
  30-second limit.** The `diag` timeout applied only to `proc.wait()` after the
  read loop; it now covers the whole run.

### Changed

- **Operator edits no longer touch `failover.conf`.** They land in
  `/etc/<project>/failover-overrides.conf`, integer tunables only and
  root-validated, which the daemon sources after the base config so bash
  last-wins applies. The base config stays pristine, and `GET /api/config`
  reports the effective merged values plus both paths. New env knob:
  `FAILOVER_WEB_OVERRIDE_CONFIG_PATH`.

- **`FAILOVER_THRESHOLD_DOWN` from the config finally reaches the code.** The
  degraded threshold was hardcoded to 60 in three places, so the config value and
  the web UI field had no effect. `CHECK_IPS` and `DNS_SERVERS` similarly no
  longer overwrite config-provided values.

- **The dashboard stopped reporting "stale" in steady state.** The shipped unit
  sets `FAILOVER_WEB_STATE_STALE_SECONDS=75` and
  `FAILOVER_WEB_STATE_MISSING_SECONDS=180`; with prom writes around every 60
  seconds the 30-second default was below the normal interval.

- **gunicorn 25.x produced a "Control server error" on every start.** The unit
  now sets `HOME=/var/lib/failover-web`, because the user's real home is
  read-only under `ProtectHome`.

### Added

- **The web UI test suite runs in CI.** A new pytest job runs all 136 tests on
  Python 3.10, the documented floor, and 3.12. None of the web UI fixes in this
  release would have been caught by the previous pipeline, which never executed
  `src/web/tests/`.
- **Secret scanning in CI.** gitleaks scans the full git history on every push
  and PR. `.gitleaksignore` carries the one audited false positive, the
  placeholder `admin:secret` example in the quota custom-template docs.
- **Config syntax gates in CI:** `visudo -cf` for the sudoers fragment,
  `logrotate -d` for the new policy, and `bash -n` for the sourced config
  examples, since a syntax error in `failover.conf` bricks the daemon at startup.

### Changed (CI)

- **The systemd unit check can actually fail now.** It previously ran
  `systemd-analyze verify || true`, and a check that cannot fail is not a check.
  The job now stubs the `Exec*` binary paths the units reference, which are the
  only legitimately missing pieces on a runner, and treats any remaining verify
  error as a hard failure.
- **ruff lints `src/web/`.** The two pre-existing unused-import findings are
  fixed in this release. `ruff format --check` stays scoped to the two standalone
  scripts, since reformatting 31 web files wholesale would bury the diff history
  for no behavioural gain.
- **shellcheck covers the full bash surface,** now including `install.sh`, the
  root-side config installer `src/web/install-failover-conf.sh`, and the bats
  helpers and mocks.
- Workflow hygiene: `permissions: contents: read` for least privilege, and a
  concurrency group that cancels superseded runs.

### Removed

- **`FAILOVER_THRESHOLD_UP` and `HYSTERESIS_GAP` were knobs without effect.** The
  daemon never evaluated either. Failback is governed by `MIN_FAILBACK_SCORE`,
  `MIN_BACKUP_TIME` and `MIN_STABLE_DURATION`, and the score-hysteresis path
  below the `MIN_FAILBACK_SCORE` gate was unreachable: it required a score above
  90 on a path only reachable below 60. The web UI field is gone, the config
  example keeps both names commented out as historical documentation, and the
  dead branch in `is_failback_needed()` is removed. Behaviour is unchanged.

- Dead code: `restore_missing_backup_route()`, a monitoring-only stub with
  inverted log logic and no callers; the events-module signal-handler remnants in
  `common.sh` (`setup_signal_handlers`, `handle_event_signal`,
  `graceful_shutdown`, `cleanup_temp_files`), which referenced functions that no
  longer exist; and the always-zero performance-stats log line, whose counters
  live in command-substitution subshells and can never accumulate, now documented
  in `performance.sh`.

## [0.3.0] - 2026-06-10: Web UI write-path fix and anti-flapping docs

### Fixed

- **The dashboard's failback and force-failover buttons returned a write
  error.** The `chgrp wan-state` on `/run/<project>/wan-state` ran inside the
  orchestrator unit's sandbox, where `CapabilityBoundingSet` drops `CAP_CHOWN`,
  so group ownership silently stayed `root` and the group-writable bit was
  useless. The `ExecStartPre` chgrp now uses the systemd `+` prefix to run with
  full privileges outside the sandbox, and the directory is `02775` (setgid) so
  `manual_action.json` inherits the `wan-state` group.

### Changed

- **The anti-flapping docs described a cooldown that does not exist for
  failover.** `ANTI_FLAPPING_DELAY` (600 s) covers failback and manual actions
  only; score-based failover is governed by `FAILURE_THRESHOLD`,
  `MIN_BACKUP_TIME`, `MIN_STABLE_DURATION` and the emergency exemption.
  Corrected in the config example comments, in
  `docs/explanation/anti-flapping.md`, and in a daemon log line that printed
  "300s cooldown" while enforcing 600.

## [0.2.0] - 2026-05-05: Optional Flask web UI

### Added

- **Live state in a browser instead of `journalctl -f`.** An optional Flask and
  gunicorn web UI under `src/web/`, enabled with `install.sh --with-web-ui`. It
  provisions a dedicated `failover-web` system user in group `wan-state`, a venv
  at `/usr/local/lib/.../web/venv`, and a `failover-web.service` unit binding
  `127.0.0.1:8091`. The dashboard shows live state, per-interface latency, loss,
  DNS and HTTP metrics, a 30-day event table, three operator buttons (manual
  failback, force failover, monitor restart), a whitelisted 16-key config editor,
  and on-demand `ping`, `dig`, `traceroute` and `mtr` streamed over Server-Sent
  Events. Documented in `docs/how-to/configure-web-ui.md`,
  `docs/reference/web-api.md` and `docs/explanation/web-ui-architecture.md`.

- **Manual actions reach the daemon through a file, not a socket.**
  `process_manual_action_request()` in `failover-monitor.sh` polls
  `${RUNTIME_DIR}/wan-state/manual_action.json` once per main loop iteration,
  validates the payload (action, request_id, ts), enforces a 30-second freshness
  window and idempotency through `manual_action_processed_ids`, and dispatches to
  `perform_failover` with `manual_failback` or `manual_failover_force` reasons.
  Those bypass the score-based decision gates while still honouring
  `ANTI_FLAPPING_DELAY`. When the file is absent the function costs one `stat()`
  per iteration, so installations without the web UI pay nothing.

- **Everything the web UI needs to run confined ships with it,** as
  `systemd/failover-web.{service,sudoers,tmpfiles,nginx.example}`: a hardened
  unit (gunicorn, 2 workers with 4 threads, the full set of `Protect*` knobs), a
  minimal sudoers fragment covering only `systemctl restart
  failover-monitor.service` and the root-owned config installer, tmpfiles
  directives for `/var/lib/failover-web` and the audit log, and an nginx upstream
  sample with the X-Forwarded-For overwrite rule the source-IP extractor relies
  on.

- **A root-owned validating config installer** closes the
  attacker-controlled-source privilege-escalation class that any "sudo cp" rule
  would open. `src/web/install-failover-conf.sh` re-validates every line of the
  staged `failover.conf` in root context against the same 16-key schema the web
  app enforces, then atomically renames it into `/etc/<project>/failover.conf`.

- **The web UI uses the same alerting plugins as the daemon.**
  `src/web/alerts/dispatcher.py` implements the `send_alert <type> <message>`
  contract documented in `plugins/alerting/README.md`, so `none`, `mattermost`,
  `webhook` or any custom plugin work without code changes. The default backend
  is `none`, which is silent.

- **A web UI block in `failover.conf.example`** with commented-out
  `FAILOVER_WEB_CSRF_HOSTS`, `FAILOVER_WEB_LABEL_PRIMARY`,
  `FAILOVER_WEB_LABEL_BACKUP` and `FAILOVER_WEB_PROM_URL`, so operators can tune
  the dashboard without grepping for env var names.

### Changed

- **`failover-monitor.service` provisions the `wan-state` subdirectory** with
  mode `0775` and group `wan-state` through `ExecStartPre=`. The `chgrp` is
  best-effort, since the leading `-` makes it a no-op when the group does not
  exist, so an install without the web UI keeps the previous semantics. Restart
  `failover-monitor.service` once after installing the web UI so the group flips
  into place.

## [0.1.1] - 2026-05-02: DNS over HTTPS unblocks failback

### Fixed

- **A healthy primary reported a 999 ms DNS timeout and failback never
  happened.** All DNS health checks used `dig @8.8.8.8 -b $iface_ip` to "bind" to
  an interface, but `dig -b` only sets the source IP; it does not force the
  outgoing interface. With the primary demoted to a higher metric, the kernel's
  destination-based routing sent DNS packets out through the active backup
  carrying the primary's source IP, ISPs filtered the asymmetric flow, and the
  probe timed out.

  The consequences chained: `_end_to_end_penalty` deducted 25 points,
  `test_dns_score` returned 0 instead of 25, the recovery counter could never
  reach its threshold, and the orchestrator stayed pinned to the backup.
  Reproduced live: `dig @8.8.8.8 -b $primary_ip` timed out while
  `curl --interface $primary` answered in under 100 ms.

  - `lib/network.sh` gains `measure_dns_doh()`, which uses `curl --interface` for
    real `SO_BINDTODEVICE` binding against `dns.google` and `cloudflare-dns.com`
    over DNS-over-HTTPS, with `--resolve` bootstrap on multiple IPs to avoid any
    system-resolver dependency. Responses are validated against HTTP 200, JSON
    `Status==0` (NOERROR per RFC 8484 and the Google JSON API) and
    `Answer.length>=1`, which also rejects captive-portal 200s. The old `dig -b`
    body is kept in a private `_measure_dns_dig_legacy()` for emergency rollback.
  - `measure_dns_performance`, `measure_dns_time`, `test_dns_server` and
    `measure_dns_detailed` all now call `measure_dns_doh`. The nslookup fallback
    in `test_dns_server` was removed as a false positive: it ignored the
    interface argument and answered over the active default route, so the backup
    always looked "DNS-OK" even when source-bound dig had timed out. The ISP
    resolver in `measure_dns_detailed` was dropped because it does not speak DoH,
    and its SQLite column is now NULL for new rows.
  - `lib/performance.sh`: `test_dns_score` migrated to `measure_dns_doh`.
  - `config/failover.conf.example` gains `DNS_TEST_METHOD=doh|dig`, defaulting to
    `doh`, which is the fix. Set it to `dig` for a soft rollback.

  Verified live: failback succeeded within minutes of the deploy, and DNS latency
  in `wan_quality.prom` dropped from 999 and 1500 ms to 80 to 200 ms.

- **`_backup_quota_cap()` returned exit code 1 when no cap applied,** which
  aborts callers running under `set -e`. The function ended in
  `[[ -n "$result" ]] && echo "$result"`, so the empty-output path inherited the
  test's failure: it triggered whenever the snapshot percentage was below the
  lowest tier (87 %, for instance) or `limit_pct` was `null`. An explicit
  `return 0` now follows the conditional echo. (`src/lib/performance.sh`)

### Changed

- **cgroup throttling distorted the metrics by an order of magnitude.**
  `CPUQuota` was 5 to 20 % for the four services, tight enough to throttle the
  bursty subprocess work (`ping`, DoH `curl`, `jq`) by 80 to 98 % on a 4-core
  Pi 5, even though absolute CPU usage was only a few percent. The distorted
  numbers went into `wan_quality.prom`, fed the orchestrator's end-to-end penalty
  and blocked failback. The bug was only visible because the DoH fix exposed how
  unrealistic the throttled measurements were.

  - `failover-metrics-collector.service`: 10 to 50 %, subprocess-heavy
  - `route-guardian.service`: 10 to 50 %, a real-time safety net with dense bursts
  - `failover-monitor.service`: 50 to 75 %, parallel scoring rounds
  - `nmcli-failover-monitor.service`: 20 to 50 %, event handling

  Each service file carries an inline comment explaining why. On a dedicated
  router box you can drop `CPUQuota` entirely. `MemoryMax` is unchanged and still
  useful as a leak guard.

- **A dead primary plus a borderline backup left the routing table with no
  default route.** The combination is narrow: the primary loses layer-1 carrier
  (cable unplugged, modem powered off) at the same moment the backup score sits
  exactly at the both-degraded threshold, for example 25, hit by the end-to-end
  DNS penalty during an LTE throttling window. Every score-based path then
  classified the backup as not viable and `both_degraded` pinned the orchestrator
  on the dead primary. Three coordinated patches:

  - `failover-monitor.sh` gains a **carrier-aware pre-check** in
    `check_failover_conditions()`. When the primary has `carrier=0`, the backup
    has `carrier=1` and the backup score is above 0 (so not quota-blocked), it
    triggers an unconditional failover before any score-based path runs. Layer-1
    state is binary and unambiguous, so it overrides the heuristics. The
    score-above-zero guard preserves the `LAST_RESORT` quota-cap protection.
  - `lib/routing.sh` gains a **carrier-aware short-circuit** in
    `_swap_primary_metric()`. The metric demotion fails with "Network is
    unreachable" when the primary has `carrier=0`, which trips
    `safe_route_change()` rollback and emergency recovery, all of which fail too.
    It now keeps the NetworkManager metric persist in step 1, applied on the next
    DHCP cycle, skips the kernel route add when carrier is 0, cleans up stale
    routes defensively and returns success. The kernel auto-prefers the backup
    since there is no competing primary route.
  - `route-guardian.sh` gains **default-route vacuum detection** as an
    independent safety net. After the regular checks, if `total_default_routes ==
    0`, it restores via the backup (preferred when the primary is layer-1 dead)
    or the primary as fallback, and sends a `ROUTE_VACUUM_RECOVERED` alert.
    Lockfile coordination is unchanged, so there is no race with the orchestrator
    during legitimate failovers.

  Together these form a detect, execute, safety-net chain. Verified against a
  real DSL outage where the pre-check fired and the routing-library short-circuit
  was needed to let it succeed.

### Internal

- **CI is green across all jobs.** Resolved bashate trailing whitespace (two
  `while ...; do true; done` patterns rewritten to multi-line form), `ruff check`
  (an unused `time` import and two f-strings without placeholders), `ruff format`,
  and shellcheck warnings (`unset` array-key quoting in `lib/performance.sh`,
  declare/assign separation and a trap-quote disable in `lib/routing.sh`, and
  `# shellcheck disable=SC2034` for public-API constants consumed by sourcing
  scripts). None of these change behaviour; the only behaviour change in this
  release is the `_backup_quota_cap()` return-code fix above.
- **The bats suite is green at 23 of 23.** Tests 12 and 17 in
  `tests/unit/test_quota.bats` were red as a symptom of the
  `_backup_quota_cap()` bug.

## [0.1.0] - 2026-04-27: First public alpha

First public alpha, extracted from a private homelab dual-WAN failover stack that
has been running in production since August 2025.

### Added

- **Four-service architecture:** `failover-monitor`, `nmcli-failover-monitor`,
  `route-guardian`, `failover-metrics-collector`.
- **Event-driven detection** through `nmcli monitor` with sub-second `SIGUSR1`
  hand-off to the orchestrator, plus a polling fallback for environments without
  NetworkManager state changes.
- **Score-based health checks,** 0 to 100 per interface, combining latency,
  packet loss, DNS resolution time and gateway reachability.
- **Anti-flap and hysteresis** with separate failover and failback thresholds, a
  minimum backup-link dwell time and stable-duration gating.
- **A route guardian** that enforces metric correctness against `active_wan` as
  ground truth, with sub-second cleanup of duplicate routes.
- **Lockfile coordination** in `PID_TIMESTAMP` format, keeping the route guardian
  from racing the failover orchestrator during emergency switches.
- **Plugin slots:** `plugins/alerting/` with `none`, `mattermost` and `webhook`;
  `plugins/quota-providers/` with `no-op`, `netgear-lm1200` and
  `custom-template`.
- **Prometheus textfile output** plus a SQLite event history for after-the-fact
  incident analysis.
- **Diataxis documentation:** tutorial, how-to, reference, explanation.
- **Tests:** bats-core unit tests with `tests/mocks/` for `ip`, `nmcli` and
  `ping`.
- **CI:** shellcheck, bashate, bats, ruff.

[Unreleased]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.14.0...HEAD
[0.14.0]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.13.0...v0.14.0
[0.13.0]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.12.0...v0.13.0
[0.12.0]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.11.0...v0.12.0
[0.11.0]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.10.1...v0.11.0
[0.10.1]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.10.0...v0.10.1
[0.10.0]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.9.8...v0.10.0
[0.9.8]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.9.7...v0.9.8
[0.9.7]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.9.6...v0.9.7
[0.9.6]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.9.5...v0.9.6
[0.9.5]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.9.4...v0.9.5
[0.9.4]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.9.3...v0.9.4
[0.9.3]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.9.2...v0.9.3
[0.9.2]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.9.1...v0.9.2
[0.9.1]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.9.0...v0.9.1
[0.9.0]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.8.1...v0.9.0
[0.8.1]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.8.0...v0.8.1
[0.8.0]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.7.1...v0.8.0
[0.7.1]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.7.0...v0.7.1
[0.7.0]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.5.1...v0.6.0
[0.5.1]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.5.0...v0.5.1
[0.5.0]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.4.1...v0.5.0
[0.4.1]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.4.0...v0.4.1
[0.4.0]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.2.1...v0.3.0
[0.2.1]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.2.0...v0.2.1
[0.2.0]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.1.1...v0.2.0
[0.1.1]: https://github.com/fidpa/linux-dual-wan-failover/compare/v0.1.0...v0.1.1
[0.1.0]: https://github.com/fidpa/linux-dual-wan-failover/releases/tag/v0.1.0
