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
CHECK_SETTINGS = "check-settings.to-see-why-run.docker-compose-logs"
CHECK_EXTRAS = "check-extras.to-see-why-run.docker-compose-logs"
ALWAYS = {CHECK_SETTINGS, CHECK_EXTRAS, "front-door", "cad-backend"}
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
    assert done.returncode != 0 and "copy the file .env.example to .env, set CAD_API_KEY" in done.stderr


def test_nothing_that_listens_starts_before_the_settings_are_checked(tmp_path):
    # Compose starts services side by side, so each needs to wait itself: an extra that did not would come up with the example's key.
    services = _services(tmp_path, _example(*EXTRAS))
    for name in ("front-door", *EXTRAS.values()):
        assert services[name]["depends_on"][CHECK_SETTINGS]["condition"] == "service_completed_successfully", name
    assert "front-door" in services["cad-backend"]["depends_on"]
    # All or nothing: nothing answers at port 8000 until every extra that is on does.
    assert services["front-door"]["depends_on"][CHECK_EXTRAS]["condition"] == "service_completed_successfully"


def test_up_cad_backend_alone_brings_the_front_door(tmp_path):
    done = _compose(tmp_path, "CAD_API_KEY=a\n", "config", "--services", "cad-backend")
    assert set(done.stdout.split()) == ALWAYS, done.stderr


def test_ports(tmp_path):
    services = _services(tmp_path, _example(*EXTRAS))
    published = {name: [port["published"] for port in service.get("ports", [])] for name, service in services.items()}
    # Port 8000 is the front door's now; the extras keep their old ports for devices that already use them.
    assert published == {
        CHECK_SETTINGS: [], CHECK_EXTRAS: [], "front-door": ["8000"], "cad-backend": [],
        "browser-relay": ["8100"], "project-store": ["8200"], "session-hub": ["8300"],
    }


def _front_door(services: dict) -> list:
    return [(port.get("host_ip"), port["published"], port["target"]) for port in services["front-door"]["ports"]]


def test_another_port(tmp_path):
    for line, wanted in {
        "": (None, "8000", 8000),
        "DIDSA_PORT=": (None, "8000", 8000),
        "DIDSA_PORT=8001": (None, "8001", 8000),
        "DIDSA_PORT=192.168.1.10:8001": ("192.168.1.10", "8001", 8000),
    }.items():
        assert _front_door(_services(tmp_path, _example() + f"\n{line}\n")) == [wanted], line
    # As the comment in the example says it: only the # goes.
    assert "\n#DIDSA_PORT=8001\n" in EXAMPLE
    # One that cannot be is refused by Compose, by its name.
    done = _compose(tmp_path, _example() + "\nDIDSA_PORT=eight\n", "config")
    assert done.returncode != 0 and "eight" in done.stderr


@pytest.mark.parametrize("tag, more", [("!override", []), ("", [(None, "8000", 8000)])])
def test_an_override_file_of_ones_own_works_as_before(tmp_path, tag, more):
    """The owner's server is on another port through one, from before DIDSA_PORT."""
    (tmp_path / "mine.yml").write_text(f'services:\n  front-door:\n    ports: {tag}\n      - "192.168.1.10:8001:8000"\n', encoding="utf-8")
    env_file = _example().replace("COMPOSE_FILE=docker-compose.example.yml", "COMPOSE_FILE=docker-compose.example.yml:mine.yml")
    assert "mine.yml" in env_file
    assert sorted(_front_door(_services(tmp_path, env_file)), key=str) == sorted([("192.168.1.10", "8001", 8000), *more], key=str)


def test_the_slicer_can_be_left_out_from_env(tmp_path):
    assert _services(tmp_path, "CAD_API_KEY=a\n")["cad-backend"]["build"]["args"] == {"WITH_SLICER": "1"}
    assert _services(tmp_path, "CAD_API_KEY=a\nWITH_SLICER=0\n")["cad-backend"]["build"]["args"] == {"WITH_SLICER": "0"}


def test_git_ignores_env_but_not_the_example():
    ignored = lambda name: subprocess.run(["git", "check-ignore", "-q", "--no-index", name], cwd=ROOT).returncode == 0
    assert ignored(".env") and ignored(".env.local") and not ignored(".env.example")


def test_an_extra_that_is_off_is_not_waited_for(tmp_path):
    # Without `required: false`, Compose refuses to start when a service named here is off.
    services = _services(tmp_path, _example())
    assert not set(services) & set(EXTRAS.values())
    waits = services[CHECK_EXTRAS]["depends_on"]
    assert {name for name, how in waits.items() if not how["required"]} == set(EXTRAS.values()) and waits[CHECK_SETTINGS]["required"]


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
    assert done.returncode == 1 and "still the example's key" in done.stdout
    assert _check_settings(CAD_API_KEY="my own long key").returncode == 0


@pytest.mark.parametrize("value", ["yes", "true", "1", "ON", "On"])
@pytest.mark.parametrize("switch", ["DIDSA_STORAGE", "DIDSA_SESSIONS", "DIDSA_BROWSER"])
def test_anything_but_on_is_named_and_refused(switch, value):
    done = _check_settings(**{switch: value, "COMPOSE_PROFILES": "storage-on,sessions-on,browser-on"})
    assert done.returncode == 1 and f"Now:    {switch}={value}\n" in done.stdout and f"Write:  {switch}=on " in done.stdout


