"""What docker-compose.example.yml selects for each kind of .env, and what check-settings.sh refuses. Needs `docker compose`, but no daemon.

    python -m pytest front-door/tests/test_compose.py
"""

import json
import os
import shutil
import subprocess
from pathlib import Path

import pytest

ROOT = Path(__file__).resolve().parents[2]
ALWAYS = {"check-settings", "front-door", "cad-backend"}
EXTRAS = {"STORAGE": "project-store", "SESSIONS": "session-hub", "BROWSER": "browser-relay"}
KEYS = {"project-store": "PROJECT_STORE_API_KEY", "session-hub": "SESSION_HUB_API_KEY", "browser-relay": "BROWSER_RELAY_API_KEY"}
EXAMPLE = (ROOT / ".env.example").read_text(encoding="utf-8")


def _compose(folder: Path, env_file: str, *args: str) -> subprocess.CompletedProcess:
    """`docker compose <args>` as a user runs it: in a folder with the compose file and a .env, and nothing in the shell that could stand in for either."""
    shutil.copy(ROOT / "docker-compose.example.yml", folder)
    (folder / ".env").write_text(env_file, encoding="utf-8")
    clean = {name: os.environ[name] for name in ("PATH", "HOME", "DOCKER_CONFIG") if name in os.environ}
    # A file that names no COMPOSE_FILE (today's four keys) is run with -f, as today's guide says.
    files = [] if "\nCOMPOSE_FILE=" in "\n" + env_file else ["-f", "docker-compose.example.yml"]
    return subprocess.run(["docker", "compose", *files, *args], cwd=folder, env=clean, capture_output=True, text=True)


def _services(folder: Path, env_file: str) -> dict:
    done = _compose(folder, env_file, "config", "--format", "json")
    assert done.returncode == 0, done.stderr
    return json.loads(done.stdout)["services"]


def _example(*extras: str, key: str = "one-key") -> str:
    """.env.example, edited as its own comments say."""
    text = EXAMPLE.replace("CAD_API_KEY=pick-a-long-random-key", f"CAD_API_KEY={key}")
    for extra in extras:
        assert f"#DIDSA_{extra}=on" in text
        text = text.replace(f"#DIDSA_{extra}=on", f"DIDSA_{extra}=on")
    return text


def _key_of(services: dict, name: str) -> str:
    return services[name]["environment"][KEYS[name]]


def test_the_example_as_it_stands_starts_cad_alone(tmp_path):
    assert set(_services(tmp_path, EXAMPLE)) == ALWAYS


@pytest.mark.parametrize("extra", list(EXTRAS))
def test_each_extra_alone(tmp_path, extra):
    services = _services(tmp_path, _example(extra))
    assert set(services) == ALWAYS | {EXTRAS[extra]}
    assert _key_of(services, EXTRAS[extra]) == "one-key"
    assert services["cad-backend"]["environment"][f"DIDSA_{extra}"] == "on"


def test_every_extra_with_one_key(tmp_path):
    services = _services(tmp_path, _example(*EXTRAS))
    assert set(services) == ALWAYS | set(EXTRAS.values())
    assert {_key_of(services, name) for name in KEYS} == {"one-key"}


def test_four_keys_are_each_used(tmp_path):
    four = "CAD_API_KEY=a\nBROWSER_RELAY_API_KEY=b\nPROJECT_STORE_API_KEY=c\nSESSION_HUB_API_KEY=d\n"
    assert set(_services(tmp_path, four)) == ALWAYS  # today's file as it is: the extras are now switched on by name
    switched = four + "DIDSA_STORAGE=on\nDIDSA_SESSIONS=on\nDIDSA_BROWSER=on\nCOMPOSE_PROFILES=storage-on,sessions-on,browser-on\n"
    services = _services(tmp_path, switched)
    assert services["cad-backend"]["environment"]["CAD_API_KEY"] == "a"
    assert [_key_of(services, name) for name in ("browser-relay", "project-store", "session-hub")] == ["b", "c", "d"]


@pytest.mark.parametrize("env_file", ["", "PROJECT_STORE_API_KEY=c\n", _example(*EXTRAS, key="")])
def test_a_missing_key_is_refused(tmp_path, env_file):
    done = _compose(tmp_path, env_file, "config")
    assert done.returncode != 0 and "set CAD_API_KEY" in done.stderr


def test_nothing_that_listens_starts_before_the_settings_are_checked(tmp_path):
    # Compose starts services side by side, so each needs to wait itself: an extra that did not would come up with the example's key.
    services = _services(tmp_path, _example(*EXTRAS))
    for name in ("front-door", *EXTRAS.values()):
        assert services[name]["depends_on"]["check-settings"]["condition"] == "service_completed_successfully", name
    assert "front-door" in services["cad-backend"]["depends_on"]


