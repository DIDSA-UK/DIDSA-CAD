"""The running stack, through the front door on port 8000 (CI: .github/workflows/one-server.yml). Skipped unless STACK_URL names a server.

Keys come from CAD_KEY, STORE_KEY, HUB_KEY and BROWSER_KEY (all but the first default to it); STACK_EXTRAS lists what is on ("store sessions").
Run from the repository folder with the .env (or COMPOSE_FILE) that started the stack, since some tests read logs and stop a service.
The last test leaves the project store stopped and the hub refusing this machine's join codes: recreate the containers before running again.
"""

import hashlib
import json
import os
import subprocess
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

import pytest

URL = os.environ.get("STACK_URL", "").rstrip("/")
if not URL:
    pytest.skip("STACK_URL is not set: there is no running stack to test", allow_module_level=True)

from websockets.exceptions import ConnectionClosed, InvalidStatus  # noqa: E402
from websockets.sync.client import connect  # noqa: E402

CAD_KEY = os.environ["CAD_KEY"]
STORE_KEY = os.environ.get("STORE_KEY") or CAD_KEY
HUB_KEY = os.environ.get("HUB_KEY") or CAD_KEY
BROWSER_KEY = os.environ.get("BROWSER_KEY") or CAD_KEY
EXTRAS = os.environ.get("STACK_EXTRAS", "store sessions").split()
WS = URL.replace("http", "ws", 1)
HOST = URL.rsplit(":", 1)[0]
OLD_PORTS = {"store": 8200, "sessions": 8300, "browser": 8100}
UPLOAD_BYTES = 200 * 1024 * 1024  # the store's default limit for one file


def _needs(extra):
    return pytest.mark.skipif(extra not in EXTRAS, reason=f"{extra} is off")


def _request(path, key=CAD_KEY, method="GET", data=None, headers=None, url=URL):
    sent = {"X-API-Key": key, **(headers or {})}
    request = urllib.request.Request(url + path, data=data, method=method, headers=sent)
    try:
        with urllib.request.urlopen(request, timeout=300) as reply:
            return reply.status, reply.read()
    except urllib.error.HTTPError as error:
        return error.code, error.read()


def _compose(*args):
    return subprocess.run(["docker", "compose", *args], capture_output=True, text=True, check=True).stdout


@pytest.fixture(scope="session", autouse=True)
def _up():
    """Wait for every service that should be on: a container that has started is not yet listening."""
    paths = [("/health", CAD_KEY)]
    paths += [(f"/{extra}/health", key) for extra, key in (("store", STORE_KEY), ("sessions", HUB_KEY), ("browser", BROWSER_KEY)) if extra in EXTRAS]
    deadline = time.monotonic() + 120
    for path, key in paths:
        while True:
            try:
                status = _request(path, key)[0]
            except OSError as error:
                status = str(error)
            if status == 200:
                break
            assert time.monotonic() < deadline, f"{path} still answers {status}"
            time.sleep(1)


def test_cad_answers_and_lists_the_extras_that_are_on():
    status, body = _request("/health")
    health = json.loads(body)
    assert status == 200 and health["status"] == "ok"
    assert health["services"] == {extra: f"/{extra}" for extra in EXTRAS}
    assert "project_store" not in health and "session_hub" not in health  # the old fields never carry a path


def test_a_cad_call_arrives_with_its_body_and_headers():
    own = {"Content-Type": "application/json", "X-Document-Session": uuid.uuid4().hex}
    status, body = _request("/sketch/sketches", method="POST", data=json.dumps({"plane": "XY"}).encode(), headers=own)
    assert status == 201, body
    sketch = "/sketch/sketches/" + json.loads(body)["id"]
    assert _request(sketch, headers=own)[0] == 200
    assert _request(sketch, headers={"X-Document-Session": uuid.uuid4().hex})[0] == 404


def test_a_wrong_key_is_refused():
    assert _request("/health", "wrong")[0] == 401
    for extra, path in (("store", "/store/projects"), ("sessions", "/sessions/health")):
        if extra in EXTRAS:
            assert _request(path, "wrong")[0] == 401, path
    if "store" in EXTRAS and STORE_KEY != CAD_KEY:  # an extra with a key of its own does not take the CAD key
        assert _request("/store/projects", CAD_KEY)[0] == 401


def _project():
    name = f"Stack {uuid.uuid4().hex[:8]}"
    status, body = _request("/store/projects", STORE_KEY, "POST", json.dumps({"name": name}).encode(), {"Content-Type": "application/json"})
    assert status == 201, body
    return "/store/projects/" + urllib.parse.quote(name)


