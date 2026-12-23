import importlib
import re
import shutil
import sqlite3
import sys

import pytest

from tests.conftest import HEADERS


def test_every_route_needs_the_key_health_included(store, client):
    from fastapi.testclient import TestClient

    from app.api import create_app

    bare = TestClient(create_app(store, "test-store-key"))
    wrong = TestClient(create_app(store, "test-store-key"), headers={"X-API-Key": "nope"})
    requests = [
        ("get", "/health"),
        ("get", "/projects"),
        ("post", "/projects"),
        ("get", "/projects/p/tree"),
        ("get", "/projects/p/files/a.didsa"),
        ("put", "/projects/p/files/a.didsa"),
        ("delete", "/projects/p/files/a.didsa"),
        ("post", "/projects/p/commit"),
        ("post", "/projects/p/uploads"),
        ("get", "/projects/p/files/a.didsa/versions"),
        ("get", "/projects/p/files/a.didsa/versions/1"),
        ("get", "/projects/p/changes"),
        ("get", "/projects/p/parts/x"),
    ]
    for method, url in requests:
        for who in (bare, wrong):
            response = getattr(who, method)(url)
            assert response.status_code == 401, (method, url)
    assert client.get("/health").status_code == 200


def test_health_body(client):
    body = client.get("/health").json()
    assert body["status"] == "ok"
    assert isinstance(body["version"], str) and "commit.all_or_nothing" in body["api_features"]
    assert "key" not in str(body).lower()


def _health(root, clock):
    from fastapi.testclient import TestClient

    from app.api import create_app
    from app.store import Store

    store = Store(root, clock=clock)
    try:
        body = TestClient(create_app(store, "k"), headers={"X-API-Key": "k"}).get("/health").json()
    finally:
        store.close()
    return body["store_id"], body["instance"]


def test_the_store_id_survives_a_restart_and_the_instance_does_not(tmp_path, clock):
    root = str(tmp_path / "root")
    first, second = _health(root, clock), _health(root, clock)
    assert first[0] == second[0]
    assert first[1] != second[1]
    assert all(re.fullmatch(r"[0-9a-f]{32}", value) for value in (*first, *second))


def test_a_copied_store_has_the_same_id_and_another_instance_and_a_new_store_neither(tmp_path, clock):
    original = _health(str(tmp_path / "root"), clock)
    shutil.copytree(tmp_path / "root", tmp_path / "copy")
    copy = _health(str(tmp_path / "copy"), clock)
    other = _health(str(tmp_path / "other"), clock)
    assert copy[0] == original[0] and copy[1] != original[1]
    assert other[0] != original[0] and other[1] != original[1]


def test_a_store_made_before_ids_gets_one_and_keeps_it(tmp_path, clock):
    root = tmp_path / "root"
    _health(str(root), clock)
    db = sqlite3.connect(root / ".didsa-store" / "store.sqlite")
    db.execute("DROP TABLE about")
    db.commit()
    db.close()
    made = _health(str(root), clock)[0]
    assert made and _health(str(root), clock)[0] == made


def test_the_id_and_instance_do_not_change_while_it_runs(client):
    first, second = client.get("/health").json(), client.get("/health").json()
    assert (first["store_id"], first["instance"]) == (second["store_id"], second["instance"])


def _fresh_main(monkeypatch, **env):
    for name in ("PROJECT_STORE_API_KEY", "PROJECT_STORE_ROOT"):
        monkeypatch.delenv(name, raising=False)
    for name, value in env.items():
        monkeypatch.setenv(name, value)
    sys.modules.pop("app.main", None)
    return importlib.import_module("app.main")


def test_refuses_to_start_without_a_key(monkeypatch, tmp_path):
    with pytest.raises(RuntimeError, match="PROJECT_STORE_API_KEY"):
        _fresh_main(monkeypatch, PROJECT_STORE_ROOT=str(tmp_path / "r"))
    sys.modules.pop("app.main", None)


def test_refuses_to_start_without_a_root(monkeypatch):
    with pytest.raises(RuntimeError, match="PROJECT_STORE_ROOT"):
        _fresh_main(monkeypatch, PROJECT_STORE_API_KEY="k")
    sys.modules.pop("app.main", None)


def test_starts_with_both_and_serves(monkeypatch, tmp_path):
    from fastapi.testclient import TestClient

    module = _fresh_main(monkeypatch, PROJECT_STORE_API_KEY="k", PROJECT_STORE_ROOT=str(tmp_path / "r"))
    try:
        assert TestClient(module.app).get("/health", headers={"X-API-Key": "k"}).status_code == 200
        assert TestClient(module.app).get("/health").status_code == 401
    finally:
        module.app.state.store.close()
        sys.modules.pop("app.main", None)
