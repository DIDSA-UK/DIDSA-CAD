"""Which py-slvs the backend runs on, checked once at startup (app.main).

The backend needs py-slvs 1.0.6 with this repository's patch (third_party/py-slvs/README.md), installed from the release wheels that
environment.yml lists. An environment made before those lines (stock 1.0.6 from PyPI, or no py-slvs at all) still starts, and every
sketch freedom request then fails with AttributeError 'Absorbed'; this says so in one line of the server log instead. docs/backend-setup.md
says how to update each kind of install.
"""

import importlib.metadata
import logging

PATCHED_VERSION = "1.0.6+didsa.2"


def installed_version() -> str | None:
    try:
        return importlib.metadata.version("py_slvs")
    except importlib.metadata.PackageNotFoundError:
        return None


def problem() -> str | None:
    """None when the patched py-slvs is installed, otherwise the one line to log."""
    version = installed_version()
    if version == PATCHED_VERSION:
        return None
    found = "py-slvs is not installed" if version is None else f"py-slvs {version} is installed"
    return (
        f"{found}, but the backend needs py-slvs {PATCHED_VERSION}: sketches and mates will fail until the environment is updated "
        "(Docker: rebuild the image; the app's phone server: Server Management > Pull & start; a conda env: "
        "micromamba install -f backend/environment.yml). See docs/backend-setup.md."
    )


def log_if_not_patched(logger: logging.Logger | None = None) -> None:
    message = problem()
    if message is not None:
        # uvicorn has configured its own loggers before it imports the app; "uvicorn.error" is its general log, not only errors.
        (logger or logging.getLogger("uvicorn.error")).error(message)
