# Contributing to linux-dual-wan-failover

Thank you for considering a contribution! This project lives or dies on
real-world dual-WAN setups, so even bug reports and "this didn't work on my
ISP" stories help.

## Code of Conduct

This project is governed by the [Code of Conduct](CODE_OF_CONDUCT.md). By
participating you agree to uphold it.

## Getting Started

### Prerequisites

- Linux (any distro with `systemd` and `iproute2`)
- Bash 4.0+
- `nmcli` (NetworkManager), required for the event-driven monitor
- `python3` 3.10+, required for the metrics collector and the web UI
- `shellcheck`, `bats-core`, `bashate`, `ruff` and `pytest` for tests and linting

```bash
# Debian / Raspberry Pi OS
sudo apt install shellcheck bats python3-venv
python3 -m venv .venv
.venv/bin/pip install bashate ruff -r src/web/requirements.txt
```

Current Debian and Raspberry Pi OS refuse `pip install --user` outside a
virtual environment (PEP 668), hence the venv. `.venv/` is gitignored.

### Project Structure

```
linux-dual-wan-failover/
├── src/
│   ├── lib/             # Sourced Bash libraries
│   ├── services/        # Daemons and the metrics collector (Bash, Python)
│   ├── tools/           # Diagnostic tools
│   └── web/             # Optional web UI (Flask) and its tests
├── plugins/
│   ├── alerting/        # none / mattermost / webhook
│   └── quota-providers/ # no-op / netgear-lm1200 / custom-template
├── systemd/             # Unit files
├── config/              # failover.conf.example + examples/
├── docs/                # Diataxis: tutorial / how-to / reference / explanation
└── tests/               # bats-core unit tests + mocks
```

### Local Development

1. **Fork** the repository on GitHub.
2. **Clone** your fork.
3. **Install dependencies** (see Prerequisites).
4. **Run the checks** below to confirm a clean baseline.

You don't need a real dual-WAN router to develop: most logic is testable
through the `tests/mocks/` shims for `ip`, `nmcli`, and `ping`.

### Running the Checks

These are the commands CI runs; [`.github/workflows/ci.yml`](.github/workflows/ci.yml)
is the reference if the two ever differ.

```bash
bats tests/unit/
shellcheck --severity=warning --exclude=SC1091 --shell=bash \
    src/lib/*.sh src/services/*.sh src/tools/*.sh src/web/install-failover-conf.sh \
    plugins/alerting/*.sh plugins/quota-providers/custom-template/*.sh install.sh \
    tests/helpers.bash tests/mocks/ip tests/mocks/nmcli tests/mocks/ping
.venv/bin/bashate --ignore E006,E040 \
    src/lib/*.sh src/services/*.sh src/tools/*.sh plugins/alerting/*.sh
.venv/bin/ruff check src/web/ src/services/failover-metrics-collector.py \
    plugins/quota-providers/netgear-lm1200/collect-quota.py
.venv/bin/ruff format --check src/services/failover-metrics-collector.py \
    plugins/quota-providers/netgear-lm1200/collect-quota.py
.venv/bin/python -m pytest src/web/tests/ -q
```

`tests/unit/test_toolkit_logging.bats` is skipped unless `TOOLKIT_TEST_LIB`
points to a checkout of
[bash-production-toolkit](https://github.com/fidpa/bash-production-toolkit);
see [`tests/README.md`](tests/README.md).

## How to Contribute

### Reporting Bugs

Before opening an issue, search existing issues to avoid duplicates. Good
reports include:

- A clear, descriptive title
- The installed version (`cat /usr/local/lib/linux-dual-wan-failover/VERSION`)
- Exact steps to reproduce
- Expected vs. actual behaviour
- Your environment: distro, Bash version, NetworkManager version, hardware,
  which interfaces are primary and backup
- Relevant logs from the time of the problem, for example
  `journalctl -u failover-monitor -u route-guardian --since "<time>"`
- Output of `ip -4 route show default` and `nmcli connection show` (sanitised)

Security issues go through [`SECURITY.md`](SECURITY.md), not a public issue.

### Suggesting Features

Open an issue that describes:

- The problem you're trying to solve
- Your proposed solution
- Alternatives you considered
- Why this would help most users (not just your specific setup)

### Pull Requests

1. Branch from `main`:
   ```bash
   git checkout -b feature/your-feature-name
   ```
2. Make changes following the coding standards below. Add or adjust tests
   under `tests/unit/`; a new test should fail without your change.
3. Run the checks (see [Running the Checks](#running-the-checks)).
4. Update the documentation under `docs/` that describes the behaviour you
   changed. Leave `CHANGELOG.md` alone; it is written at release time.
5. Open the PR with a description that explains _why_, not just _what_, and
   how you verified it (hardware, versions, what you tested).

### What Happens to Your PR

This repository ships exactly one commit per release, named after the version
(for example `v0.15.4`), so pull requests are not merged. The maintainer
reviews the change against the current `main` and carries it into the next
release, sometimes adjusted or extended. The changelog entry for that release
credits you with the PR number, and the PR is closed with a comment that
links the release. Your commits don't appear in the history; your name and
your PR do.

## Coding Standards

### Bash

- Pass `shellcheck` with the flags above (no warnings).
- Header: `#!/usr/bin/env bash` + `set -uo pipefail` (services additionally
  use trap-based cleanup).
- Always quote variables: `"$var"`, not `$var`.
- One responsibility per function (SRP).
- 4-space indentation, no tabs.
- Comments explain _why_, not _what_.

### Python

- Pass `ruff check`.
- Type hints on public function signatures.
- `pathlib` for paths; no `os.path.join` in new code.
- Standard library only for the metrics collector, to keep the dependency
  surface minimal.

### Documentation

- English only.
- Diataxis structure (`tutorial/`, `how-to/`, `reference/`, `explanation/`).
- Every PR that adds or changes user-visible behaviour updates the relevant
  doc.

## Plugin Contributions

Quota-provider and alerting plugins are first-class contributions. To add a
plugin for your modem or alerting system:

1. Start from the existing code:
   - **Quota provider:** copy `plugins/quota-providers/custom-template/` to a
     new directory and implement the contract in
     [`plugins/quota-providers/README.md`](plugins/quota-providers/README.md).
   - **Alerting:** add a single `plugins/alerting/<name>.sh` next to
     `webhook.sh` and implement the contract in
     [`plugins/alerting/README.md`](plugins/alerting/README.md).
2. Document the upstream API, auth flow, and any firmware versions tested:
   in a `README.md` in the plugin directory for a quota provider, in the
   header comment of the file for an alerting plugin.
3. Open a PR; plugins ship in a separate PR from core changes.

## Release Process

Maintainers handle releases using semantic versioning (MAJOR.MINOR.PATCH).
While the version is `0.x`:

- **MINOR**: new features, new config variables, new metrics, changed
  defaults, and breaking changes, which are called out under
  *Upgrade notes* in [`CHANGELOG.md`](CHANGELOG.md)
- **PATCH**: bug fixes and documentation

`CHANGELOG.md` follows [Keep a Changelog](https://keepachangelog.com/). Each
release is one commit and one tag; the GitHub release is published from the
tag.

## Recognition

Everyone whose report or pull request shaped a release is named in that
release's entry in [`CHANGELOG.md`](CHANGELOG.md). Thank you for making this
project better!