@pytest.mark.parametrize("profiles", ["", "sessions-on,browser-on", "storage-one"])
def test_a_switch_without_its_profile_is_refused(profiles):
    done = _check_settings(DIDSA_STORAGE="on", COMPOSE_PROFILES=profiles)
    assert done.returncode == 1 and "Without storage-on in it" in done.stdout
    assert "Write:  COMPOSE_PROFILES=storage-on,sessions-on,browser-on\n" in done.stdout


@pytest.mark.parametrize("name", ["CAD_API_KEY", "PROJECT_STORE_API_KEY", "SESSION_HUB_API_KEY", "BROWSER_RELAY_API_KEY"])
@pytest.mark.parametrize("value", [" secret", "secret ", "secret\t", '"secret', "secret'", "\u201csecret\u201d", "s\u00e9cret"])
def test_a_key_the_apps_could_not_send_is_refused_and_not_shown(name, value):
    done = _check_settings(**{"CAD_API_KEY": "fine", "DIDSA_STORAGE": "off", "DIDSA_SESSIONS": "off", "DIDSA_BROWSER": "off", name: value})
    assert done.returncode == 1 and f"Now:    {name}=...\n" in done.stdout and "cret" not in done.stdout


@pytest.mark.parametrize("switch, key", [("DIDSA_STORAGE", "PROJECT_STORE_API_KEY"), ("DIDSA_SESSIONS", "SESSION_HUB_API_KEY"), ("DIDSA_BROWSER", "BROWSER_RELAY_API_KEY")])
def test_a_key_from_before_the_switches_asks_whether_the_extra_is_on(switch, key):
    # Every extra started then, so this one would now be left out without a word.
    done = _check_settings(**{key: "a-secret"})
    assert done.returncode == 1 and f"(no {switch} line, or an empty one)" in done.stdout and f"{switch}=on " in done.stdout and f"{switch}=off " in done.stdout
    assert "a-secret" not in done.stdout
    for value in ("on", "off"):
        done = _check_settings(**{key: "a-secret", switch: value, "COMPOSE_PROFILES": "storage-on,sessions-on,browser-on"})
        assert (done.returncode, done.stdout) == (0, "")


def test_every_mistake_is_listed_at_once_with_the_command_to_start_again():
    wrong = {"CAD_API_KEY": "key ", "DIDSA_STORAGE": "On", "DIDSA_SESSIONS": "on", "BROWSER_RELAY_API_KEY": "b"}
    done = _check_settings(**wrong, COMPOSE_FILE="docker-compose.example.yml")
    assert [line[:3] for line in done.stdout.splitlines() if "Now:" in line] == ["1. ", "2. ", "3. ", "4. "]
    assert "\n   docker compose up -d --build\n" in done.stdout
    # A .env that names no compose file needs -f, or the command says "no configuration file provided".
    assert "\n   docker compose -f docker-compose.example.yml up -d --build\n" in _check_settings(**wrong).stdout


def _check_extras(folder: Path, answering: str, **env: str) -> subprocess.CompletedProcess:
    """check-extras.sh with a `wget` that gets an answer only from the services named in `answering`."""
    wget = folder / "wget"
    wget.write_text(f'#!/bin/sh\nfor last; do :; done\necho "$last" >> {folder}/asked\nfor up in {answering}; do case "$last" in *"//$up:"*) exit 0 ;; esac; done\necho "wget: no answer"; exit 1\n')
    wget.chmod(0o755)
    env = {"PATH": f"{folder}:{os.environ['PATH']}", "DIDSA_START_WAIT": "1", "COMPOSE_FILE": "docker-compose.example.yml", **env}
    return subprocess.run(["sh", str(ROOT / "front-door" / "check-extras.sh")], env=env, capture_output=True, text=True)


ALL_ON = {"DIDSA_STORAGE": "on", "DIDSA_SESSIONS": "on", "DIDSA_BROWSER": "on"}


def test_extras_that_answer_let_the_start_go_on(tmp_path):
    done = _check_extras(tmp_path, "project-store session-hub browser-relay", **ALL_ON)
    assert (done.returncode, done.stdout) == (0, "")
    assert (tmp_path / "asked").read_text().split() == ["http://project-store:8200/health", "http://session-hub:8300/health", "http://browser-relay:8100/health"]


def test_an_extra_that_is_off_is_not_asked(tmp_path):
    assert _check_extras(tmp_path, "", DIDSA_STORAGE="off").returncode == 0
    assert not (tmp_path / "asked").exists()


def test_an_extra_that_does_not_come_up_stops_the_start_and_is_named(tmp_path):
    done = _check_extras(tmp_path, "session-hub", **ALL_ON)
    assert done.returncode == 1 and "1. Storage (DIDSA_STORAGE=on)" in done.stdout and "2. The VR browser" in done.stdout and "Live sessions" not in done.stdout
    assert "docker compose logs --tail 30 project-store" in done.stdout and "docker compose up -d --build" in done.stdout
