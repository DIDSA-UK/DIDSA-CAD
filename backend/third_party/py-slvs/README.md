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

Nothing outside CI compiles it. The workflow `.github/workflows/py-slvs-wheels.yml` builds the wheel for CPython 3.11 on Linux x86_64 and
aarch64 (native runners; `build_wheel.sh` in `mambaorg/micromamba:1.5-bookworm` with conda-forge's compilers, the backend image's base),
installs each into the backend's environment and runs the backend's core tests with it. On the default branch it then attaches both wheels
to a **draft** GitHub Release tagged `py-slvs-1.0.6-didsa.2` (the version with `+` as `-`; the tag is made with the draft, on the commit
built); on any other branch it stops after the tests, so a branch cannot replace a draft's wheels. It runs on a push that changes this
folder or the workflow, or by hand (Actions, "py-slvs wheels - build and release", Run workflow).

`backend/environment.yml` lists the two release URLs under `pip:`, each with `#sha256=` and a `platform_machine` and `sys_platform == "linux"`
marker, so every Linux environment made from it gets the same checked wheel (on macOS or Windows it installs no py-slvs; build one):

- **Docker** (CI, the Pi 5, Docker Desktop): `backend/Dockerfile` installs `environment.yml` and fails the build if py-slvs is not
  `1.0.6+didsa.2`. No build stage, no compilers.
- **The phone** (Termux, from the app): setup stage 5 creates the `didsa` environment from `environment.yml`; Server Management's pulls run
  `micromamba install -f environment.yml` when the environment fails `TermuxCommands.envImportCheck`, which also wants py-slvs
  `1.0.6+didsa.2`, so an environment with stock 1.0.6 (or none) is brought up to date. micromamba runs the `pip:` section on `install -f`
  even when every conda package is already there, and pip replaces stock 1.0.6 with the wheel (checked with micromamba 1.5.10 and 2.10.0).
- **A conda environment by hand** (Linux): `micromamba create -f backend/environment.yml`, or `micromamba install -f` on an older one.

Step by step for Windows Docker Desktop and for the phone: [`docs/backend-setup.md`](../../../docs/backend-setup.md).

The backend logs one line at startup when py-slvs is not `1.0.6+didsa.2` (`app/py_slvs_check.py`), and the test
`tests/test_py_slvs_state.py` fails.

### The RPATH

conda-forge's compilers link `_slvs.so` with an absolute RPATH to the build environment's `lib`. `build_wheel.sh` replaces it with
`$ORIGIN/../../..`, the `lib` folder of the environment the wheel is installed in, so the extension loads that environment's libstdc++ (it
needs `GLIBCXX_3.4.32`; pythonocc-core brings a newer one) and not the system's, which on Debian bookworm is older. A build with the
system's compilers has no RPATH and is left as it is.

### Changing the patch: a new version and release

A published release is never changed: `environment.yml` holds its wheels' sha256s. To change the patch:

1. Edit the patch, and bump the version it writes into `setup.py` (`1.0.6+didsa.3`), and the version wherever it is checked:
   `backend/Dockerfile`, `backend/app/py_slvs_check.py` (`PATCHED_VERSION`), `client/lib/server_management/termux_commands.dart`
   (`patchedPySlvsVersion`), this README and `docs/backend-setup.md`. `build_wheel.sh` and the workflow read the version from the patch.
   (The workflow fails if the patch changes under a version that is already published.)
2. On a branch, push: the workflow builds and tests the new wheels (no release). Merge to `main`: it builds them again and makes the draft
   release `py-slvs-1.0.6-didsa.3`; its run summary and the release notes have the two lines for `environment.yml`.
3. The owner checks the draft's tag and publishes it (below).
4. Commit those two lines to `environment.yml` (a branch and PR as usual): `backend-verify.yml` then installs the published wheels. Until
   then `environment.yml` still names the previous release, so nothing breaks in between.

### Publishing a draft release (owner)

On GitHub: the repository's **Releases** (right-hand column of the Code tab, or `/releases`), the draft `py-slvs 1.0.6+didsa.N wheels`,
**Edit** (the pencil). Check that:

- the tag field shows **`py-slvs-1.0.6-didsa.N`** (the workflow creates the tag before the draft; a draft without it shows a placeholder
  `untagged-...`, which publishing keeps, and then every URL in `environment.yml` answers 404);
- both wheels are listed under Assets.

Leave "Set as a pre-release" off and "Set as the latest release" **off** (the app's own releases should stay latest), then
**Publish release**.

**A release published on a placeholder tag** (`py-slvs-1.0.6-didsa.2` was, on 10 Dec: the workflow did not yet create the tag first):
**Edit** it, in the tag field type `py-slvs-1.0.6-didsa.2` and choose "Create new tag: ... on publish", with the target the commit named in
the release notes ("Built from commit ..."), then **Update release**. The wheels stay as they are, so the sha256s in `environment.yml` still
match. Delete any other draft named `py-slvs 1.0.6+didsa.2 wheels` (a leftover of an earlier run). Then re-run `backend-verify.yml`.

What was published in the end: the release on the tag `py-slvs-1.0.6-didsa.2` holds the wheels built from `10801ca` (the same patch and
`build_wheel.sh` as today; that run's tests passed on both machines), and `environment.yml` lists their sha256s. The other release, on
`untagged-d1406039ab3c113d9811`, is a duplicate nothing points at; delete it.

### Building it yourself

For development, or a platform without a wheel (macOS, native Windows, another Python):

```
backend/third_party/py-slvs/build_wheel.sh "$ENV/bin/python" /tmp/py-slvs-wheel
"$ENV/bin/python" -m pip install --no-deps --force-reinstall /tmp/py-slvs-wheel/py_slvs-1.0.6+didsa.2-*.whl
```

Needs a C and C++ compiler and `patch` (`apt-get install g++ patch`), and `patchelf` with conda-forge's compilers. DIDSA-VR's
`tools/setup_test_env.sh backend` does this for an environment that does not have the version yet.
