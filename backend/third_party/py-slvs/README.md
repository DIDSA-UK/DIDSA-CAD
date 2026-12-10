# py-slvs, patched (1.0.6+didsa.2)

The backend's sketch and mate solver is [py-slvs](https://pypi.org/project/py-slvs/) (SolveSpace's solver, from
[realthunder/slvs_py](https://github.com/realthunder/slvs_py), whose `py_slvs/` is a submodule of
[realthunder/solvespace](https://github.com/realthunder/solvespace)). This folder builds it from the 1.0.6 sdist on PyPI with one fix,
as a wheel versioned `1.0.6+didsa.2`. Plan: sections S (the fix) and 6 (the free flags) of
`docs/bug-report-2026-12-03-sketch-dof-plan.md`.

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
- Free flags (plan part 6, `+didsa.2`), so `app/sketch/freedom.py` can take a code-0 solve's degrees of freedom and free Points from
  SolveSpace's own rank test (`solve(findFreeParams=True)`) instead of its probes:
  - `swig/slvs_swig.hpp`: `System.solve` copies each parameter's `free` back with its `val` (`lib.cpp` already returned it; the wrapper
    dropped it), so `getParam(h).free` is the solver's answer.
  - `system.cpp`, `System::Solve`'s write-back: a parameter substitution removed (`Coincident`, `Horizontal`, `Vertical`, zero distances
    solve as "a = b") takes the free flag of the parameter it was replaced by, as it already took its value. It used to read "not free"
    whatever its partner's freedom.
  - `system.cpp`, `SolveBySubstitution`, and `System.Absorbed` (`slvs.h`'s `Slvs_System.absorbed`, `lib.cpp`, `slvs.i`): the number of
    equations substitution found already reduced to "a = a" (a Vertical given twice, a loop of Coincidents). SolveSpace drops such an equation
    and removes the parameter anyway, so the system reads full rank while `Dof` is one short per equation and the parameter reads fixed;
    the solve is unchanged, the count tells the caller not to trust `Dof` and the flags (`freedom.py` then probes).
  - `system.cpp`, `System::FindFreeParams` (`solvespace.h`): SolveSpace's free test, asked another way. A parameter is free when it can
    move along the solution set to first order: its unit vector is not in the Jacobian's row space. Upstream asked that once per parameter,
    re-writing the whole symbolic Jacobian without its column (`WriteJacobian`, which differentiates every equation again) and seeing whether
    `CalculateRank` dropped (a row lost when its squared residual is at most 1e-8, in the sketch's own units): seconds on a 32-sided polygon
    and about n^4 as a sketch grows (49 s for a chain of 400 free Points). Here the Jacobian at the solution is evaluated once, its rows
    orthonormalised (Gram-Schmidt, two passes), and a column is free when the part of its unit vector outside the row space,
    `1 - sum Q[i][k]^2`, is above 1e-10: O(m^2 n), the order of one Newton step (345 ms for the 400-Point chain, whose plain solve takes about
    200 ms). It is not upstream's test: it does not depend on how an equation is scaled, where upstream's absolute cut does (the backend's
    `test_the_flags_do_not_depend_on_the_sketchs_scale` reads a rectangle the same from 0.04 mm to 40 m wide). Calibrated against upstream's on
    the 785 sketches the backend suite analyses (9,358 parameters of the big system): every one upstream calls fixed reads at most 6.7e-16
    here, every one it calls free at least 1.6e-7, and with 1e-10 the flags are the same for all 785 (18,523 parameters with the substituted
    ones); their free tests took 81 s upstream, 3 s here.
  Nothing else changes: the same solve, the same values, the same result codes, and `Dof` as before.
- `setup.py`: version `1.0.6+didsa.2` (`+didsa.1` was the fix alone; PEP 440 local version: it still satisfies `py-slvs==1.0.6`), so an unpatched install is visible
  (`importlib.metadata.version("py_slvs")`; the backend test `tests/test_py_slvs_state.py` checks it).
- `pyproject.toml`: the build requirements pinned (scikit-build 0.18.1, CMake 3.31.6, Ninja 1.11.1.4, SWIG 4.1.1, the version that generated the published 1.0.6 wheels; setuptools < 81), all
  from PyPI, with wheels for Linux x86_64 and aarch64; the sdist's own list was unpinned and had no SWIG.

Upstream, checked 2026-12-08: py-slvs 1.0.6 (March 2025) is the latest release; slvs_py's `main` since then only adds a CMake 4 flag and
still points at realthunder/solvespace `73a181b`, whose `SolveLinearSystem` is the same. SolveSpace's own `master` has replaced this solver
with an Eigen-based one (and has different Python bindings), so there is no release to move to. If a py-slvs release fixes it, pin that and
delete this folder.

## Where it is installed

- **Docker (CI and the Pi 5 server):** `backend/Dockerfile` builds the wheel in a stage of its own (conda-forge compilers) and installs it in
  the image; it fails the build if the installed version is not `1.0.6+didsa.2`. CI (`backend-verify.yml`) builds that image on amd64 and arm64.
- **A conda environment from `backend/environment.yml`** (the test environment): that file no longer lists py-slvs. Build and install:

  ```
  backend/third_party/py-slvs/build_wheel.sh "$ENV/bin/python" /tmp/py-slvs-wheel
  "$ENV/bin/python" -m pip install --no-deps --force-reinstall /tmp/py-slvs-wheel/py_slvs-1.0.6+didsa.2-*.whl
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

(use your own compose file name). The last line must print `1.0.6+didsa.2`. The build compiles SolveSpace's solver once (a few minutes
on the Pi: not timed there), and needs the Pi to reach conda-forge and PyPI. A Termux / proot install outside Docker uses the conda
environment steps above instead.
