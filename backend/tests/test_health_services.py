"""/health's `services`: the paths of the extras behind the front door (docs/one-server-scope.md section 4), from the switches Compose passes on."""

import pytest
from fastapi.testclient import TestClient

from app.main import app
from tests.conftest import TEST_API_KEY

client = TestClient(app)
SWITCHES = ("DIDSA_STORAGE", "DIDSA_SESSIONS", "DIDSA_BROWSER")


@pytest.fixture(autouse=True)
def _no_extras(monkeypatch):
    for name in (*SWITCHES, "PROJECT_STORE_URL", "SESSION_HUB_URL"):
        monkeypatch.delenv(name, raising=False)


def _health() -> dict:
    response = client.get("/health", headers={"X-API-Key": TEST_API_KEY})
    assert response.status_code == 200
    return response.json()


def test_a_server_started_without_the_switches_lists_nothing():
    assert _health()["services"] == {}


def test_every_extra_that_is_on_is_listed_with_its_path(monkeypatch):
    for name in SWITCHES:
        monkeypatch.setenv(name, "on")
    assert _health()["services"] == {"store": "/store", "sessions": "/sessions", "browser": "/browser"}


def test_one_extra_alone(monkeypatch):
    monkeypatch.setenv("DIDSA_SESSIONS", "on")
    assert _health()["services"] == {"sessions": "/sessions"}


@pytest.mark.parametrize("value", ["", "off", "yes", "true", "1", "ON"])
def test_only_on_turns_one_on(monkeypatch, value):
    # The same rule as the Compose profiles: anything else leaves the service stopped, so it must not be listed.
    monkeypatch.setenv("DIDSA_STORAGE", value)
    assert _health()["services"] == {}


def test_the_old_address_fields_never_carry_a_path(monkeypatch):
    # Today's app saves `project_store` and `session_hub` as whole addresses.
    for name in SWITCHES:
        monkeypatch.setenv(name, "on")
    body = _health()
    assert "project_store" not in body and "session_hub" not in body
    monkeypatch.setenv("PROJECT_STORE_URL", "https://store.example.test")
    assert _health()["project_store"] == "https://store.example.test"
