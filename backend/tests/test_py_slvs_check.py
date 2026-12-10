"""app.py_slvs_check: the one startup line when py-slvs is not the patched build (stock 1.0.6 from an old environment, or none at all)."""

import importlib.metadata
import logging

import pytest

from app import py_slvs_check


def _installed(monkeypatch, version):
    real = importlib.metadata.version

    def fake(name):
        if name != "py_slvs":
            return real(name)
        if version is None:
            raise importlib.metadata.PackageNotFoundError(name)
        return version

    monkeypatch.setattr(importlib.metadata, "version", fake)


def test_the_patched_build_logs_nothing(monkeypatch, caplog):
    _installed(monkeypatch, py_slvs_check.PATCHED_VERSION)
    with caplog.at_level(logging.INFO, logger="uvicorn.error"):
        py_slvs_check.log_if_not_patched()
    assert py_slvs_check.problem() is None
    assert caplog.records == []


@pytest.mark.parametrize(
    "version, found",
    [("1.0.6", "py-slvs 1.0.6 is installed"), ("1.0.6+didsa.1", "py-slvs 1.0.6+didsa.1 is installed"), (None, "py-slvs is not installed")],
)
def test_any_other_install_logs_one_error_line(monkeypatch, caplog, version, found):
    _installed(monkeypatch, version)
    with caplog.at_level(logging.INFO, logger="uvicorn.error"):
        py_slvs_check.log_if_not_patched()
    (record,) = caplog.records
    assert record.levelno == logging.ERROR and record.name == "uvicorn.error"
    message = record.getMessage()
    assert "\n" not in message
    assert message.startswith(found)
    assert py_slvs_check.PATCHED_VERSION in message and "docs/backend-setup.md" in message


def test_the_check_is_what_the_running_backend_has():
    """In this environment (the image, or a test env made from environment.yml) the patched build is installed, so startup is silent."""
    assert py_slvs_check.installed_version() == py_slvs_check.PATCHED_VERSION
    assert py_slvs_check.problem() is None
