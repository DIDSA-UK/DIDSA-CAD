"""Behind the front door (docs/one-server-scope.md) every socket comes from the front door's address: wrong join codes are counted against the
address it forwards, so that one device's mistakes do not block everyone, and the forwarded address is believed from the front door only."""

import asyncio

from fastapi.testclient import TestClient

from app import api
from app.api import create_app
from app.hub import Hub, Limits

# `localhost` stands in for the front door's service name, and 127.0.0.1 for its address.
FRONT_DOOR = "localhost"


class _Socket:
    def __init__(self, peer, forwarded=None):
        self.client = type("Client", (), {"host": peer})() if peer else None
        self.headers = {} if forwarded is None else {"x-forwarded-for": forwarded}


def _remote(socket, front_door=FRONT_DOOR):
    return asyncio.run(api._remote_address(socket, front_door))


def test_from_the_front_door_the_forwarded_address_counts():
    assert _remote(_Socket("127.0.0.1", "192.168.1.7")) == "192.168.1.7"


def test_only_the_last_forwarded_address_counts_since_the_front_door_writes_it():
    assert _remote(_Socket("127.0.0.1", "203.0.113.9, 192.168.1.7")) == "192.168.1.7"


def test_a_device_that_reaches_the_hub_directly_cannot_choose_its_address():
    assert _remote(_Socket("192.168.1.7", "203.0.113.9")) == "192.168.1.7"


def test_without_a_front_door_or_a_header_it_is_the_socket_s_own_address():
    assert _remote(_Socket("127.0.0.1", "203.0.113.9"), front_door="") == "127.0.0.1"
    assert _remote(_Socket("127.0.0.1")) == "127.0.0.1"
    assert _remote(_Socket(None)) == "?"


def test_a_front_door_that_does_not_resolve_is_not_believed():
    assert _remote(_Socket("127.0.0.1", "203.0.113.9"), front_door="no-such-host.invalid") == "127.0.0.1"


def test_one_device_s_wrong_codes_do_not_block_another_s_through_the_front_door(monkeypatch):
    async def forwarded(websocket, front_door):
        assert front_door == FRONT_DOOR
        return websocket.headers["x-forwarded-for"]

    monkeypatch.setattr(api, "_remote_address", forwarded)
    client = TestClient(create_app(Hub(limits=Limits(bad_code_limit=2)), "key", tick_s=3600, front_door=FRONT_DOOR))

    def join(address):
        with client.websocket_connect("/ws", headers={"x-forwarded-for": address}) as ws:
            ws.send_json({"t": "join", "proto": 1, "code": "ZZZZZZ"})
            return ws.receive_json()["code"]

    assert [join("192.168.1.7") for _ in range(3)] == ["bad_code", "bad_code", "rate_limited"]
    assert join("192.168.1.8") == "bad_code"
