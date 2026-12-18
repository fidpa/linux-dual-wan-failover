"""Integration tests for POST /api/restart-monitor."""

from __future__ import annotations

import json
from pathlib import Path

import pytest

from web.middleware import rate_limit
from web.middleware.csrf import CSRF_COOKIE_NAME, CSRF_HEADER_NAME

RESTART_OK = {"ok": True, "returncode": 0, "stdout": "", "stderr": ""}


@pytest.fixture(autouse=True)
def _clean_rate_limit():
    rate_limit.reset_for_tests()
    yield
    rate_limit.reset_for_tests()


def _patch_alerts(monkeypatch):
    sent: list[tuple[str, str]] = []

    def fake_send(alert_type, message, **kwargs):
        sent.append((alert_type, message))
        return True

    monkeypatch.setattr("web.app.dispatcher.send", fake_send)
    return sent


def _patch_restart(monkeypatch, result: dict):
    """Replace systemctl with a fixed result shaped like restart_target_service()."""
    monkeypatch.setattr(
        "web.app.service_controller.restart_failover_monitor",
        lambda *args, **kwargs: dict(result),
    )


def _csrf_post(client, path: str):
    client.get("/api/state")
    cookie_obj = client.get_cookie(CSRF_COOKIE_NAME)
    assert cookie_obj is not None, "CSRF cookie was not issued"
    headers = {CSRF_HEADER_NAME: cookie_obj.value, "Origin": "http://localhost"}
    return client.post(path, headers=headers)


def _audit_events(fixtures_dir: Path) -> list[str]:
    lines = (fixtures_dir / "audit.log").read_text().splitlines()
    return [json.loads(ln)["event"] for ln in lines if ln.strip()]


def test_successful_restart_returns_200(client, fixtures_dir, monkeypatch):
    sent = _patch_alerts(monkeypatch)
    _patch_restart(monkeypatch, RESTART_OK)

    resp = _csrf_post(client, "/api/restart-monitor")

    assert resp.status_code == 200
    assert resp.get_json()["status"] == "ok"
    events = _audit_events(fixtures_dir)
    assert "restart_monitor_succeeded" in events
    assert "restart_monitor_failed" not in events
    assert sent == [("WARN_FAILOVER", "failover-monitor restarted via web-ui")]


def test_failed_restart_returns_500_with_stderr(client, fixtures_dir, monkeypatch):
    sent = _patch_alerts(monkeypatch)
    _patch_restart(
        monkeypatch,
        {"ok": False, "returncode": 1, "stdout": "", "stderr": "Unit not found."},
    )

    resp = _csrf_post(client, "/api/restart-monitor")

    assert resp.status_code == 500
    body = resp.get_json()
    assert body["error"] == "restart_failed"
    assert body["returncode"] == 1
    assert "restart_monitor_failed" in _audit_events(fixtures_dir)
    assert len(sent) == 1
    assert sent[0][0] == "WARN_FAILOVER"
    assert "Unit not found." in sent[0][1]


def test_restart_is_rate_limited(client, monkeypatch):
    _patch_alerts(monkeypatch)
    _patch_restart(monkeypatch, RESTART_OK)

    assert _csrf_post(client, "/api/restart-monitor").status_code == 200
    assert _csrf_post(client, "/api/restart-monitor").status_code == 429