@_needs("store")
@pytest.mark.parametrize("size", [1, UPLOAD_BYTES])
def test_a_file_saved_through_the_front_door_is_read_back_identical(size):
    project = _project()
    path = project + "/files/" + urllib.parse.quote("a folder #1/my part.bin")
    saved = os.urandom(1024) * (size // 1024) if size >= 1024 else b"x"
    status, body = _request(path, STORE_KEY, "PUT", saved, {"If-None-Match": "*"})
    assert status == 201, body
    assert json.loads(body)["sha256"] == hashlib.sha256(saved).hexdigest()
    status, back = _request(path, STORE_KEY)
    assert status == 200 and hashlib.sha256(back).hexdigest() == hashlib.sha256(saved).hexdigest()
    # The query arrives too: the store refuses a limit of 0.
    assert [_request(f"{project}/changes?limit={limit}", STORE_KEY)[0] for limit in (1, 0)] == [200, 422]


@pytest.mark.parametrize("extra", list(OLD_PORTS))
def test_the_old_ports_still_answer(extra):
    if extra not in EXTRAS:
        pytest.skip(f"{extra} is off")
    key = {"store": STORE_KEY, "sessions": HUB_KEY, "browser": BROWSER_KEY}[extra]
    assert _request("/health", key, url=f"{HOST}:{OLD_PORTS[extra]}")[0] == 200


@pytest.mark.parametrize("extra", list(OLD_PORTS))
def test_an_extra_that_is_off_is_not_reached_through_the_front_door(extra):
    if extra in EXTRAS:
        pytest.skip(f"{extra} is on")
    status, body = _request(f"/{extra}/health")
    assert status == 404 and b"Switched off" in body


@_needs("browser")
def test_the_browser_relay_refuses_a_wrong_key_and_none():
    for headers in ({"X-API-Key": "wrong"}, {}):
        with pytest.raises((InvalidStatus, ConnectionClosed)):
            with connect(f"{WS}/browser/ws", additional_headers=headers, open_timeout=60) as ws:
                ws.send(json.dumps({"id": 1, "method": "Runtime.evaluate", "params": {"expression": "1"}}))
                ws.recv(timeout=30)


@_needs("browser")
def test_a_browser_websocket_opens_and_answers():
    with connect(f"{WS}/browser/ws", additional_headers={"X-API-Key": BROWSER_KEY}, open_timeout=60) as ws:
        ws.send(json.dumps({"id": 1, "method": "Runtime.evaluate", "params": {"expression": "6 * 7", "returnByValue": True}}))
        for _ in range(50):
            message = json.loads(ws.recv(timeout=30))
            if message.get("id") == 1:
                break
        assert message["result"]["result"]["value"] == 42


def _until(ws, kind):
    for _ in range(20):
        message = json.loads(ws.recv(timeout=10))
        if message["t"] == kind:
            return message
    raise AssertionError(f"no {kind}")


def _join(code, name="Sam"):
    ws = connect(f"{WS}/sessions/ws")
    ws.send(json.dumps({"t": "join", "proto": 1, "code": code, "name": name, "device": "phone"}))
    return ws


@_needs("sessions")
def test_a_live_session_opens_and_stays_open():
    with connect(f"{WS}/sessions/ws", additional_headers={"X-API-Key": HUB_KEY}) as presenter:
        presenter.send(json.dumps({"t": "host", "proto": 1, "name": "Alex", "device": "desktop",
                                   "model": {"kind": "backend", "root_part_id": "root", "rev": 1}, "backend_url": URL, "view_token": "token"}))
        code = _until(presenter, "welcome")["room"]["code"]
        with _join(code) as observer:
            assert _until(observer, "welcome")["you"]["role"] == "observer"
            for n in range(1, 5):  # past the hub's 30 s of silence: pings must keep arriving, and the sockets stay open
                time.sleep(10)
                for ws in (presenter, observer):
                    ws.send(json.dumps({"t": "ping", "n": n}))
                assert _until(presenter, "pong")["n"] == n and _until(observer, "pong")["n"] == n
            presenter.send(json.dumps({"t": "end"}))
            assert _until(observer, "end")["reason"] == "ended"


@_needs("sessions")
def test_a_wrong_key_cannot_host():
    with pytest.raises((InvalidStatus, ConnectionClosed)):
        with connect(f"{WS}/sessions/ws", additional_headers={"X-API-Key": "wrong"}) as ws:
            ws.recv(timeout=10)


@_needs("sessions")
def test_the_hub_counts_wrong_join_codes_against_the_device_not_the_front_door():
    for _ in range(10):
        with _join("ZZZZZZ") as ws:
            assert _until(ws, "error")["code"] == "bad_code"
    with _join("ZZZZZZ") as ws:
        assert _until(ws, "error")["code"] == "rate_limited"
    container = _compose("ps", "-q", "front-door").strip()
    front_door = subprocess.run(["docker", "inspect", "-f", "{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}", container],
                                capture_output=True, text=True, check=True).stdout.split()
    refused = [line.split("refusing ")[1].split()[0] for line in _compose("logs", "session-hub").splitlines() if "refusing " in line]
    assert refused and refused[-1] not in front_door, f"refused {refused}, front door {front_door}"


def test_no_key_is_written_to_the_front_door_s_log_and_cad_carries_on_without_the_store():
    if "store" not in EXTRAS:
        pytest.skip("store is off")
    _compose("stop", "project-store")
    assert _request("/store/health", STORE_KEY)[0] == 502
    assert _request("/health")[0] == 200
    log = _compose("logs", "front-door")
    assert "/health" in log  # the failure was logged ...
    assert not any(key in log for key in (CAD_KEY, STORE_KEY))  # ... without the headers that hold the key
