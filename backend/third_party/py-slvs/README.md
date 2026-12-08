# py-slvs, patched (1.0.6+didsa.1)

The backend's sketch and mate solver is [py-slvs](https://pypi.org/project/py-slvs/) (SolveSpace's solver, from
[realthunder/slvs_py](https://github.com/realthunder/slvs_py), whose `py_slvs/` is a submodule of
[realthunder/solvespace](https://github.com/realthunder/solvespace)). This folder builds it from the 1.0.6 sdist on PyPI with one fix,
as a wheel versioned `1.0.6+didsa.1`. Plan: section S of `docs/bug-report-2026-12-03-sketch-dof-plan.md`.

| File | What |
|---|---|
| `py-slvs-1.0.6-didsa.patch` | the patch, against the extracted `py_slvs-1.0.6.tar.gz` (apply with `patch -p1` in its top folder) |
| `build_wheel.sh PYTHON OUT_DIR` | downloads the sdist (sha256 checked), applies the patch, builds the wheel with `PYTHON` |

## The bug

`py_slvs/src/lib.cpp` keeps one `static System SYS` for the whole process and between solves clears only its lists; the matrices in `SYS.mat`
live on. `System::SolveLinearSystem` (`py_slvs/src/system.cpp`, Gaussian elimination on `A·Aᵀ` in `SolveLeastSquares`) skips a pivot below
`1e-20` and, in back substitution, skips a row with `|A[i][i]| < 1e-20`, leaving `X[i]` as it was. `X` there is `SYS.mat.Z`, so on a
rank-deficient `A·Aᵀ` (any redundant constraint) the Newton step used a value an earlier, unrelated solve left behind. Seen as: after one
particular failed solve, a redundant sketch that solves from a nudge in a fresh process failed from every nudge for the rest of the process
(drags and the freedom analysis included), and which tests had run before decided some results.

## The patch

- `system.cpp`: `SolveLinearSystem` sets `X[0..n)` to 0 on entry, so a skipped (singular) row gives `X[i] = 0` and the step depends only on
  the system being solved. Nothing else in the solver changes; a full-rank system gets exactly the step it got before.
- `setup.py`: version `1.0.6+didsa.1` (PEP 440 local version: it still satisfies `py-slvs==1.0.6`), so an unpatched install is visible
  (`importlib.metadata.version("py_slvs")`; the backend test `tests/test_py_slvs_state.py` checks it).
- `pyproject.toml`: the build requirements pinned (scikit-build 0.18.1, CMake 3.31.6, Ninja 1.11.1.4, SWIG 4.1.1, the version that generated the published 1.0.6 wheels; setuptools < 81), all
  from PyPI, with wheels for Linux x86_64 and aarch64; the sdist's own list was unpinned and had no SWIG.

Upstream, checked 2026-12-08: py-slvs 1.0.6 (March 2025) is the latest release; slvs_py's `main` since then only adds a CMake 4 flag and
still points at realthunder/solvespace `73a181b`, whose `SolveLinearSystem` is the same. SolveSpace's own `master` has replaced this solver
with an Eigen-based one (and has different Python bindings), so there is no release to move to. If a py-slvs release fixes it, pin that and
delete this folder.

## Where it is installed

- **Docker (CI and the Pi 5 server):** `backend/Dockerfile` builds the wheel in a stage of its own (conda-forge compilers) and installs it in
  the image; it fails the build if the installed version is not `1.0.6+didsa.1`. CI (`backend-verify.yml`) builds that image on amd64 and arm64.
- **A conda environment from `backend/environment.yml`** (the test environment): that file no longer lists py-slvs. Build and install:

  ```
  backend/third_party/py-slvs/build_wheel.sh "$ENV/bin/python" /tmp/py-slvs-wheel
  "$ENV/bin/python" -m pip install --no-deps --force-reinstall /tmp/py-slvs-wheel/py_slvs-1.0.6+didsa.1-*.whl
  ```

  DIDSA-VR's `tools/setup_test_env.sh backend` does this. Needs a C and C++ compiler and `patch` (`apt-get install g++ patch`).

## The Pi 5 server (owner, by hand)

The server runs the backend image built from `backend/` (`docker-compose.example.yml`, service `cad-backend`). After pulling a
DIDSA-CAD `main` that has this folder, on the Pi:

```
cd DIDSA-CAD
git pull
docker compose -f docker-compose.yml build cad-backend      # or: docker build -t <your tag> backend/
docker compose -f docker-compose.yml up -d cad-backend
docker compose -f docker-compose.yml exec cad-backend python -c "import importlib.metadata as m; print(m.version('py_slvs'))"
```

(use your own compose file name). The last line must print `1.0.6+didsa.1`. The build compiles SolveSpace's solver once (a few minutes
on the Pi: not timed there), and needs the Pi to reach conda-forge and PyPI. A Termux / proot install outside Docker uses the conda
environment steps above instead.
