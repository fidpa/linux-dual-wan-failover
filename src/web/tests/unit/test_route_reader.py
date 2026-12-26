"""Unit tests for the route_reader module, against a stand-in for ``ip``."""

from __future__ import annotations

import time

import pytest

from web import config as cfg
from web.readers import route_reader

from ..conftest import write_ip_stub


def test_names_the_interface_of_the_route(fixtures_dir):
    write_ip_stub(
        fixtures_dir / "ip",
        """echo '[{"dst":"8.8.8.8","gateway":"192.0.2.1","dev":"lte0"}]'""",
    )
    assert route_reader.read_active_interface() == ("lte0", None)


def test_asks_for_the_ipv4_route_to_the_probe_address(fixtures_dir):
    seen = fixtures_dir / "argv"
    write_ip_stub(
        fixtures_dir / "ip", f"""echo "$*" > {seen}; echo '[{{"dev":"eth0"}}]'"""
    )
    route_reader.read_active_interface()
    assert seen.read_text().strip() == f"-json -4 route get {cfg.ROUTE_PROBE_ADDRESS}"


@pytest.mark.parametrize("answer", ["Network is unreachable", "No route to host"])
def test_no_route_is_not_an_error(fixtures_dir, answer):
    write_ip_stub(
        fixtures_dir / "ip", f"echo 'RTNETLINK answers: {answer}' >&2; exit 2"
    )
    assert route_reader.read_active_interface() == (None, None)


def test_other_failure_names_the_reason(fixtures_dir):
    write_ip_stub(
        fixtures_dir / "ip",
        "echo 'RTNETLINK answers: Operation not permitted' >&2; exit 2",
    )
    interface, error = route_reader.read_active_interface()
    assert interface is None
    assert "Operation not permitted" in error


def test_missing_binary_names_the_path(fixtures_dir, monkeypatch):
    monkeypatch.setattr(cfg, "IP_BINARY", str(fixtures_dir / "absent"))
    interface, error = route_reader.read_active_interface()
    assert interface is None
    assert str(fixtures_dir / "absent") in error


def test_hanging_lookup_is_cut_off(fixtures_dir, monkeypatch):
    monkeypatch.setattr(cfg, "ROUTE_LOOKUP_TIMEOUT_SECONDS", 0.2)
    write_ip_stub(fixtures_dir / "ip", "exec sleep 5")
    started = time.monotonic()
    interface, error = route_reader.read_active_interface()
    assert time.monotonic() - started < 2
    assert interface is None
    assert "timed out" in error


@pytest.mark.parametrize(
    "output",
    ["", "not json", "[]", "{}", "[{}]", '[{"dev": 7}]', '[{"dev": ""}]', "null"],
)
def test_unusable_output_is_an_error(fixtures_dir, output):
    write_ip_stub(fixtures_dir / "ip", f"echo '{output}'")
    interface, error = route_reader.read_active_interface()
    assert interface is None
    assert "no interface" in error
