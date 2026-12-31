"""API tests. A fake agent replaces VMware, so they run anywhere."""

import httpx
import pytest
from fastapi import HTTPException
from fastapi.testclient import TestClient

from app import main

VALID = {"name": "web-01", "cpu": 2, "memory_mb": 2048, "disk_gb": 25, "source": "iso"}


class FakeAgent:
    def __init__(self):
        self.calls = []
        self.error = None

    def call(self, method, path, body=None, timeout=0):
        self.calls.append((method, path, body))
        if self.error:
            raise self.error
        if path == "/health":
            return {"vmware_version": "17", "host_cpus": 4}
        if (method, path) == ("GET", "/vms"):
            return {"vms": [{"name": "web-01", "state": "powered_on"}]}
        return {"name": "web-01"}


@pytest.fixture
def agent():
    fake = FakeAgent()
    main.app.dependency_overrides[main.get_agent] = lambda: fake
    yield fake
    main.app.dependency_overrides.clear()


client = TestClient(main.app)


def test_list(agent):
    assert client.get("/api/vms").json()[0]["state"] == "powered_on"


def test_cpu_limit_never_exceeds_host(agent):
    assert client.get("/api/environment").json()["limits"]["cpu"] == [1, 4]


def test_create(agent):
    assert client.post("/api/vms", json=VALID).status_code == 201
    assert agent.calls == [("POST", "/vms", VALID)]


@pytest.mark.parametrize(
    "change",
    [
        {"name": "ab"},
        {"name": "1web"},
        {"name": "web-"},
        {"name": "my vm"},
        {"name": "../evil"},
        {"name": 'a"b'},
        {"name": "web-01\n"},
        {"name": "a" * 41},
        {"cpu": 0},
        {"cpu": 999},
        {"cpu": "two"},
        {"memory_mb": 512},
        {"memory_mb": 2050},
        {"memory_mb": 10**9},
        {"disk_gb": 5},
        {"disk_gb": 10**6},
        {"source": "windows"},
    ],
)
def test_create_rejects_invalid_values(agent, change):
    response = client.post("/api/vms", json={**VALID, **change})
    assert response.status_code == 422
    assert isinstance(response.json()["detail"], str)
    assert agent.calls == []


def test_update_sends_only_changed_fields(agent):
    assert client.patch("/api/vms/web-01", json={"cpu": 4}).status_code == 200
    assert agent.calls == [("PATCH", "/vms/web-01", {"cpu": 4})]


def test_update_rejects_empty_request(agent):
    assert client.patch("/api/vms/web-01", json={}).status_code == 422


@pytest.mark.parametrize("query", ["", "?confirm=web-02"])
def test_delete_needs_confirmation(agent, query):
    assert client.delete("/api/vms/web-01" + query).status_code == 400
    assert agent.calls == []


def test_delete(agent):
    assert client.delete("/api/vms/web-01?confirm=web-01").status_code == 200
    assert agent.calls == [("DELETE", "/vms/web-01", None)]


@pytest.mark.parametrize("action", ["on", "shutdown", "reboot", "off", "reset", "suspend"])
def test_power(agent, action):
    assert client.post("/api/vms/web-01/power", json={"action": action}).status_code == 200


def test_power_rejects_unknown_action(agent):
    assert client.post("/api/vms/web-01/power", json={"action": "explode"}).status_code == 422


def test_agent_error_reaches_the_user(agent):
    agent.error = HTTPException(409, "The VM is already powered on.")
    response = client.post("/api/vms/web-01/power", json={"action": "on"})
    assert (response.status_code, response.json()["detail"]) == (409, "The VM is already powered on.")


def test_unreachable_agent_gives_clear_message(monkeypatch):
    def refuse(*args, **kwargs):
        raise httpx.ConnectError("refused")

    monkeypatch.setattr(httpx, "request", refuse)
    response = client.get("/api/vms")
    assert response.status_code == 503
    assert "start-agent.ps1" in response.json()["detail"]