def test_up_cad_backend_alone_brings_the_front_door(tmp_path):
    done = _compose(tmp_path, "CAD_API_KEY=a\n", "config", "--services", "cad-backend")
    assert set(done.stdout.split()) == ALWAYS, done.stderr


def test_ports(tmp_path):
    services = _services(tmp_path, _example(*EXTRAS))
    published = {name: [port["published"] for port in service.get("ports", [])] for name, service in services.items()}
    # Port 8000 is the front door's now; the extras keep their old ports for devices that already use them.
    assert published == {
        "check-settings": [], "front-door": ["8000"], "cad-backend": [],
        "browser-relay": ["8100"], "project-store": ["8200"], "session-hub": ["8300"],
    }


def test_the_slicer_can_be_left_out_from_env(tmp_path):
    assert _services(tmp_path, "CAD_API_KEY=a\n")["cad-backend"]["build"]["args"] == {"WITH_SLICER": "1"}
    assert _services(tmp_path, "CAD_API_KEY=a\nWITH_SLICER=0\n")["cad-backend"]["build"]["args"] == {"WITH_SLICER": "0"}


def test_git_ignores_env_but_not_the_example():
    ignored = lambda name: subprocess.run(["git", "check-ignore", "-q", "--no-index", name], cwd=ROOT).returncode == 0
    assert ignored(".env") and ignored(".env.local") and not ignored(".env.example")


def _check_settings(**env: str) -> subprocess.CompletedProcess:
    return subprocess.run(["sh", str(ROOT / "front-door" / "check-settings.sh")], env={"PATH": os.environ["PATH"], **env}, capture_output=True, text=True)


@pytest.mark.parametrize("env", [
    {},
    {"DIDSA_STORAGE": "off", "DIDSA_SESSIONS": "", "COMPOSE_PROFILES": "storage-on,sessions-on,browser-on"},
    {"DIDSA_STORAGE": "on", "DIDSA_SESSIONS": "on", "DIDSA_BROWSER": "on", "COMPOSE_PROFILES": "storage-on,sessions-on,browser-on"},
    {"DIDSA_BROWSER": "on", "COMPOSE_PROFILES": "*"},
])
def test_settings_that_mean_what_they_say_pass(env):
    done = _check_settings(**env)
    assert (done.returncode, done.stdout) == (0, "")


def test_the_example_s_key_is_refused():
    assert "CAD_API_KEY=pick-a-long-random-key" in EXAMPLE
    done = _check_settings(CAD_API_KEY="pick-a-long-random-key")
    assert done.returncode == 1 and "still the example's" in done.stdout
    assert _check_settings(CAD_API_KEY="my own long key").returncode == 0


@pytest.mark.parametrize("value", ["yes", "true", "1", "ON", "On"])
@pytest.mark.parametrize("switch", ["DIDSA_STORAGE", "DIDSA_SESSIONS", "DIDSA_BROWSER"])
def test_anything_but_on_is_named_and_refused(switch, value):
    done = _check_settings(**{switch: value, "COMPOSE_PROFILES": "storage-on,sessions-on,browser-on"})
    assert done.returncode == 1 and f"{switch}={value}" in done.stdout


@pytest.mark.parametrize("profiles", ["", "sessions-on,browser-on", "storage-one"])
def test_a_switch_without_its_profile_is_refused(profiles):
    done = _check_settings(DIDSA_STORAGE="on", COMPOSE_PROFILES=profiles)
    assert done.returncode == 1 and "COMPOSE_PROFILES does not name storage-on" in done.stdout


OWN_KEYS = {"DIDSA_STORAGE": "PROJECT_STORE_API_KEY", "DIDSA_SESSIONS": "SESSION_HUB_API_KEY", "DIDSA_BROWSER": "BROWSER_RELAY_API_KEY"}


@pytest.mark.parametrize("switch", OWN_KEYS)
def test_a_key_left_from_before_the_switches_is_mentioned_and_cad_still_starts(switch):
    key = OWN_KEYS[switch]
    done = _check_settings(**{f"HAS_{key}": "yes"})
    assert done.returncode == 0
    assert f"{key} is set, but {switch} is not" in done.stdout
    for value in ("on", "off"):
        done = _check_settings(**{f"HAS_{key}": "yes", switch: value, "COMPOSE_PROFILES": "storage-on,sessions-on,browser-on"})
        assert (done.returncode, done.stdout) == (0, "")


def test_the_check_is_told_that_there_is_a_key_and_never_the_key(tmp_path):
    text = "CAD_API_KEY=cad\nPROJECT_STORE_API_KEY=store-secret\nSESSION_HUB_API_KEY=hub-secret\n"
    told = _services(tmp_path, text)["check-settings"]["environment"]
    assert told["HAS_PROJECT_STORE_API_KEY"] == told["HAS_SESSION_HUB_API_KEY"] == "yes"
    assert told["HAS_BROWSER_RELAY_API_KEY"] == ""
    assert "secret" not in str(told)
