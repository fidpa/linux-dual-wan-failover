"""Unit tests for resolving WAN interface names and labels in web.config.

The unit file passes neither PRIMARY_IFACE / BACKUP_IFACE nor the
FAILOVER_WEB_LABEL_* variables, so the Web-UI has to read them from
failover.conf like the daemons do. Before that, every setup not named
eth0/lte0 (a smartphone hotspot on wlan0, for one) got a diag whitelist and
labels for interfaces it does not have, and labels set in failover.conf, as
the how-to says, had no effect.
"""

from __future__ import annotations

from pathlib import Path

import pytest

from web import config as cfg


@pytest.fixture()
def conf(tmp_path: Path, monkeypatch):
    path = tmp_path / "failover.conf"
    monkeypatch.setattr(cfg, "CONFIG_PATH", path)
    for var in (
        "PRIMARY_IFACE",
        "BACKUP_IFACE",
        "FAILOVER_WEB_DIAG_INTERFACES",
        "FAILOVER_WEB_LABEL_PRIMARY",
        "FAILOVER_WEB_LABEL_BACKUP",
    ):
        monkeypatch.delenv(var, raising=False)
    return path


def test_interfaces_come_from_failover_conf(conf: Path):
    conf.write_text("PRIMARY_IFACE=eth0\nBACKUP_IFACE=wlan0\n", encoding="utf-8")
    assert cfg.wan_interfaces() == ("eth0", "wlan0")


def test_diag_whitelist_follows_failover_conf(conf: Path):
    conf.write_text("PRIMARY_IFACE=enp1s0\nBACKUP_IFACE=wlan0\n", encoding="utf-8")
    assert cfg._diag_interfaces() == ("enp1s0", "wlan0")


def test_quoted_values_and_trailing_comments(conf: Path):
    conf.write_text(
        "PRIMARY_IFACE=\"eth1\"   # fiber\nBACKUP_IFACE='wwan0'\n",
        encoding="utf-8",
    )
    assert cfg.wan_interfaces() == ("eth1", "wwan0")


def test_last_assignment_wins_and_comments_are_ignored(conf: Path):
    conf.write_text(
        "# BACKUP_IFACE=commented0\nBACKUP_IFACE=lte0\nBACKUP_IFACE=wlan0\nPRIMARY_IFACE=eth0\n",
        encoding="utf-8",
    )
    assert cfg.wan_interfaces() == ("eth0", "wlan0")


def test_environment_overrides_failover_conf(conf: Path, monkeypatch):
    conf.write_text("PRIMARY_IFACE=eth0\nBACKUP_IFACE=wlan0\n", encoding="utf-8")
    monkeypatch.setenv("BACKUP_IFACE", "usb0")
    assert cfg.wan_interfaces() == ("eth0", "usb0")


def test_explicit_diag_list_wins(conf: Path, monkeypatch):
    conf.write_text("PRIMARY_IFACE=eth0\nBACKUP_IFACE=wlan0\n", encoding="utf-8")
    monkeypatch.setenv("FAILOVER_WEB_DIAG_INTERFACES", "eth0, wg0")
    assert cfg._diag_interfaces() == ("eth0", "wg0")


def test_missing_config_falls_back_to_eth0_lte0(conf: Path):
    assert not conf.exists()
    assert cfg.wan_interfaces() == ("eth0", "lte0")


def test_empty_value_falls_back_per_name(conf: Path):
    conf.write_text("PRIMARY_IFACE=\nBACKUP_IFACE=wlan0\n", encoding="utf-8")
    assert cfg.wan_interfaces() == ("eth0", "wlan0")


def test_computed_value_falls_back_instead_of_literal_text(conf: Path):
    # bash would expand these; taking the text as an interface name would put
    # "${PRIMARY_IFACE:-eth0}" into the diag whitelist and the label mapping.
    conf.write_text(
        "PRIMARY_IFACE=enp1s0\nPRIMARY_IFACE=${PRIMARY_IFACE:-eth0}\nBACKUP_IFACE=`echo wlan0`\n",
        encoding="utf-8",
    )
    assert cfg.wan_interfaces() == ("eth0", "lte0")


def test_export_prefix_is_accepted(conf: Path):
    conf.write_text("export PRIMARY_IFACE=eth1\nexport BACKUP_IFACE='wlan0'\n", encoding="utf-8")
    assert cfg.wan_interfaces() == ("eth1", "wlan0")


@pytest.mark.parametrize("bad", ["-c", "--flood", "a" * 16, "wlan 0", "wl/an0"])
def test_invalid_interface_names_are_skipped(conf: Path, monkeypatch, bad: str):
    conf.write_text(f'PRIMARY_IFACE="{bad}"\nBACKUP_IFACE=wlan0\n', encoding="utf-8")
    assert cfg.wan_interfaces() == ("eth0", "wlan0")
    monkeypatch.setenv("BACKUP_IFACE", bad)
    assert cfg.wan_interfaces() == ("eth0", "wlan0")


def test_labels_come_from_failover_conf(conf: Path):
    # docs/how-to/configure-web-ui.md tells operators to set them there.
    conf.write_text(
        'FAILOVER_WEB_LABEL_PRIMARY=DSL\nFAILOVER_WEB_LABEL_BACKUP="Phone hotspot"\n',
        encoding="utf-8",
    )
    assert cfg.wan_labels() == ("DSL", "Phone hotspot")


def test_label_environment_overrides_failover_conf(conf: Path, monkeypatch):
    conf.write_text("FAILOVER_WEB_LABEL_BACKUP=LTE\n", encoding="utf-8")
    monkeypatch.setenv("FAILOVER_WEB_LABEL_BACKUP", "5G")
    assert cfg.wan_labels() == ("Primary", "5G")
