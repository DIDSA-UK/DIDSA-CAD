# Bug report 2026-12-03: sketcher degrees of freedom, a lost diameter, and the origin

Source: owner's testing of the Flutter sketcher, with three parts attached (copied into `backend/tests/data/bug_report_2026_12_03/`), plus a
feature request for a usable origin. Written for **follow-up implementation sessions**. Line numbers drift, so search for the named symbol.

| # | Report | Root cause | Status |
|---|---|---|---|
| 1 | Rectangle drawn from the origin with inferred relations, one line-to-line distance: shows green, but height or width is still free | Client colouring counts constraints (see "The DOF problem"); the dimension's hidden companion Parallel is redundant, so the count reaches 0 while 1 DOF is left | Plan, parts 1-4 |
| 2 | `Sketch incorrectly shows fully constrained circle.didsa` | Same: the Horizontal on the line W to E cardinal point repeats what the cardinal points already say. Count says 0, real DOF 1 (the radius is still provisional) | Plan, parts 1-4 |
| 3 | `Sketch incorrectly shows fully constrained slot.didsa` | Same: the slot's own construction has 3 redundant equations (4 equal-radius, 4 tangent, 2 parallel). Count says 0, real DOF 3 (length, angle, radius) | Plan, parts 1-4 |
| 4 | `Sketch circle lost diameter.didsa`: Ø30 circles show the slot's radius in 3D; Resolve fixes them; leaving the sketch undoes it | `create_plane._follow_circle_centre` rescaled **every** Circle on a `circle_centre` reference to the body edge's radius. The user's circles were drawn on the converted slot ends' centres, so every features listing (`_sketch_reference_state`, run on sketch exit) set them back to r 32.897 whatever their 15 mm dimension said | **Fixed** (below) |
| 5 | Origin: no visible, usable origin | Feature request | Strategy and plan, part O |

The backend's own verdict was right for 1-3 (`dof` 1, 1, 1) and the backend never claimed fully constrained. What showed green was the
per-entity colouring in both clients. A second, smaller backend error came out of the investigation: sketch 2 of the lost-diameter part
is really fully constrained (probe DOF 0) but the backend reports `dof 1`, because any `provisional` radius forces `dof >= 1` even when an
Equal Radius already fixes it (`solver._solve_sketch_once`, the provisional floor).

## Owner decision: no saved-file compatibility (2026-12-03)

The app is pre-release and only test files exist, so **no old `.didsa` file has to keep loading**. Every part of this plan may change the
native format and the model outright: replace, do not add alongside, and add no migration or fallback code for old files. Bump
`SCHEMA_VERSION` (`native_format.py` already refuses any other version) when the format changes. The cost moves to the files in the
repos, which must be regenerated in the same change and still load: DIDSA-CAD `backend/tests/data/`, `client/test/data/`,
`docs/assembly-tree/test-documents/`, `tools/ai_eval/fixtures/`, and DIDSA-VR `demo/` (shipped in the APK), `assembly.didsa`,
`tests/data/` and `tests/fixtures/`. Write the conversion as a throwaway script, run it once, commit the outputs, and do not keep it
as a loader path. The backend-to-client API should still change additively within one part, since the Pi server and the clients are
not always updated together.

## Already fixed on branch `ccr-f9d7fc9b-klg9m7` (item 4)

`_follow_circle_centre` (`backend/app/document/create_plane.py`) now resizes only the converted copy of the edge. A circle-centre reference
names its copy: the new `ExternalVertexReference.copy_circle_id` is set by `convert_body_edge`, kept through confirm and re-attach, and
saved in the native file (written only when set). The copy follows only while its rim is still locked: a user who removes its Fix has
made its size theirs. Any other Circle on the centre is the user's own, Fixed or not: it moves with the centre and keeps its size. Convert's "already converted" answer also looks up the named copy, no longer just any Circle on the centre.

A first version guessed the copy from "rim locked and radius still the captured one". `/code-review` showed that this broke re-attaching to a
different-size edge and the potentially-moved state, so the marker replaced it. Tests in `tests/test_circle_centre_reference.py` (each
failed before its fix):
- user circle keeps its dimensioned radius (one features listing used to turn r 1.5 into 5.0);
- a Fixed user circle keeps its size (2.0 used to become 7.0);
- re-attach to an r 4 rim resizes the copy and not the user's circle (the radius-match version left the copy at 5.0);
- a potentially-moved copy keeps following (the radius-match version stuck at 7.0 instead of 9.0);
- convert again after a user circle was drawn on the centre returns the copy;
- **the attached part itself**: one solve gives Ø30, and the features listing leaves it at Ø30.

- an unfixed copy keeps its size (second review, of the fix commit: an id-only match forced it back to 7.0).

No `.didsa` file in either repo has a circle-centre reference, so none needed regenerating. A file saved with a converted circle before
`copy_circle_id` existed loads with no copy named: that circle no longer follows its edge, and converting the rim again stacks a second
one. Accepted under the no-compatibility decision; re-convert in such a test file.

Not covered by the fix: the attached file was saved with the wrong radius already in its points. It shows r 32.9 until the sketch is
solved once (Resolve, or any edit). See part 5 for making a reference refresh re-solve.

## The DOF problem: what is wrong, and is it the solver?

### How "fully constrained" is decided today

- **Backend** (`app/sketch/solver.py`): py-slvs (libslvs, SolveSpace's solver) gives `system.Dof`. That number is only right when the
  system has **no redundant equation** (`result_code` 0): SolveSpace computes DOF and marks free parameters only after its rank test
  passes, and skips both otherwise. Our sketches are redundant all the time, so `_solve_sketch_once` has grown a stack of repairs:
  `_residual_verified_convergence`, the Slot override, the Ellipse override, the provisional floor, `_has_free_motion` (which can only
  say "at least 1"). The result is right for "zero or not" for the whole sketch, but the count is not exact. Measured: 25 dimensioned
  rectangles report `dof` 1 when the truth is 75.
- **Flutter** (`client/lib/sketch/dof_analysis.dart`, `SketchRigidity`) and **VR** (`scripts/design_table/sketch_rigidity.gd`, written
  from `docs/sketch-rigidity-spec.md`, deleted in part 3) coloured each entity with a **Gruebler-style count** (Flutter's was removed in part 2, VR's in part 3): per cluster of connected points, raw DOF
  (2 per point) minus a fixed cost per constraint type. `sketch_canvas.dart` paints an entity green when
  `controller.isFullyConstrained || rigidity.isSegmentFullyConstrained(...)`, so the count alone is enough to go green. A count cannot
  tell an independent constraint from a redundant one. Each redundant constraint cancels one real DOF, and the count hits exactly 0
  with freedom left. The three reports:

| Sketch | Free points x 2 | Count of constraint costs | Count says | Real DOF | Redundant constraint |
|---|---|---|---|---|---|
| Rectangle + 1 distance | 8 | coincident 2 + H,V,H,V 4 + line_distance 1 + companion parallel 1 = 8 | 0 | 1 | the companion Parallel (both lines already Horizontal) |
| Circle + W-E line | 10 | coincident 2 + 4 cardinal zero-distances 4 + 3 equal-radius 3 + horizontal 1 = 10 | 0 | 1 | the Horizontal (W and E already share the centre's y) |
| Slot | 12 | coincident 2 + 4 equal-radius + 4 tangent + 2 parallel = 12 | 0 | 3 | 3 of the slot's own 10 internal equations |

### Is it the free solver?

**No, the solver core is not the limit. Our use of it is.** libslvs (Newton with substitution, a rank test, least squares) is a sound
production solver, and on every case here it **solved correctly**. What it does not do:

1. It is built on SolveSpace's rule that **a sketch should have no redundant constraints** (the SolveSpace GUI refuses them unless you
   tick "allow redundant"). So DOF and free-parameter marking are only computed for full-rank systems.
2. py-slvs does not expose the free-parameter marking or the Jacobian.
3. `reportFailed=True` on a redundant system runs SolveSpace's "which constraint to remove" search (one rank test per constraint).
   Measured on the 25-rectangle sketch: **2,087 ms with `reportFailed=True`, 15 ms without, same result code (5) and same (empty)
   failed list**. We pass `True` on every solve, so every redundant sketch pays this on every edit, and much more on the Pi 5 server.

This app breaks rule 1 by design: the slot, the circle's cardinal points, the line-distance companion Parallel and the line tool's
inferred relations all add redundant equations. Each repair then patched one symptom.

### What the industry does

- **Commercial kernels** (Siemens D-Cubed DCM in SolidWorks, Onshape, Fusion, Solid Edge; LEDAS LGS in others) report **per-geometry
  status from the solver itself** (under / fully / over defined), from a structural plus numerical rank analysis, and that is what the
  colours come from. None of them colours from a client-side count.
- **Redundancy is stopped at creation.** SolidWorks: adding a dimension that over-defines asks "make this dimension driven?" Onshape and
  Fusion: a redundant dimension can only be a driven (reference) dimension, and redundant relations are flagged and not kept. FreeCAD
  (PlaneGCS): a QR rank analysis names redundant and conflicting constraints and the GUI asks you to remove them. **Auto-relations
  (inference) skip what is already implied.**
- **The colours are per entity:** black / blue in SolidWorks, black / blue in Onshape, green in FreeCAD, with partial states when only
  some of an entity's degrees are fixed.

### The strategy (recommended)

1. **One source of truth, in the backend: exact DOF and per-point freedom** from a numerical analysis that does not depend on
   `system.Dof`. Both clients colour from it. The client counts are deleted.
2. **Keep the constraint system independent.** Detect redundancy when a constraint is made, make the shape tools emit independent
   sets, and refuse a dimension or relation that would repeat what the sketch already says (owner decision, 4a). Then
   `result_code` 0 is the normal case, `system.Dof` is exact again, solves are fast, and the repair stack can be deleted (no old files to serve, see the owner decision above).
3. **Stop paying for diagnostics nobody reads** (`reportFailed`).

How to get per-point freedom from py-slvs without writing our own Jacobian: use the solver as its own oracle. The backend has residuals
for only 14 of the 27 constraint types, so a hand-written Jacobian would be a second set of equations that drifts. Nudge every free
point by a small random vector and re-solve. Newton's least-squares step brings the nudged state back onto the solution set along the
shortest path, so the displacement is (to first order) the nudge projected onto the tangent space of the solution set:

- the **rank of k displacements** is `min(k, DOF)`, so adding probes until the rank stops growing gives the **exact DOF**;
- a point whose displacement is zero in every probe is **fixed**; any other point is free.

This is the same idea as the existing `_has_free_motion`, done properly. Prototype (in this session; not committed):

| Sketch | Backend `dof` now | Probe DOF | Truth | Time |
|---|---|---|---|---|
| Circle report | 1 | 1 | 1 | 2 ms |
| Slot report | 1 | 3 | 3 | 4 ms |
| Lost diameter, sketch 1 (slot) | 1 | 3 | 3 | 4 ms |
| Lost diameter, sketch 2 | 1 (provisional floor) | 0 | 0 | 2 ms |
| Rectangle + one distance | 1 | 1, free points = the two right-hand corners only | 1 | <1 ms |
| Rectangle + both distances | 0 | 0 | 0 | 1 ms |

Two tuning facts from the prototype: the nudge must be **1e-3 x sketch size** (at 1e-4 and below the solver's absolute convergence
tolerance shows as noise singular values of 0.04 to 0.08 against true ones of 1.4 and up, and the slot read as DOF 7); with 1e-3 the gap
was clean. And when `result_code == 0`, `system.Dof` is already exact, so the count needs probing only for redundant systems. Per-point
freedom needs 2 probes (two random nudges), not an adaptive loop.

```python
# Core of the prototype, for orientation only. Pinned = origin, external references, FixedConstraint points (NOT drag anchors).
def probe_freedom(sketch, max_probes=64):
    free_ids = [p for p in sketch.points if p not in pinned]
    eps = 1e-3 * sketch_size
    rows = []
    for k in range(max_probes):
        nudged = {pid: p + gauss2() * eps for pid in free_ids}          # unit Gaussian per coordinate
        solve a fresh _PySlvsBuilder system from `nudged`, same constraints, reportFailed=False
        rows.append([(solved[pid] - sketch.points[pid]) / eps for pid in free_ids])   # flattened x, y
        rank = (svd(rows) > threshold).sum()
        if rank < len(rows): break                                       # rank stopped growing: rank == DOF
    free = {pid for i, pid in enumerate(free_ids) if max |rows[:, 2i:2i+2]| > tolerance}
    return rank, free
```

## To do (plan)

Order: **1 → 2 and 3 (in parallel) → 4 → 5**. Part 1 is the foundation and changes the API (additive). Parts 2 and 3 fix the reported
bugs in each client. Part 4 is the UX work that makes it fast and clean. Part O (origin) is independent and can be scheduled separately.
**Added 8 Dec: S** (the solver's own state bug, found by part 1) runs beside 2 and 3 and must merge before 4. See "Found by parts 1 and 5".

### Readiness

| Part | Repos | Depends on | Ready? |
|---|---|---|---|
| S Solver state (added 8 Dec) | DIDSA-CAD (+ DIDSA-VR `tools/setup_test_env.sh`) | 1 and 5 merged | **Done, merged** with 5b (#457, DIDSA-VR #115; see Progress); the owner rebuilds the Pi 5's backend image (`backend/third_party/py-slvs/README.md`) |
| 1 Backend freedom | DIDSA-CAD | - | **Done** (see Progress) |
| 2 Flutter colours | DIDSA-CAD | 1 merged | **Done, merged (PR #458)** (see Progress) |
| 3 VR colours | DIDSA-VR (+ a small doc PR in DIDSA-CAD) | 1 merged | **Done** (see Progress; merge the DIDSA-VR PR first: its CI checks out this repo's `main`) |
| 4 No redundancy | DIDSA-CAD + DIDSA-VR | 1, 2, 3 merged | **4a-4c done, merged** (P4-I: #461, DIDSA-VR #119); **4d, 4e and the deletion step done** (P4-II: #462, DIDSA-VR #120; see Progress): converged means `result_code == 0` |
| 5 Refresh re-solves | DIDSA-CAD | - (any time) | **Done** (see Progress) |
| 6 Freedom from the solver (added 9 Dec) | DIDSA-CAD (`backend/third_party/py-slvs/` + `freedom.py`) | 4 merged | **Done, merged** (P6, #463; see Progress): the probes are **replaced for code 0** by py-slvs's own count and free flags (`1.0.6+didsa.2`), and kept as the fallback; the owner rebuilds the Pi 5's backend image |
| O Origin | both | - | **O0 done (8 Dec):** owner decisions D1-D6 and the scope in [`origin-scope.md`](origin-scope.md); **O1 done** (DIDSA-CAD #465, DIDSA-VR #121; see the Progress table at the end of [`origin-scope.md`](origin-scope.md)): native files are version 2, the owner's own files and the Pi server need the new version together; **O2 done** (DIDSA-CAD #466, DIDSA-VR #122: the sketch's projected origin and axis lines; VR's e2e red until O5a); **O3a done** (DIDSA-CAD #467: tree contract v7, the Origin point and axes in Flutter's 3D, its pickers and Measure); **O3b done** (DIDSA-CAD #468: one `AxisStep` for plan axes, the origin in plan mates and three-point planes; the prompt is 11 characters shorter in every mode); **O4 done** (DIDSA-CAD #469: any occurrence's and the assembly's Origin as mate sides, in the tree and in 3D; Mate to origin, measured DOF 0; the two section-14 bugs fixed); **O5a done** (DIDSA-VR #123, DIDSA-CAD #470, merged 16 Dec; DIDSA-VR: v7 tree, the axis lines kept apart and drawn, Revolve's `axis`, the 12 red e2e green; DIDSA-CAD: the transition fields and `tools/origin_regen/` removed; see the Progress table in [`origin-scope.md`](origin-scope.md)); **O5b done** (DIDSA-VR #125, DIDSA-CAD #472, merged 16 Dec: the Origin point and axes picked in VR's 3D and from the tree under the mates tool, mates and Measure to them, Mate to origin in the World tree's bar, a dimension to an axis Line, the new reference kinds read back); **O7 done** (DIDSA-CAD #474, DIDSA-VR #126, merged 16 Dec: a converter for the owner's version-1 files, `tools/origin_convert/` and `backend-setup.md` "Upgrading to native format 2"; a rack on an axis; Move Body's turn cleared by an explicit null; Flutter's lost-axis label and its New Mate refusal; VR reads `origin.mates` and refuses a grounded component against the assembly's Origin; the flaky planetary jobs test fixed); what is left of the gaps found after O5b is in [`roadmap.md`](roadmap.md) "Origin follow-ups" and [`origin-scope.md`](origin-scope.md) section 14, with an optional O6 brief in [`origin-worker-briefs.md`](origin-worker-briefs.md) |

### How to run each session

- One session per part (part 4 may split into 4a-c and 4d). Start from the repo's `main` after the parts it depends on have merged.
  Read the repo's `CLAUDE.md` first (DIDSA-VR: tests go in `tests/run_all.sh` and a row in `tests/README.md`; live-backend ones also in
  `tests/e2e_ci_list.txt`; `docs/status.md` updated).
- Tests to run before the PR: backend `pytest -n 8 backend/tests` (the conda env from DIDSA-VR `tools/setup_test_env.sh backend`);
  Flutter `flutter analyze` and `flutter test`; VR `tests/ci.sh`, plus `tests/ci_e2e.sh` against a local backend from the matching
  DIDSA-CAD branch when the part changes the API. Report what could not be run, and never claim device or headset behaviour.
- Open a PR per repo. Review: **`/code-review high` on the PR, apply the fixes in one commit, then `/code-review medium` on that fix
  commit.**
- **Give `/code-review` an explicit target.** Both clones use the same branch name, so `/code-review <branch>` once reviewed DIDSA-VR's
  `main` instead of the DIDSA-CAD change. Pass the repo path, the base and the commits (or the PR number), e.g. `/code-review high the
  DIDSA-CAD repository at /home/user/DIDSA-CAD, PR #N (diff against origin/main); do not review DIDSA-VR`. Then check that every finding's
  file is in your diff before acting on it.
- Record the outcome in a **Progress** table at the end of this file (what landed, tests added, what ran, what did not), as earlier
  plans in `docs/` do. Answer any decision marked "owner" by asking, or build the recommendation and say so in the PR.

### 1. Backend: exact DOF and per-point freedom (DIDSA-CAD)

**1a. Cheap solve first, diagnostics only when needed.** In `_solve_sketch_once`, solve with `reportFailed=False`. Only when the final
`converged` (after every override) is `False`, rebuild the system from `start_positions` and solve again with `reportFailed=True`, and
take `system.Failed` from that one. This preserves behaviour: `solver_reported_failed_constraint_ids` is only ever read when not
converged. Check that the written-back positions on the non-converged path are the same as today (same Newton, same start).
Test: a sketch of 25 separate rectangles (5 x 5 grid, 40 x 25 each, Horizontal / Vertical on the four sides, one LineDistance between
the two horizontal sides plus its companion Parallel) solves in well under 100 ms (2.1 s today); every existing solver test passes
unchanged.

**1b. `analyse_freedom(sketch) -> FreedomResult(dof: int, dof_is_lower_bound: bool, free_point_ids: frozenset[str])`** in a new
`app/sketch/freedom.py`, as above. Rules:
- Pinned points: the origin, `external_references`, every `FixedConstraint` point. **Not** drag anchors: freedom is a property of the
  sketch, not of the current drag.
- Provisional constraints are excluded (same as the solve: `_solver_constraints`). A provisional radius that nothing else fixes is
  therefore free, and one that an Equal Radius fixes is not. This replaces the provisional floor.
- Count: `system.Dof` when the main solve's `result_code == 0`; otherwise the adaptive probe, capped (64 probes). At the cap, report the
  rank found with `dof_is_lower_bound = True`. Checked here: with no redundancy `system.Dof` is right, a floating fully dimensioned
  rectangle included (2, its translation). The comment in `dof_analysis.dart` saying py-slvs reports 0 for that case is stale.
- Free points: two probes always (or the adaptive probes' rows when they ran).
- A probe that does not converge (result not 0/4/5) makes the result unknown: fall back to today's values and report every point free.
  Never report green on doubt.
- Calibrate the two thresholds (singular value, per-point displacement) on the fixtures below, and write the observed gap into the
  docstring. Start from: nudge 1e-3 x the sketch's bounding size (min 1 mm), per-point tolerance 0.05 (the `_has_free_motion` value),
  singular value threshold 0.2 on unit nudges.
- A floating rigid shape (no tie to the origin) has its translation and rotation free, so its points come back free. That matches the
  product decision recorded in `dof_analysis.dart` (green needs grounding) without any special case.

**1c. API.** `SolveResult` / `SolveResultResponse` gain `free_point_ids: list[str]` and `dof_is_lower_bound: bool`; `dof` becomes the
exact count. Compute it on every solve by default, with an opt-out: `SolveRequest.freedom: bool = True`.
The only caller that passes `false` is the throttled mid-drag solve (Flutter `SketchController._solveDuringDrag`, `POST .../solve`; the
VR drag's equivalent in `point_drag.gd` / `sketch_session.gd`). Do **not** key it on anchors: drag ends also send anchors (to
`solve-and-refresh`) and must refresh the colours. Freedom is always analysed with the structural pins only, whatever the anchors were.
The client keeps the last answer during a drag. A response without the field (older backend) leaves the last answer unchanged. Remove
`_has_free_motion` and the provisional floor once 1b replaces them. Keep the convergence overrides (residual check, Slot, Ellipse) for now:
they decide `converged`, not freedom, and sketches still carry redundancy until part 4. Part 4 deletes them.

**Tests** (`backend/tests/test_sketch_freedom.py`, new): the three attached files (both sketches of the lost-diameter part), the
rectangle sequence (2, 1 with or without the companion Parallel, 0), a fresh slot (3), a slot with length + angle + confirmed radius
(0), a floating rigid rectangle (all free), a circle on the origin with a confirmed radius (0), a polygon with an across-flats dimension,
an ellipse, a spline, a sketch with external references and a FixedConstraint, and the 25-rectangle timing. Plus a property test:
for random small sketches, `analyse_freedom.dof` equals `system.Dof` whenever `result_code == 0`.

**VR impact:** additive fields; VR ignores them until part 3.

### 2. Flutter: colour from the backend (DIDSA-CAD `client/`)

- `SketchApiClient`'s solve DTO: parse `free_point_ids`, `dof_is_lower_bound`. `SketchController` keeps the set with `_dof`.
- An entity (line, circle, arc, ellipse, ellipse arc, spline, text, polygon) is green when the last solve converged and **none of its
  defining points is in the free set**. A point the last solve did not know (just drawn, response in flight) counts as free. The
  whole-sketch padlock is `hasGeometry && converged && dof == 0 && !dofIsLowerBound`.
- Delete the counting half of `dof_analysis.dart` (`dofCostByConstraintType`, the cluster DOF sums, `trustConvergedSolve`) and the
  `rigidity.isSegmentFullyConstrained` / `isPointFullyConstrained` uses in `sketch_canvas.dart` and the drag gating
  (`isPointFullyPinned`, `_circleDragMode`, `_arcDragMode`, `beginPointDrag`, polygon). Drag gating becomes "point not in the free set".
  Check `isPointPinned`'s on-device case (an arc centre coincident with the origin, radius confirmed, start/end still free: the centre
  must not drag) against the backend set. The probe gets it right, because the centre's own displacement is zero.
- Red stays as today: `solverReportedFailedConstraintIds` and `degenerateConstraintPointIds`. Count-based "over" goes with the count.
- Tests: widget/unit tests for the three reports through a fake API returning the backend's sets; the existing `dof_analysis_test.dart`
  cases move to "colours follow `free_point_ids`".
- Not verifiable headless: how the colours read on a device.

### 3. VR: the same (DIDSA-VR)

- `scripts/design_table/sketch_session.gd`: store `free_point_ids` from each solve; `sketch_rigidity.gd`'s `entity_state` reads the set
  instead of counting; `point_drag.gd`'s gating likewise. `tests/fake_cad.gd` returns the field (computed simply in the fake, e.g. all
  points free unless the test says otherwise).
- Delete VR's `tests/sketch_rigidity_vectors.gd`, its copy of the vectors `tests/fixtures/sketch_rigidity_vectors.json`, and their
  entries in `tests/run_all.sh`, `tests/README.md` and `tests/fixtures/README.md`. In a small DIDSA-CAD PR from the same session,
  delete `docs/sketch-rigidity-spec.md` and `docs/sketch-rigidity-vectors.json` and fix the docs that link to them (`docs/status.md`,
  `docs/motion/sketch-projector-spec.md`). Update VR `docs/backend-api-notes.md`, `docs/status.md` and
  `docs/parity-followups-investigation.md`'s pointer.
- E2E: one live-backend test drawing the rectangle with one distance and checking only the left edge is "fully" (add to
  `tests/e2e_ci_list.txt`).
- **As built (9 Dec):** see the Progress row for part 3. Differences from the text above: VR has no mid-drag solve, so nothing there sends `freedom: false`; the deck's
  `Colours: Structure / Exact` switch, `SketchProjector.mobility_map` and `SketchSession.point_mobility` were deleted with the count; the padlock also needs the solve that gave `dof` to have carried the set.

### Found by parts 1 and 5 (8 Dec): where each issue goes

PR #454 (part 1) and PR #453 (part 5) each found pre-existing bugs they did not fix (their Progress rows have the detail). Each now has a home:

| Found | By | Goes to |
|---|---|---|
| py-slvs keeps state between solves: after one particular failed solve, the circle report's circle fails from any nudge for the rest of the process, the main solve included | 1 | **S**: fixed (patched py-slvs build, see Progress) |
| A row of squares with every height dimensioned (redundant) cannot be moved by py-slvs from any nudge, so the analysis answers doubt for a fully defined sketch | 1 | Re-measured after S: it was S's bug. With the patched build the row moves from a nudge and reads exact (0); **4a** still refuses the redundant height |
| A Horizontal Angle on a Slot's centreline is outside the Slot override's types: a slot dimensioned that way does not converge | 1 | **4d** (slot) and the deletion step |
| A Fix on a whole Spline does not converge (its tangents sit between pinned points) | 1 | **4e** |
| Fixing a user Arc keeps its end equal-radius constraint next to the pins: py-slvs answers code 5 and the backend counts it converged without moving free geometry tied to the arc | 5 | **4e** |
| `convert_body_edge` matches an existing centre on its stored `(body_id, edge index)` without refreshing first: a rim whose index changed upstream can stack a second centre and copy | 5 | **5b**: done with S (see Progress) |
| The residual check read NaN as satisfied | 1 | fixed in #454 (`solver.solve_is_accepted`) |
| Test hygiene, unrelated to this plan: `test_planetary_gear_jobs.py` times out under `-n 8` (CI runs it serially); `test_add_component.py::test_add_component_file_saved_before_sketch_numbers_is_the_same_part` fails alone on `main` (it needs sketches other tests leave) | 1, 5 | not this plan: a note for whoever next touches those files |

How this was checked (8 Dec): the py-slvs cause was read from py-slvs 1.0.6's sdist and confirmed with the one-process experiment in
section S, on PR #454's branch. PRs #453 and #454 merged together in a scratch tree: the only conflict is this file's Progress section, and
`test_circle_centre_reference.py` with `test_sketch_freedom.py` pass (65).

**Are the foundations shaky?** In one place, yes: libslvs (below) solves a **redundant** system with a step that depends on what the process
solved before. That makes every redundant sketch's solve, and the freedom probes on it, depend on history. Part 1's design already treats
it safely (an analysis that cannot settle answers doubt, and doubt never shows green), so parts 2 and 3 can build on it now. Part 4 must
not: 4a decides refusals from the analysis, and the deletion step must measure which overrides still fire, both of which need a solver that
answers the same way every time. Hence S before 4. Part 4's aim (no redundant systems at all) is the long-term cure in any case; S makes
the solver deterministic meanwhile and for whatever redundancy 4 misses.

### S. Solver: py-slvs keeps state between solves (DIDSA-CAD backend and its environment)

**Done 8 Dec** (Progress, row S): no upstream fix exists, so the backend installs py-slvs 1.0.6 built with a patch, `1.0.6+didsa.1`
(`backend/third_party/py-slvs/`). The text below is the brief as written.

**Cause (found 8 Dec, from py-slvs 1.0.6's own sdist, `py_slvs/src/`).** `lib.cpp` keeps one `static System SYS` for the whole process and,
between solves, clears only its lists (`param`, `entity`, `eq`, `dragged`); the matrices in `SYS.mat` live on. `system.cpp`
`System::SolveLinearSystem` (Gaussian elimination on `A·Aᵀ` in `SolveLeastSquares`) skips a pivot column below `1e-20` and, in back
substitution, skips a row with `|A[i][i]| < 1e-20`, **leaving `X[i]` as it was**. `X` there is `SYS.mat.Z`. So on a rank-deficient `A·Aᵀ`
(any redundant system) the Newton step uses a value an earlier, unrelated solve left behind. Nothing in a later small or clean solve
overwrites rows beyond its own size, which is why "nothing tried resets it" (part 1's Progress).

**Evidence.** In one process on PR #454's branch: the circle report moves from a nudge (clean); after
`test_no_absorbed_id_is_left_anywhere_in_sketch_to_dict` it does not; after one solve of a 700-point chain of satisfied point-to-point
distances (full rank, zero residuals, so it writes `Z[i] = 0` for every row below 700) it moves again, and again on a second try. Not
measured: how much of part 1's probe sliding, the row of squares, or the convergence overrides this explains.

**Build.**
- Check first whether a newer py-slvs (or the SolveSpace libslvs it forks) already fixes `SolveLinearSystem`; if so, pin that.
- Otherwise patch it: zero `X` on entry and leave `X[i] = 0` for a skipped row, so a singular system gets a deterministic step. Build
  py-slvs from the patched source (CMake and SWIG, as its sdist does) and pin the result wherever the backend's environment is made:
  the backend's requirements, DIDSA-VR `tools/setup_test_env.sh` (the env the tests use), CI, and the owner's server install (say what the
  owner must run on the Pi 5; do not assume access). Keep the patch as a file in the repo with a note of the upstream version.
- Fallback only if a build is not possible: before each solve, a zero-residual coupled solve at least as large as the coming system (the
  experiment above). It is O(m³) per solve (1.3 s for 700 equations), so it is a stopgap, not the fix.
- Not a subprocess per solve.

**Tests.** A deterministic test in one process: solve the poisoning sketch, then the circle report from a nudge, which must converge
(today it fails; it must not depend on which xdist worker ran what). Then `test_circle_report_has_one_dof_the_radius_and_its_centre_is_fixed`
asserts the exact count unconditionally (drop its poisoned branch). Re-run part 1's calibration log (sliding-probe rate, singular-value and
point-share gaps, the row of squares) and record the before and after in `freedom.py`'s docstring and the Progress table. Whole backend
suite twice (`-n 8` and `-n 1`).

**Then 5b** (same session, small; see part 5).

### 4. Stop making redundant constraints (backend + both clients)

Each item: after it, the sketch the tool makes solves with `result_code == 0`. Assert that in the tests.

- **4a. Redundancy check on create.** In the backend's constraint-create path: solve before and after; if both converge and the DOF did
  not drop, the new constraint is redundant and is **refused, not added**: `422 {"type": "redundant_constraint", "kind": "dimension" |
  "relation"}`. **Owner decision (2026-12-03): refuse redundant dimensions as well as redundant relations** (no automatic conversion to a
  reference dimension). Client messages: a dimension, "Already defined by other dimensions or relations" (the user can still measure it
  with the existing reference-dimension tool, which never touches the solver); a relation (Horizontal, Parallel, ...), "Already
  implied". A conflicting constraint (the solve does not converge) keeps today's take-back flow. Editing an existing dimension's value is
  not a create and is not checked here. Both clients handle the 422 wherever the user makes a constraint or dimension (Flutter
  `SketchController`'s create paths and the ghost-dimension confirm; VR `sketch_session.gd`'s constraint and dimension paths), and VR's
  take-back must not treat the 422 as a conflict. Nothing is left behind on refusal: a ghost dimension is cancelled, the selection kept.
  **Refuse only on an exact answer (added 8 Dec):** when either analysis is a lower bound (doubt), create the constraint as today. Test
  (found by part 1): on a row of squares, a height dimension that restates the others is refused. (Since S the redundant row itself reads
  exact: `test_a_redundant_row_of_squares_reads_exact`.)
- **4b. Line tool inference** (client `SketchController`, VR `sketch_session.gd`): inferred relations go through 4a and a refused one is
  dropped silently (no toast for inference). This fixes report 2's cause.
- **4c. Line-to-line distance** (`confirmGhostValue`'s `lineDistance` branch, VR equivalent): create the companion Parallel only when the
  lines are not already parallel by constraint (a refused Parallel via 4a). This fixes report 1's cause.
- **Found by 4a-4c (9 Dec): where 4a cannot answer.** Both cases create the constraint as before (doubt or conflict, never a wrong refusal).
  (1) A restatement py-slvs cannot probe: a second Horizontal on the bottom edge of a line-drawn rectangle that has a line-to-line distance solves where it
  is (code 5), but from any nudge py-slvs answers code 1 and moves nothing, so every "after" probe fails and the count is a lower bound (a second
  Vertical, or a length restating the others, reads exact and is refused). The main solve from a nudged start answers code 1 there too, so a
  drag of that sketch probably fails (not tried through the drag route). (2) A sketch holding a constraint outside `_RESIDUAL_CHECKABLE_CONSTRAINT_TYPES` (the rectangle tool's centre
  `AtMidpoint`, `PointOnCircle`, ...) reads a consistent restatement as not converged, so it is a conflict and the clients' old take-back applies.
  Where each goes: "Found by 4a-4c: where each issue goes", below.
  (3) **Counts read at two solutions are not comparable (found by DIDSA-VR's e2e, fixed).** The first rule solved "before" and "after" each from
  the stored positions and compared their counts; a new constraint that moved geometry landed "after" at a different solution, where py-slvs's
  probes read a count that did not drop (circles: 19, then 20), and real dimensions were refused. A constraint the sketch already implies already
  holds where the sketch is, so 4a now solves "after" from "before"'s solved positions and analyses only when no Point moved (at most 1e-3 mm);
  a constraint that moves anything is never redundant and costs two plain solves. `test_a_constraint_the_solve_moves_geometry_for_is_never_refused`
  replays the VR sequence (it fails on the first rule).
- **4d. Shape tools emit independent sets.** Audit each with the probe and `result_code`: slot (3 redundant today; it needs 7
  independent equations for 12 parameters and DOF 5), polygon (documented redundant chain), circle cardinal points (independent today,
  keep), ellipse and ellipse arc (the fixed-ellipse redundancy), rectangle variants, pattern and mirror instances. No old files to keep:
  regenerate the repo's `.didsa` files (owner decision above) so they hold the new, independent sets. Found by part 1: a Horizontal Angle
  on a Slot's centreline is outside the Slot override's types, so a slot dimensioned that way does not converge today; add it to the
  slot's tests.
- **4e. Constraints between pinned points.** A constraint whose every point is pinned (origin, external references, Fixed points,
  drag anchors) has an all-zero Jacobian row, which libslvs reports as redundant (result 4/5) every time. That is why the Ellipse
  override exists, and why `convert_body_edge` calls `_drop_constraints_between_pinned_points`. Generalise that in the solver: have
  `_solver_constraints` leave such constraints out of the system, check each against the pinned positions with a residual instead, and
  count a violated one as a conflict (not converged, named in the failed list). Needed before the deletion below. Known cases, a test
  each: Fixing a user Arc keeps its end equal-radius constraint next to the pins, py-slvs answers code 5 and the backend counts it converged
  without moving free geometry tied to the arc (found by part 5); a Fix on a whole Spline does not converge (found by part 1).
- After 4, **delete** the repair stack in `_solve_sketch_once` (`_residual_verified_convergence`, the Slot and Ellipse overrides, the
  provisional floor if part 1 has not already, `_has_free_motion`) and `_REDUNDANCY_SAFE_CONSTRAINT_TYPES` /
  `_RESIDUAL_CHECKABLE_CONSTRAINT_TYPES`. Rule from then on: a converged solve is `result_code == 0`; a redundant result is a bug in
  whatever made the constraint. Before deleting, run the whole backend suite with an assertion that no override fires, to find any tool
  that still makes redundancy. Measure on a solver with S's fix: some overrides may exist only because of the stale state.
  **4a with the deletion (found by 4a-4c).** Once code 0 is the rule, a code 4 / 5 answer is no longer "converged", so 4a's two
  unanswerable cases change, a test each: (1) the restatement py-slvs cannot probe (a second Horizontal on a line-drawn rectangle with a
  line-to-line distance: code 5 where it is, code 1 from any nudge) would read as a conflict and be taken back with the conflict wording;
  (2) the consistent restatement in a sketch holding the rectangle tool's centre `AtMidpoint` stops being a conflict once
  `_RESIDUAL_CHECKABLE_CONSTRAINT_TYPES` is gone. Recommended rule, to measure first: "before" at code 0 and "after" at code 4 / 5, solved
  from "before"'s positions (4a already does), is redundant without the freedom analysis (case 1 then reads "Already implied", and the refusal
  costs two plain solves); "after" at code 0 still needs the DOF comparison (a repeat SolveSpace absorbs by substitution: the repeated-Vertical
  case). Also add a test that drags case (1)'s sketch through the drag route (not tried by 4a-4c; the main solve from a nudge answers code 1).
- **As built (P4-II, 9 Dec; Progress row "4d, 4e, deletion").** 4d: the slot is the only shape tool whose fresh set was redundant once
  4e took pinned constraints out (every other tool, Fixed or free, measured at code 0: `test_independent_shape_sets.py`); its new set is
  in `models.Slot`'s docstring. 4e: `FixedConstraint` holds each of its Points with one where-dragged constraint (`SolverBuilder.fix_point`; a Point already pinned or Fixed twice gets none); a constraint
  whose every Point is pinned is left out of the system and checked against the pinned positions (`solver.constraints_not_holding`),
  a violated one making the solve not converged and named. Deletion: done as written, plus 4a's rank rule as recommended ("before"
  converged, "after" code 4 / 5 with nothing moved: refused, `RedundancyCheck.implied_by_rank`). The provisional floor and
  `_has_free_motion` were already gone (part 1). `_drop_constraints_between_pinned_points` (convert) is left in place: harmless now, not
  needed. **Not done as the owner decision says:** `SCHEMA_VERSION` is not bumped (about 140 literal `schema_version: 1` sites in both
  repos' tests and fixtures); the regenerated files load, and a slot saved before this fails to load with the format's missing-field error
  (`chord1_id`), not a version error. The repos' files were regenerated with throwaway scripts (not committed).
- **Audit of the repo's saved sketches (9 Dec, with S's fix).** `backend/tests/audit_sketch_redundancy.py` solves every sketch of the native
  files under `backend/tests/data/` as the app does and, for each redundant one, lists what SolveSpace's "which to remove" search names (type,
  and whether the app made it for an entity). 32 sketches with constraints: 26 code 0, 6 code 5. The 6: the mitred frame member (3 copies of
  one sketch in `frame_a_save_as_source`, `mitred_frame_member`, `table_top_frame/Frame_A`): two Angles and a Perpendicular, user-made, one
  restating the others (4a); the circle report: a user Horizontal across two of the Circle's cardinal Points restates two cardinal ties
  (4a refuses the Horizontal; the cardinal ties stay, 4d); the slot report and the lost-diameter sketch: code 5 with nothing named (the
  search looks for one constraint to remove; most likely the Slot's own redundant set, 4d, not checked further). None came from 4c's hidden
  Parallel; that case is in the reports and the tests, not in these files. Re-run it after each 4 item; the redundant count should fall to the
  ones a user can still make (none, once 4a refuses).

### Found by 4a-4c (9 Dec): where each issue goes

P4-I (DIDSA-CAD #461, DIDSA-VR #119) left these open; its Progress row has the detail.

| Found | Goes to |
|---|---|
| 4a's check costs two freedom analyses for a constraint that holds where the sketch is, paid by every inferred relation the line tool makes (about half a second each on 25 rectangles here; slower on the Pi 5) | **6** (measure it; if the probes stay, analyse only the touched component). **P4-II** may take the component cut sooner if the owner finds it slow. **Done** (P6): 21 ms created / 15 ms refused on 25 rectangles here; no component cut needed |
| A restatement py-slvs cannot probe (a second Horizontal on a line-drawn rectangle with a line-to-line distance) is created, not refused (doubt) | **The deletion step** (4a's rule for a code 4 / 5 "after"; a test): **done** (P4-II, refused by its rank answer) |
| A sketch holding the rectangle tool's `AtMidpoint` reads a consistent restatement as a conflict (taken back with the conflict wording) | **The deletion step** (goes with `_RESIDUAL_CHECKABLE_CONSTRAINT_TYPES`; a test): **done** (P4-II, refused, not a conflict) |
| A drag of that first sketch probably fails (the main solve from a nudge answers code 1); not tried | **The deletion step** (a test through the drag route): **done** (P4-II; the drag solves) |
| A refused ghost dimension: Flutter cancels every candidate, VR only the refused one | **P4-II**, clients: one behaviour in both (recommended VR's: the other candidates may still be valid) |
| Fix on several picks skips an implied pick without saying so (the message shows only when none was made) | **P4-II**, clients: decide whether the skip is said, the same in both |
| Undo keeps constraint ids: a step that re-makes constraints makes new ids (both apps: Undo of Delete and of Unfix; Flutter also: a refused or failed horizontal / vertical distance putting the linear one back), so an earlier step that deletes the old ids deletes nothing. Pre-existing | **Not this plan**: DIDSA-VR `docs/parity-followups-investigation.md`, C9 ("Undo and re-made constraints"), both apps; no session assigned |
| VR: an undo step that re-makes a constraint without a number (one the backend never numbered) can be refused by 4a, and the undo says nothing | **Not this plan**: the same entry (C9) |
| `test_planetary_gear_jobs.py` fails under load | Already in "Found by parts 1 and 5" (test hygiene) |

### 5. Lost-diameter follow-ups (backend)

- From the code review of the item 4 fix (pre-existing, not introduced by it): `_follow_circle_centre` moves a user Circle's rim Points
  with the centre, and those Points may be shared with other geometry (a line endpoint merged onto the rim, even another reference).
  It also leaves a **user Arc** drawn on a converted centre with its start and end behind when the centre moves, which distorts it.
  The re-solve below is the cure for both: move only the centre and the converted copy, then let the solve carry everything tied to them.
  Add tests for a user arc on a converted centre and a line ending on a user circle's rim.
- Also from the reviews (pre-existing): trimming the converted copy into an Arc leaves `copy_circle_id` naming a deleted Circle. **Owner
  decision (2026-12-04): accepted.** A trimmed copy is the user's and stops following the edge; the user can tie it back by hand (e.g.
  constrain an arc end point to the edge). Only make sure nothing breaks: a refresh with a `copy_circle_id` naming no Circle is a no-op
  (it is today), and converting the rim again after a trim may add a new full copy, which is acceptable. And re-attaching one centre Point to an edge another centre Point already tracks leaves two Points on one edge (stacked
  copies): refuse that re-attach (`422`, "already referenced by point N") or merge the two.
- `refresh_external_references` moves reference points (and converted copies) but never solves. Geometry tied to them by constraints
  stays where it was until the next edit, and the profile is built from those stale points. Re-solve a scratch copy after a refresh that
  moved anything, and write it back only if it converged (external references stay pinned). (With no compatibility owed, the attached test file is simply re-saved once.)
- **5b (added 8 Dec; found by part 5's review, pre-existing).** `convert_body_edge` matches an existing centre only on its stored
  `(body_id, edge index)` and does not refresh first, so converting a rim whose index changed upstream since the last refresh can still
  stack a second centre and copy on one edge. Decide each existing reference against the current bodies before matching, as part 5's
  re-attach refusal does (one reference history for both). A test: change the edge's index upstream, convert again, one centre. **Done** in
  session S (Progress, row 5b).
- **Merge note (8 Dec), done:** part 5's `_resolve_after_refresh` calls `solve_sketch(scratch, freedom=False)`; with part 1's default it
  would run the freedom analysis inside every features listing that moved a reference. Done where parts 1 and 5 were merged together, with
  `test_a_refresh_re_solve_does_not_run_the_freedom_analysis` (seen failing without it).
- Not in scope, a note only: a GET (`_sketch_reference_state` in the features listing) mutates sketches. That is why exiting the sketch
  changed the model. Moving the refresh into rebuild is a separate, larger change; raise it with the owner rather than doing it here.

### 6. After part 4: freedom from the solver's own rank tests (backend, a spike; added 9 Dec)

Written at the end of S for a later session. Start only after part 4 has merged: everything below depends on converged solves being code 0.

**Why the probes exist, and what they cost.** `freedom.py` nudges every free Point and re-solves (tangent-space probing) because py-slvs's own
answers are wrong exactly where this app's sketches were: with any redundant equation, `System.Dof` is not set and SolveSpace's free-parameter
test does not run (both sit in the `rankOk` branch of `System::Solve`, `system.cpp` in the py-slvs 1.0.6 sdist); and SolveSpace solves
"param = param" equations (Coincident, Horizontal, Vertical, zero distances) by substitution first, which absorbs a repeated one without any
flag (`test_a_repeated_vertical_is_counted_right_where_py_slvs_is_not`). The cost, `backend/tests/bench_freedom_cost.py` (this container,
x86, patched py-slvs; the Pi 5 not measured):

| Sketch | Code | Plain solve | With freedom | Probe systems | DOF |
|---|---|---|---|---|---|
| Slot on the origin | 5 | 1.2 ms | 32 ms | 23 | 3 |
| Hexagon, across flats | 0 | 4.0 ms | 31 ms | 6 | 1 |
| 25 rectangles | 5 | 16 ms | 268 ms | 14 | 75 |

It runs on explicit solves (the default `freedom: true`), not per drag frame. Affordable today; it is also the part of the backend with the most
calibration (nudge size, curvature, sliding probes, the doubt rule), and a redundant system is where its probes slide (34.7% against 4.3%).

**Once part 4 has made code 0 the rule, SolveSpace can answer itself.** Without redundancy, `System::Solve` sets `dof = n - m` (exact: each
substitution or single-equation solve removes one equation and one unknown), and with `andFindFree` it tests every unknown parameter: tag it,
rewrite the Jacobian without its column, and call it free if the rank is still `m`. For a Jacobian of full row rank that is exactly "this
parameter can move along the solution set" (the column is not needed, i.e. its unit vector is not in the row space), the same thing the probes
measure. What stands in the way, all in the py-slvs patch (`backend/third_party/py-slvs/`):

1. **The flag is not returned.** py-slvs's `System::solve(group, reportFailed, findFreeParams)` (`py_slvs/src/swig/slvs_swig.hpp`) passes
   `findFreeParams` to libslvs but copies only each parameter's `val` back to Python, not its `free`. Copy `free` back and expose it (SWIG).
2. **Substituted parameters read "not free".** A parameter removed by substitution keeps `free = false`; its freedom is that of the
   parameter it was replaced by (`p->substd`). Set it from there at the write-back in `System::Solve` (or expose `substd`).
3. **Parameters solved alone** (one equation in one unknown, tagged before the big system) are fixed, correctly.
4. **Cost.** One rank test per unknown parameter of the remaining system (SolveSpace's own comment calls it slow). Measure it against the
   table above; on 25 rectangles that is ~200 rank tests of a dense matrix, which may or may not beat 14 solves. **4a pays it twice per
   create** (found by 4a-4c): a constraint that holds where the sketch is (implied, or true by chance: every inferred relation the line tool
   makes) runs the analysis on "before" and "after". On 25 rectangles here: an implied Parallel 445 ms, a Horizontal on a new line that is
   horizontal by chance 540 ms, against 3 ms unchecked and 40 ms for a constraint that moves geometry (two plain solves).
5. **The rest stays.** A solve that is not code 0 (a user conflict being resolved, a file from before part 4) keeps the probes; the doubt rule
   is unchanged. The repeated-constraint case is gone only if 4a refuses repeats (its DOF check does); keep the repeated-Vertical test.

**Alternative, if 4 cannot make code 0 universal:** export the whole Jacobian at the solution (`System::WriteJacobian` / `EvalJacobian` with
no substitution and no single-equation solves; `MAX_UNKNOWNS` is 2048) and take its rank and null space with numpy's SVD. That handles redundancy
too (DOF = unknowns - rank; a Point is free when its share of the null space is not zero) and needs no nudge, but it is more C++ in the patch
than the two items above.

**Acceptance.** On every freedom test (`test_sketch_freedom.py`, `test_sketch_solver_answers.py`, the reports) and on the audit's files, the new
answer equals the probes' (DOF and free Points), while both run side by side; the bench re-run with the new column, plus 4a's check
(a refused implied Parallel and a created chance-held Horizontal on 25 rectangles, through the route). If the probes stay, cut 4a's cost
another way: analyse only the component(s) of Points the new constraint touches (the others' answer cannot change), or "before"'s
analysis once per sketch revision. Decide from the numbers:
replace the probes for code 0 (keeping them as the fallback), or keep them and record why. Either way: bump the patch's local version
(`1.0.6+didsa.2`) and update the two places that assert the literal (`backend/Dockerfile`, `tests/test_py_slvs_state.py`); DIDSA-VR's setup
reads it from the patch. The patch folder is GPL-3.0-only (`LICENSING.md`).

**As built (P6, 10 Dec; Progress row 6).** Decided: **replace the probes for code 0**, keep them as the fallback, the doubt rule unchanged.
The patch (`1.0.6+didsa.2`) does items 1 and 2 as written, plus two: it counts the equations substitution reduces to "a = a" (`System.Absorbed`:
the repeated-Vertical case, where `Dof` is one short and the flags wrong; any such equation sends the sketch to the probes), and it asks
SolveSpace's free-test question of every parameter at once (one orthonormalisation of the Jacobian's rows; a parameter is free when its unit
vector is not in their span) instead of re-writing the symbolic Jacobian per parameter (about n^4: 49 s on a chain of 400 free Points, now
O(m^2 n), 345 ms; not upstream's absolute rank cut, but the same flags on all 785 sketches the suite analyses). `analyse_freedom` asks its base solve for the flags
and answers from them unless the solve was not code 0, something was absorbed, or a helper parameter (the Point a Point-, Line- or
Circle-to-Circle distance or a Point on an Ellipse adds) reads free, since then `Dof` may count freedom no sketch Point shows. 4a compares two
counts only from one method (both the probes' when one side fell back). Item 4: 4a's check costs 21 ms for a created chance-held Horizontal on
25 rectangles (76 ms with the probes) and 15 ms for a refused implied Parallel (was 141 ms: 136 of it was py-slvs's "which constraint to
remove" search on the code-5 "after", which the check never read; it no longer asks for it); the component cut is not needed.

**On-device checks after the merge (owner; none done yet).** Record results in Progress row 6.
1. **Pi 5:** rebuild the image (`backend/third_party/py-slvs/README.md`, "The Pi 5 server"); the version line prints `1.0.6+didsa.2`.
2. **Pi 5 timings:** `docker compose exec cad-backend sh -c "CAD_API_KEY=x python tests/bench_freedom_cost.py"`; note the probes,
   flags and 4a columns against this container's (slot 18 / 3 ms, hexagon 31 / 8 ms, 25 rectangles 32 / 5 ms; 4a 21 / 15 ms).
3. **Line tool, 25 rectangles** (Flutter and VR): inferred Horizontals and Verticals appear with no felt lag; an implied Parallel is refused
   with the redundancy message.
4. **Free-Point colours** (Flutter and VR): a half-constrained rectangle shows the right Points free; dimension it fully and none are; drag
   a free Point and the colours stay right.
5. **Fallback sketches:** a circle-to-circle or point-to-circle distance and a Point on an Ellipse still colour right (these use the probes).
6. **Small and large:** a 0.01 mm distance reads the right DOF; a long polyline (100+ Points) stays responsive to draw and drag.
7. **Saved files:** a few existing `.didsa` files open with the same DOF and colours as before.

**Other notes from S.** py-slvs is built without SWIG's thread option, so a solve holds the GIL: two requests never solve at once (the static
`System` is safe), and a long solve makes other requests wait. SolveSpace's own `master` replaced this solver; moving to it was not evaluated
(a different API and different answers everywhere, so a project of its own).

## Part O. The origin: strategy

### What exists

- **Sketcher:** every sketch has one origin Point, pinned by the solver, drawn as a small indigo square, snappable, usable in
  constraints. On a face or offset plane that point is the sketch's **placement** origin (`SketchFeature.origin`,
  `docs/view-override-edit-alone-sketch-origin-plan.md`), not the part origin. The part origin is not shown and not referable there.
  There are no sketch axes.
- **3D (Flutter):** the three default planes (`viewport3d/reference_planes.dart`) are drawn, hit-tested, hideable
  (`Part.hidden_reference_planes`), and referable as `PlaneRef.fixed_plane`. There is a corner triad and a view cube for orientation, but
  **no origin point and no axes as selectable objects**.
- **Feature tree (Flutter and VR, the assembly-tree contract):** an **Origin folder** already exists. Since contract version 4
  (X6, 2 Dec) the live part's first row is `origin_folder` (key `K#origin`) holding the three `default_plane` rows `K#plane:xy` / `xz` /
  `yz`, with eyes fed by the tree input `default_planes_hidden` (from `Part.hidden_reference_planes`). Since **version 6** (E1, DIDSA-CAD
  #448, and E4, DIDSA-VR #114, 8 Dec; owner, 5 Dec) **every part row** opens to its Origin folder, **read-only away from the live part**
  (no bar actions, no eye, and a picker locks them). It holds planes only: no point, no axes. Spec: `docs/assembly-tree/spec.md`
  sections 7 and 13; vectors from `tools/assembly_tree_vectors/` (`reference.py`, `generate.py`); clients
  `client/lib/assembly/assembly_tree_model.dart`, `client/lib/viewport3d/assembly_tree_view.dart` and `part_screen.dart`, and DIDSA-VR
  `scripts/tree/occurrence_tree_model.gd` (+ `occurrence_tree_view.gd`, `design_table/build_tree.gd`, `table_tree_window.gd`).
- **Axes in the model are ad hoc:** `FixedAxis` (x/y/z) exists for pattern directions; Revolve and Revolve-surface `axis_ref` only take
  a Sketch Line (you cannot revolve about Z without drawing a line); `PointRef` has no "origin" option; mates (`MateEntityRef`) can use
  `plane_ref.fixed_plane` but not an origin point or an axis.
- **VR:** the same model, no origin object.

### What leading packages do (consensus)

SolidWorks (Origin + Front/Top/Right planes at the top of the tree), Onshape (Origin + Top/Front/Right; the origin is a default mate
connector), Fusion (an Origin folder: point O, axes X/Y/Z, planes XY/XZ/YZ, per-item visibility), FreeCAD (Origin: point, 3 axes,
3 planes per Body/Part):

- One **Origin** group at the top of every part and assembly: **1 point, 3 axes, 3 planes**, immutable, hide/show per item, drawn at
  world zero at a screen-constant size.
- **Selectable wherever a point, axis or plane is accepted:** sketch planes, revolve axis, circular pattern axis, mirror plane, plane
  creation (offset, angle about an axis), measure, and **mates** ("mate part origin to assembly origin" is the usual way to place the
  first component).
- **Every sketch shows the part origin projected onto its plane** (and the axes that lie in the plane) as fixed reference geometry. That
  is the point users "start on".
- These references never break: they have no topology to lose. That makes them the most robust references in a model, and good
  practice is to build design intent on them.

Your hunch is right: the origin runs through `PointRef`, `PlaneRef`, the axis refs, mates, sketch external references, the native
format, the AI plan (`ai_plan.py` builds sketches and mates), and VR. Done as one **reference type** that every picker accepts, it adds
small changes in many places rather than a deep change in one.

### Plan (each part its own session; backend first)

- **O0. Design (one session with the owner, output: `docs/origin-scope.md`).** Settle the owner decisions below; list every consumer to
  change (today 23 files in DIDSA-CAD's backend and client and 7 in DIDSA-VR's `scripts/` name `fixed_plane`, `hidden_reference_planes`
  or `fixed_axis`, plus `ai_plan.py` and the AI eval fixtures; since 8 Dec also the assembly-tree contract: `origin_folder`,
  `default_plane`, `default_planes_hidden` in the spec, the vector tools, `vectors.json` and both clients' tree code, listed under "What
  exists"); write the exact schema; and work out O2's frame change. Today a sketch's
  pinned origin point is its local (0, 0), and DIDSA-VR builds sketch frames itself (`SketchMath.with_origin`), so making that point the
  projected part origin changes what both clients assume. O1-O5 are handed out from that document, not from this outline.
- **O1. Backend model.** Stable ids for the origin set: point `origin`, axes `x`/`y`/`z`, planes `XY`/`XZ`/`YZ` (the existing ids). Add
  `PointRef.fixed_point: "origin"` (named like `PlaneRef.fixed_plane` and `fixed_axis`); an axis reference usable everywhere (`AxisRef`: `fixed_axis` | `edge_ref` |
  `sketch_line_ref`, generalising `PatternAxisRef`) and accept it in Revolve, Revolve surface, Circular Pattern, Helix and create-plane
  "angle about axis"; `MateEntityRef` takes the origin point and the axes. Resolution in `create_plane.resolve_point_ref_position` and
  friends. **One reference type replaces the scattered ones** (owner decision above): `PlaneRef.fixed_plane`,
  `FixedAxis` / `PatternDirectionRef.fixed_axis` and the Sketch-Line-only `axis_ref` of Revolve / Revolve surface all become the origin
  references, not extra options beside them. Native format changes; bump `SCHEMA_VERSION` and regenerate the repo files. Graph: no
  dependency (nothing upstream). Tests per consumer.
- **O2. Sketch projection.** Every sketch carries the part origin and, when they lie in its plane, the world axes as locked reference
  geometry: a point and construction lines with a new external-reference kind (`part_origin`, `world_axis`) that follows the sketch's
  basis (flip / rotation / placement origin). Recommended, now that no file compatibility is owed: the sketch's one pinned origin point
  **becomes** the projected part origin in every sketch, as in SolidWorks and Onshape, so "start on the origin" always means the part
  origin. The face-corner placement origin (`SketchFeature.origin`) stays the sketch's frame, and when it is a body vertex the user can
  still snap to it as an ordinary reference point. Do not keep two pinned origin points. Usable in Coincident, Point on Line, Collinear, Symmetric, Mirror about. Inference snaps to them. Decide with the owner:
  infinite axis lines or clipped to the view.
- **O3. Flutter 3D.** **Extend the existing Origin folder** (it is there for every part row since contract version 6; see "What
  exists"), do not add a second one: add the origin point and the three axes beside the three planes, each with its eye on the live part.
  That is an assembly-tree **contract change (version 7)**: spec section 13 (new row kinds, keys such as `K#origin:point` and
  `K#axis:x`, the counts), `reference.py` and `generate.py` (new and changed cases, `generate.py --changed`), `vectors.json`, and the
  tree input `default_planes_hidden` becoming the origin items' hidden map, renamed with the model field
  (`Part.hidden_reference_planes` becomes `hidden_origin_items`, no migration). Flutter adopts v7 in the same PR, as E1 did; VR adopts it
  in O5. draw the origin and axes at world zero at a screen-constant size; hit-testing and
  every picker (sketch plane, revolve axis, pattern axis, mirror plane, plane creation, measure, mates) accept them.
- **O4. Assemblies.** The root part's Origin is the assembly origin. E1 made the Origin rows of non-live parts read-only and locked in
  pickers; picking an occurrence's origin for a mate needs that lock lifted for the mate pickers (decide in O0; spec section 13 changes
  with it). "Mate to origin" (coincident origin-origin plus the three planes,
  or one "fix at origin" action) for the first component; each occurrence's own origin is pickable for mates.
- **O5. VR parity.** Draw and pick the origin set in VR (design table and assembly tools); adopt the tree contract version 7 from O3
  (copy the vectors to `tests/fixtures/assembly_tree_vectors.json`, `occurrence_tree_model.gd`, `build_tree.gd`'s
  `default_planes_hidden`); a VR plan from O1's API.

**Sequencing with the tree work (8 Dec):** the assembly-tree overhaul (`docs/assembly-tree-overhaul-scope.md` section 15) is still
landing chunks that edit `part_screen.dart`, `assembly_tree_view.dart` and the contract. O3 and O5 change the same files and the
contract version, so start them when no tree chunk is open, and take the next free contract version (7 unless another chunk took it). **O3a took version 7** (DIDSA-CAD #467, merged 15 Dec): the next tree chunk or
O session that changes the contract takes 8; VR adopts 7 in O5a.

Already settled by the tree work (owner, 5 Dec): an Origin folder at the top of every part row, read-only away from the live part.

Owner decisions for part O, **settled in O0 (8 Dec, each the recommendation; [`origin-scope.md`](origin-scope.md) section 1)**: the first
component is not auto-mated (it stays grounded at the origin; O4 adds Mate to origin); sketch axis lines are infinite; the corner triad
stays in its corner only; the sketch's pinned origin becomes the projected part origin (the placement origin only sets the frame); mate
pickers and Measure may pick another part's Origin items; and every world axis parallel to a sketch plane is shown, not only those in it.
**O1-O5 are handed out from `origin-scope.md` and [`origin-worker-briefs.md`](origin-worker-briefs.md)**, which split O3 into O3a / O3b and
O5 into O5a / O5b and correct a few points of the outline above (its section 2).

## Verification notes

- Measured here: the backend solver and prototype on the attached parts and synthetic sketches (numbers above). The fix in item 4 (final,
  `copy_circle_id` form): the whole backend suite passed (3990 passed, 1 skipped); each new test was seen failing against the version
  before its fix.
- Not run: the Flutter client and VR client (no code changed there yet). Nothing was tried on a device or the headset.

## Progress

| Part | What landed | Tests | Ran | Not run / not verified |
|---|---|---|---|---|
| 1 Backend freedom (P1, branch `ccr-0c666837-qfpnrl`) | **1a** `_solve_sketch_once` solves with `reportFailed=False`; only a solve that ends not converged is rebuilt from its start positions and solved again with `reportFailed=True` for `system.Failed` (positions still from the first solve; same Newton, same start). The system build is one function now, `solver._build_system`. **1b** `app/sketch/freedom.py` `analyse_freedom` (method, rules and calibration in its docstring). **1c** `SolveResult` / `SolveResultResponse` gain `dof_is_lower_bound` and `free_point_ids`; `SolveRequest.freedom` (default true); `solve_sketch(freedom=True)`; point merge passes `freedom=False` (it reads `converged` only). `_has_free_motion` and the provisional floor are gone; the convergence overrides stay. | `tests/test_sketch_freedom.py` (new, 29; 36 after the review, next row): the three reports (circle 1, slot 3, lost diameter 3 and 0), the rectangle sequence (2; 1 with and without the companion Parallel, only the two right-hand corners free; 0), a floating rectangle (2, all free), a fresh slot (3) and one with length, angle and confirmed radius (0), a circle on the origin (1 provisional, 0 confirmed), a hexagon across flats (1, then 0 with an edge Horizontal), an ellipse (3, then 1), a spline, external references and a Fix, drag anchors not counting, the opt-out, a non-converged solve, a failed probe, the probe cap, determinism, the property test against `System.Dof`, the repeated-Vertical case, the 1a failed list and positions, the 25 rectangles (one `reportFailed=False` solve; timing reported with `check_timing`), the API (`solve`, `solve-and-refresh`, the value PATCH). Two tests in `test_bugfix_provisional_size_constraints.py` grounded a circle and a slot with a drag anchor to reach `dof` 0; they now ground with a Fix (anchors never count). | Whole backend suite (`-n 8`): 4016 passed, 1 skipped, 4 failed (all `test_planetary_gear_jobs.py`, job-cancel timing; CI runs that file serially; it passes alone, 8 passed). `main` in the same container: 3991 passed, 1 skipped. 25 rectangles: one solve 16 ms (2,087 ms before), solve with freedom ~250-300 ms (this container). | No client reads the new fields yet (parts 2 and 3). Not measured on the Pi 5 server: the analysis adds a few solves to every solve that does not opt out (the reports 7-40 ms here; the 25 rectangles ~0.3 s). Nothing on a device or headset. |
| 1 review (`/code-review high` on PR #454, fixes `aa2fcd2`; `/code-review medium` on that, fixes `fdd344a` and the last commit) | A probe counts as solved only by the main solve's own rule, now one function (`solver.solve_is_accepted`, behaviour unchanged for the main solve), which also refuses non-finite Points (pre-existing: the residual check read NaN as satisfied). An SVD failure reports doubt. With `freedom: false`, `dof_is_lower_bound` is also true when a drag anchor on a Point the sketch does not already pin was kept, or the solve did not converge. No free Point: DOF 0 without a solve. Not changed: `freedom` stays on by default (plan 1c; parts 2/3 add the opt-out); the stricter rule costs ~7-9% of the analysis (25 rectangles ~300 ms). Finding 5 (a large component reading false doubt) traced to py-slvs: see "For part 4". A rerun found the circle report's flake and its cause ("Found, not fixed"). | 7 more in `test_sketch_freedom.py`: the stricter solved rule, NaN in the shared rule, an SVD failure, rows of ten squares (0 and 1 exact for 0.5 and 5 mm, only the squares beyond a missing width free), the redundant row (exact or doubt), the lower-bound contract (anchor kept, anchor on the origin); the circle report test now checks exact or doubt by the process's state. | Whole suite on `fdd344a`: 4026 passed, 1 skipped, 1 failed (the circle report, after the merge test on the same worker; reproduced, cause above); `test_planetary_gear_jobs.py` alone 8 passed. After the circle test change: the freedom file clean, in a poisoned process and right after the merge test (all pass); whole suite on `4251e38`: 4027 passed, 1 skipped, 0 failed. | The py-slvs state bug is not fixed. Nothing timed on the Pi 5; nothing on a device or headset. |
| 5 Refresh re-solves | Branch `ccr-0716dbcb-4vyvp3`. `refresh_external_references` re-solves a scratch copy when it moved any Point (more than 1e-9 mm), external references pinned, and writes it back only if it converged; when it does not, only the starting guess is written back (the old rigid move). In the scratch copy the free Points of Circles and Arcs on a moved centre are first moved with it, as the solve's starting guess. `_follow_circle_centre` moves only the converted copy (scaled while its rim is locked) and the pinned Points of other Circles on the centre (a Fixed user circle or arc cannot be carried by the solve, so its pinned Points are moved rigidly). `_sync_provisional_radius_dimensions` only touches radii whose far end is pinned. Re-attaching a centre to an edge another centre Point tracks now: `422 already_referenced` (`point_id`, `point_number`), decided with the same reference history as the re-attach's own refresh. Trimmed copy (owner decision): only checked that a `copy_circle_id` naming no Circle is harmless. The refresh stays in the features listing (out of scope). The attached test file was not re-saved: its existing test documents the stale r 32.9 and still passes | `test_circle_centre_reference.py`: user arc carried whole, line on a user circle's rim stays horizontal, attached part fixed by a listing after its references move, write-back only on convergence, no solve when nothing moved, `copy_circle_id` naming no Circle, re-attach refused, Fixed user circle and Fixed user arc move with the centre, a shared pinned Point moves once, an arc pinned only by another entity's Fix is not dragged. Each was seen failing before its fix (the `copy_circle_id` and Fixed-circle checks pass on both) | Whole backend suite on the final code (after both review commits): 4002 passed, 1 skipped. The first run, before the reviews, had 4 failures in `test_planetary_gear_jobs.py` (job timing under `-n 8`) that passed on rerun | No client change, so no Flutter or VR run. Feel of a moved reference in either client not tried; nothing on a device or headset |
| O0 Origin design (branch `ccr-51a0ba77-xiz3i1`) | `docs/origin-scope.md` (owner decisions D1-D6, the origin set, the schema, the sketch frame change and its VR impact, tree contract v7, every consumer in both repos, the format change and the files to regenerate, sessions O1-O5b) and `docs/origin-worker-briefs.md` (one brief per session). No code | - | Every code pointer checked against DIDSA-CAD `786e896` and DIDSA-VR `5c6f9f4`, except those the scope's section 15 lists | No implementation; no test run (docs only) |
| S Solver state (branch `ccr-95879f97-7fyrj0`, DIDSA-CAD PR #457, DIDSA-VR PR #115, both merged 9 Dec) | **No upstream fix**: py-slvs 1.0.6 (Mar 2025) is the latest release; realthunder/slvs_py's `main` since then only adds a CMake 4 flag and still points at realthunder/solvespace `73a181b` (also this repo's `tools/solvespace-reference/vendor`), whose `SolveLinearSystem` is unchanged; SolveSpace's own `master` replaced that solver with an Eigen one behind other bindings. **Patched build:** `backend/third_party/py-slvs/` holds the patch (against the PyPI sdist, sha256 checked: `SolveLinearSystem` zeroes `X` on entry, so a skipped singular row gives `X[i] = 0`; full-rank systems get the same step as before; version `1.0.6+didsa.1`; build requirements pinned, SWIG 4.1.1 as in the published wheels), `build_wheel.sh` and a README (cause, upstream check, each install, the Pi 5 steps). Pinned in: `backend/environment.yml` (py-slvs removed, a note), `backend/Dockerfile` (a build stage with conda-forge compilers; the final stage checks the version), so CI's amd64 and arm64 legs and the Pi's image; DIDSA-VR `tools/setup_test_env.sh backend` (builds and installs it, replaces PyPI's wheel in an older env). Licence: the folder is GPL-3.0-only (`REUSE.toml`, `LICENSING.md`). `freedom.py` gains a calibration observer hook (None in production) and its docstring the before/after; `tests/freedom_calibration.py` (new) is the logger, kept so it can be re-run. **Calibration, one process, the same 332 analyses before (PyPI 1.0.6) and after (patched):** probes on redundant systems solved / failed 650 / 186 before, 626 / 0 after; sliding rate on redundant systems 37.4% before, 34.7% after (4.3% elsewhere both; the slot report 11 of 18 and 9 of 16), so sliding is least squares on a redundant system, not the stale state; boundary singular values noise <= 0.047 both, signal >= 0.582 / 0.587; largest singular value no freedom <= 0.0158, some >= 0.653 both; point shares <= 2.7e-8 / >= 0.289 both (thresholds unchanged); doubt beyond the four tests that force it: 3 before (the redundant row of squares, two redundant-but-consistent answers in `test_sketch_solver_answers.py`), none after. A first "before" run of the same selection (test file slightly different) had 62 failed probes and only the row in doubt: under 1.0.6 the answers moved with the process's history; the two "after" runs were identical. **The row of squares** (part 1's "for part 4") was this bug: with the patched build it moves from any nudge and reads exact (0, nothing free) at 0.5 and 5 mm. | `tests/test_py_slvs_state.py` (new, 3): the installed version is the patched one; in one process the circle report from a nudge, the poisoning sketch (`tests/data/py_slvs_state/poisoning_sketch.json`, captured from the merge net test's failing "before" solve: code 1 here; the test asserts only that it does not converge, as codes have differed on arm64), the circle from the same nudge again converges and lands bit for bit where it did; the circle report's freedom right after the poisoning solve is exact. All three fail on PyPI's 1.0.6 (seen) and pass on the patched build. `test_circle_report_has_one_dof_the_radius_and_its_centre_is_fixed` asserts exact with no poisoned branch (`_py_slvs_can_move` removed). `test_a_redundant_row_of_squares_reads_exact_or_doubt_never_a_wrong_count` became `test_a_redundant_row_of_squares_reads_exact` (0.5 and 5 mm). | The replay experiment: stock, the circle moves, then not after the poisoning solve, twice; patched, it moves after it, and the merge test's whole sweep never poisons it. Whole backend suite on the patched build (this container, `006f429` plus the next commit's test change): `-n 8` 4036 passed, 1 skipped, 9 failed, all job-concurrency tests (`test_planetary_gear_jobs.py` 4, `test_bevel_pair_jobs.py` 5: "only one job runs at a time" across xdist workers; CI runs the planetary file serially and the bevel pair files in their own leg); `-n 1` 4045 passed, 1 skipped, 0 failed (31 min), those nine included. The backend image built here from `backend/Dockerfile` (amd64, a local Docker daemon; the sandbox's proxy CA added to a local copy of the base image only for the build, not in the repo) and the S, freedom and circle-centre tests run inside it (72 passed). DIDSA-VR `tools/setup_test_env.sh backend` run here on an env with PyPI's wheel (replaced it) and again (kept it). After both review rounds (`07c214b`): `-n 8` 4049 passed, 1 skipped, 0 failed; CI on `07c214b` passes. | **Not run: the Pi 5.** The owner rebuilds the backend image there (`backend/third_party/py-slvs/README.md`, "The Pi 5 server"; the last command must print `1.0.6+didsa.1`); the build time on the Pi is not measured. Not built here: arm64 (no emulation in this container); CI built it on the pushed branch (`f4ac8f4`, run 48173944332: all six legs pass; arm64 core 3565 passed, 4 skipped, the new tests among them). Not measured: what the fix changes on the Pi's arm64 wheel, where py-slvs's codes for redundant constraints already differed from amd64 (DIDSA-VR `docs/status.md`, C8 correction; "varies between runs, cause not known" there fits this bug, not verified). Not changed: the client's reference copy of the same solver (`tools/solvespace-reference`, test-only) has the same `SolveLinearSystem`. Nothing on a device or headset. **Review** (`/code-review high` per PR, fixes in DIDSA-CAD `a0b7694` and DIDSA-VR `67d6391`, `/code-review medium` on each fix commit, its findings fixed in one more commit per repo): `build_wheel.sh` checks the sdist's members itself on Python before 3.11.4 (no `filter=`; tried on the real sdist); the calibration logger files fixture setup / teardown under its test; the pointers to `backend/environment.yml` name the patched py-slvs. DIDSA-VR: an older DIDSA-CAD checkout without the py-slvs folder keeps the env's py-slvs with a warning (a wrong `CAD_DIR` still stops), the version wanted is read from the patch, the tools checked are the build's own, a fixed build folder. Tried here: rebuild from PyPI's wheel, "present", a `main` worktree as an old checkout, a wrong `CAD_DIR`. Not taken: normalising the version string before comparing it (the patch writes it canonical). |
| 5b Convert decides references first (same branch and PR) | `convert_body_edge` (and every convert / reference-creation route sharing its helpers: vertex, face, the projected-edge ends) no longer matches an existing reference on a stored `(body_id, index)` that may be out of date. `_stored_references_now`, once per request with one reference history, decides every stored reference (vertex, circle centre, and the projected copies of body edges) against the current bodies by the refresh's own rule (`_decide_external_reference` / `_decide_subshape`); if any reference that is not lost is found at another index, or only by signature or history (it moved), it runs `refresh_external_references` first, so the stored indexes, the Points, the converted Circles / Arcs and the projected copies are where the current bodies put them, as the next listing would leave them (after the review: reusing a Point without that left it, and its Circle, where the last listing put them). `_point_tracking_now` then matches on the up-to-date index, a lost reference tracking nothing; `_new_external_reference` / `_new_circle_centre_reference` return the tracking Point's reference, and `_reference_point` (replacing `Sketch.add_or_reuse_external_vertex_reference` in the router) matches the Point on that stored object, since two stored references can share an out-of-date index until the next refresh. Part 5's re-attach refusal uses the same helper (one rule for both). The projected copies' idempotence check (`_convert_projected_body_edge`) matches on the up-to-date edge index and skips lost copies (the review found it had the same bug). Cheap for healthy references (the decision's fast path; the history is lazy and replayed at most once per request); a lost reference is decided again on every such request (a signature search, and a history replay the first time after an edit), which was accepted rather than trusting the last listing's verdict, since a lost reference can come back. From the medium review: a potentially-moved binding at its own index does not count as out of date (it never takes the fast path until confirmed, so it refreshed on every pick); after a refresh, lost Points are read from each reference's own decision (the refresh's list also names a lost copy's ends) and a copy the refresh could not re-apply counts as lost; the re-attach route reads the reference again after the refresh before keeping it for a refused re-attach; and each route checks its own payload (the edge or vertex exists, a degenerate edge, the face's kind) before the refresh, so a malformed pick changes nothing. A refusal decided after it (`already_referenced` on re-attach, a projection that cannot be made) may leave the refresh's result, as the next listing would. Not changed (pre-existing, from that review): the up-front decision of a circle centre does not apply the refresh's coplanarity check, so a rim tilted out of the plane with nothing else out of date is reused until a listing flags it; and a stored reference whose Point is missing would make the refresh raise, here as in a listing. Found while testing: the reverse case was a bug too (a rim that took over a stale index was answered with the other rim's centre and copy). Not changed: a scenario where the refresh's identity rule itself follows the wrong rim (a cylinder that becomes a tube: the old index now names the outer rim, same faces and centre, and the fingerprint has no radius) is the refresh's question, not 5b's. | `test_circle_centre_reference.py`: `test_converting_a_rim_whose_index_changed_upstream_reuses_its_centre_and_never_another_rims` (a disc with two holes; hole A deleted upstream renumbers B's rim 7 to 4; converting it again is the same centre and copy, its stored index now 4; a new hole whose rim takes index 7 gets its own centre; a listing then reports nothing lost and both circles in place) and `test_converting_a_vertex_whose_index_changed_upstream_reuses_its_point` (B's seam vertex). Both fail without the change (seen); the reverse case alone was checked against the old code too. From the review: `test_converting_a_rim_renumbered_and_moved_upstream_answers_with_its_centre_where_the_rim_is_now` (B also moved to x = 10 and resized to r 4: the answer and the Sketch have the centre at (10, 0) and r 4) and, in `test_convert_projected_body_edge.py`, `test_a_projected_copy_whose_edge_was_renumbered_upstream_is_answered_and_the_edge_now_at_its_old_index_gets_its_own` (the same two holes seen from a tilted Sketch: pinned ellipses); both fail on the first 5b commit (seen). From the medium review of that fix: `test_a_potentially_moved_reference_does_not_make_every_convert_refresh` and `test_a_malformed_pick_refuses_before_refreshing_anything`; both fail on `a0b7694` (seen). | In the whole-suite runs above. | No client change, so no Flutter or VR run; nothing on a device or headset. |
| S follow-up: hand-off for part 6 (9 Dec, same branch and PR) | Part 6 written (above): why the freedom analysis probes, what it costs, and how SolveSpace's own DOF and free-parameter test could replace it once part 4 makes code 0 the rule (two small additions to the py-slvs patch: return `free`, and give a substituted parameter its partner's), with the Jacobian export as the alternative. `backend/tests/audit_sketch_redundancy.py` (new, not collected): what py-slvs names redundant in the repo's saved sketches; its results are in part 4. `backend/tests/bench_freedom_cost.py` (new, not collected): plain solve against solve with freedom. | None (two tools, not tests) | Both tools run here: the audit (32 sketches, 26 code 0, 6 code 5) and the bench (the table in part 6); `ruff` clean | Nothing of part 6 built or tried: the free-parameter route is read from the sdist's `system.cpp` and `slvs_swig.hpp`, not run. The two "nothing named" sketches (slot report, lost diameter) not looked into. The Pi 5's timings not measured. |
| 2 Flutter colours (branch `ccr-53ebdf0a-mahd30`, PR #458, merged) | `SolveResultDto` parses `free_point_ids` (null when absent or opted out: the client keeps its last set) and `dof_is_lower_bound`; `SketchApiClient.solve(freedom:)` and `SketchController._solveDuringDrag` send `freedom: false` and keep the last colours. `SketchController` keeps `_freePointIds` with the Points that solve listed; `isPointFree` (an unlisted Point is free), `isPointPinned`, `isPointFullyConstrained`, `isEntityFullyConstrained` (converged and no defining Point free); padlock `hasGeometry && converged && dof == 0 && !dofIsLowerBound`. Deleted: `SketchRigidity`, `dofCostByConstraintType`, `controller.rigidity`, `isPointFullyPinned`, the count-based green and red in `sketch_canvas.dart` and `sketch_screen.dart` (the 3D colours); `dof_analysis.dart` keeps only `describeConstraint` (red from the solver's failed constraints). Drag gates (`beginPointDrag`, `beginLineDrag`, `_circleDragMode`, `_arcDragMode`, polygon): not in the free set; the Jacobian check stays as an extra refusal and cannot allow a pinned Point. The rigidity vectors test, cases and `export_rigidity.sh` are gone; the spec and `sketch-rigidity-vectors.json` stay (banner) until part 3. | `test/sketch_freedom_colours_test.dart` (new, 20): the three reports from the backend's own recorded answers (`test/data/dof_reports/`, made by `analyse_freedom` on the attached files and on the rectangle: circle dof 1, slot 3, rectangle 1 with only the two right-hand corners free), the canvas painting only the left edge green, the rules (not converged, lower bound, unlisted Point, older backend, replaced set), the drag gates including the arc centre on the origin, and the mid-drag solve sending `freedom: false` (seen failing without it). Fake backend in `sketch_controller_test.dart` takes `pinned` / `freePointIds`; five tests there and one in `dimension_types_test.dart` adapted. `dof_analysis_test.dart` removed (its cases are the old counts). | `flutter analyze`: no issues. Full `flutter test` on the code before the last test fix: 5212 passed, 68 skipped, 1 failed (`isFullyConstrained requires both ...`, which asserted the old grounding rule; rewritten); on the final code (`d532cf8`, after both reviews) the whole `flutter test`: 5213 passed, 68 skipped, 0 failed. The skips are live-store, live-backend, smooth-manifest and fuzz switches (no GPU skips were reported in this container). | How the colours read on a device. No live-backend run (fixtures are recorded, not queried). Deliberate, per this plan ("count-based 'over' goes with the count"): a redundant but consistent constraint no longer turns anything red or refuses a grab; only a failed solve or a degenerate pair does, until part 4 removes redundancy. |
| 3 VR colours (DIDSA-VR PR #117, branch `ccr-00269285-8l9yu8`; this doc PR) | `SketchSession` keeps `solve.free_point_ids`, `dof` (exact) and `dof_is_lower_bound` (`note_freedom`, `is_point_free`, `is_point_pinned`); a point the last solve did not list is free, a response without the set or with `null` leaves the last answer. `sketch_rigidity.gd` is a few lines over the set: an entity is green when the last solve converged and none of its defining points is free; red is unchanged (failed constraints, contradictory pairs). Padlock `has_geometry and converged and dof == 0 and not dof_is_lower_bound`; the VR "grounded" test is gone. `point_drag.gd`'s pre-grab rule gates on the set (centres, an arc end); the mobility oracle stays only as an extra refusal. `tests/helpers/fake_cad.gd` returns the field. Deleted in VR: the count, `sketch_rigidity_vectors.gd` and its fixture, `is_grounded` / `sketch_grounded` / `point_rigidity`, and (**not in the plan**) the deck's `Colours: Structure / Exact` switch with `SketchProjector.mobility_map`: with no structure count "Structure" meant nothing and "Exact" was a second, local answer beside the backend's. This PR deletes `docs/sketch-rigidity-spec.md` and `docs/sketch-rigidity-vectors.json` and rewrites the pre-grab rule in `docs/motion/sketch-projector-spec.md` 13.5 (the set, with the mobility oracle as an extra refusal); `docs/status.md`'s two mentions say the files are gone. **VR has no mid-drag solve** (its projector runs locally and only the drop sends `solve-and-refresh`), so nothing sends `freedom: false` there; the drop must refresh the colours and never opts out. | VR `sketch_rigidity_wiring` (rewritten around the set: the rules; a rectangle with every dimension made but two corners named free is not green; one distance leaves only the left edge green; no set, `null` and a replaced set; the padlock and the lower bound; red; the pre-grab rule and the oracle as an extra refusal; a drag asks the backend nothing and the drop's body carries no `freedom`; the view), `sketch_constraint_state`, `sketch_point_drag`, `sketch_shape_drag` adapted; new live-backend `e2e_sketch_rigidity` (in `e2e_ci_list.txt`): a rectangle from the origin and one line-to-line distance on a real backend: exact count 1, the two right-hand corners free, only the left edge fully, padlock off; a right-hand corner drags and the drop's answer is a fresh set; the top-left corner is refused; after the width every edge is fully and the count an exact 0 | VR `tests/ci.sh` on the final code (`56855bb`, after two `/code-review` rounds, `f8c427b` and `56855bb`): 7071 SMOKE lines, 0 failures (the first full run found one false, a view check whose helper sent no set; fixed, rerun). The review made the padlock need the same solve to carry the set as the count (an older backend's 0 for a floating shape is not trusted), and made a new set clear the cached entity colours. VR `tests/ci_e2e.sh` (70 tests with the new one; throwaway backend from this repo's `main` `1e6b3aa`, patched py-slvs `1.0.6+didsa.1` built by `tools/setup_test_env.sh`, throwaway store and hub): 1092 SMOKE lines, 0 failures on the final code. Two earlier runs of that list were not clean for reasons outside the sketch code: one, made while `ci.sh` ran, had `e2e_revolve_thin` time out at 120 s (passes alone in 5 s); one had `e2e_cloud_outage` (the store restart and upload resume) fail two assertions under load (3 of 3 alone: 18 true, 0 false; clean in the next full run) | How the colours and the refusals read on a headset (nothing was tried on a headset); the Pi 5; VR render tests; the new VR tests were written after the change and not seen failing on the count. Merge the VR PR before this one: VR's CI checks this repo's `main` out and its deleted vectors test compared against the file this PR deletes. Without part 1 a backend sends no set, so every VR point reads free and nothing is green |
| 4a-4c No redundancy (P4-I; DIDSA-CAD PR #461, DIDSA-VR PR #119, branch `ccr-a76f6e5a-450f76` in both) | **4a, backend:** `POST .../constraints` solves the sketch before and after the new constraint on copies (`app/sketch/redundancy.py`, `check_redundancy`), "after" from "before"'s solved positions; only when both converge and no Point moved (at most 1e-3 mm: an implied constraint already holds) are both analysed (part 1's `analyse_freedom`); neither count a lower bound and the DOF not dropped: `422 {"type": "redundant_constraint", "kind": "dimension" \| "relation", "message"}`, nothing added (owner decision: dimensions too). Not checked: provisional distances and a create carrying `number` (an undo re-making a deleted constraint; both clients send it). Conflict and doubt create as before; a constraint that moves geometry is never refused (the first rule compared counts at two solutions and refused real dimensions: found by DIDSA-VR's e2e, the plan's "Found by 4a-4c" (3)). `_add_constraint` is the route's old chain, used by the check and the create alike. AI plans (`ai_plan._create_distance` and the Flutter translator) skip a refused plan dimension instead of failing the step (review). **Flutter:** `ApiException.isRedundantConstraint` / `detailKind`; "Already defined by other dimensions or relations" / "Already implied"; a refused ghost is cancelled with `_dimensionSelection` kept; a refused horizontal / vertical distance (or any failed one) puts back the linear one it replaced, with its number, and re-solves; inferred relations, snaps and tool ties dropped silently when refused (`_unlessImplied`); 4c's Parallel only when not refused; several picks and Fix skip a refused one and keep the rest, the message only when none was made (`_createSkippingImplied`, review); Unfix's undo numbered (review). **VR:** the same words and rules (`redundant_kind`, `redundant_message`); a refused dimension cancels that candidate, the other candidates stay and the drop steps back to them; **new in VR:** the line-to-line distance's companion Parallel (as the flat app), same undo step, only when not refused, taken out by the take-back rule; a Parallel that fails otherwise is said. | Backend `tests/test_redundant_constraint_refusal.py` (19): report 1's rectangle (Parallel 422, then code 0, exact 1, the right-hand corners free), report 2 (Horizontal 422, code 0), the circle report's own Horizontal, a redundant dimension and relation, a conflict and doubt created, a non-converging sketch not checked, provisional and numbered creates not checked, errors unchanged, nothing moved, the row of squares (second height 422, then exact 0), the mitred frame's angle, inputs not mutated, moved vs not moved, a count that rose at one solution is doubt, an implied constraint refused off its solution, the VR dimension sequence never refused, a braced rectangle's AI plan. `test_sketch_solver_answers.py`, `test_stage_phase43_v2_external_edge_reference.py` and `test_angle_constraint_quadrant.py` adapted (their redundant constraints are now 422s). `audit_sketch_redundancy.py` gains a "4a:" column. Flutter `sketch_controller_test.dart` (12 in a new group), `ai_plan_translator_test.dart` (1). VR `sketch_redundant_refusal` (headless; 13 of its checks fail on `main`'s session code) and `e2e_sketch_redundancy` (live: report 1 by the line tool, a second Vertical, a length restating the width, report 2); `e2e_sketch_dimension_options` now expects the line-to-circle far side, made after the radius is set, refused. | All on the final code (DIDSA-CAD `8a9cae3`, DIDSA-VR `21e7084`), patched py-slvs `1.0.6+didsa.1`, one after another: whole backend suite (`-n auto`) **4068 passed, 1 skipped, 0 failed** (a run alongside heavy load had 4 planetary-gear job timing failures; they pass alone and in this rerun); `flutter analyze` no issues; whole `flutter test` **5226 passed, 68 skipped**; VR `tests/ci.sh` **7101 SMOKE lines, 0 failures, 0 warnings**; VR `tests/ci_e2e.sh` (all 71 tests, backend from this branch) **1114 SMOKE lines, 0 failures**. `audit_sketch_redundancy.py` before and after: 32 sketches, 26 at code 0 and 6 at code 5, unchanged; all 12 named constraints read "4a: refused" (the circle report's Horizontal and 2 cardinal Distances, each frame copy's 2 Angles and Perpendicular); the slot and lost-diameter sketches name nothing (4d). Reviews: `/code-review high` on each PR (fixes `5f2b1fa`, DIDSA-VR `f77cf9d`), `/code-review medium` on those fix commits (`92f2555`, DIDSA-VR `cadff70`); the no-move rule (`61ab7cc`, after the e2e) had its own `/code-review medium` (`c0be62a`). **Cost** (this container, median of 5 creates through the route): unchecked (provisional) 3 ms; a constraint that moves geometry 40 ms on 25 rectangles, 8 ms on a row of 10 squares (two plain solves); one that holds where the sketch is costs two full analyses: an implied Parallel 445 ms (25 rectangles) / 12 ms (row of squares), a Horizontal on a new line that is horizontal by chance (the line tool's inferred case) 540 ms on 25 rectangles. **CI and merge (9 Dec):** #461 green on `97653ca` (backend amd64 and arm64: core, gears, bevel_pair; client analyze-and-test); DIDSA-VR #119 headless and render green, its e2e failing before #461 merged only on the 9 checks that need 4a (`e2e_sketch_redundancy`, the options test's far side: that job checks out DIDSA-CAD `main`). #461 merged first, then #119 after its e2e re-ran against the new `main` (result in DIDSA-VR's `docs/status.md`). | Nothing on a device or headset (how the messages read, the Dimension tool stepping back). The Pi 5 server (needs this and S's patched build; expect the costs above to be slower there). **Open:** (1) the cost of a constraint that holds where it is on a large sketch, paid by every inferred relation the line tool makes (about half a second per relation on 25 rectangles here): part 6, or analysing only the component the new constraint touches, would cut it. (2) The two doubt / conflict cases in "Found by 4a-4c" create the constraint as before. (3) Flutter cancels every candidate of a refused ghost; VR cancels only the refused one. (4) Pre-existing: an undo that re-makes a constraint keeps stale ids in later undo steps; an undo re-make without a number can be refused silently in VR. A Fix on several picks that skips an implied one says nothing about the skipped pick. Each has a home: "Found by 4a-4c: where each issue goes". |
| 4d, 4e, deletion (P4-II; branch `ccr-dfb86e39-6k26h2` in both repos, DIDSA-CAD PR #462, DIDSA-VR PR #120) | **Every converged solve is now `result_code` 0, by rule:** `solve_is_accepted` is code 0, every Point finite and every measured dimension holding; a redundant answer (4 / 5) is not converged. Part 6 can start from that. **4e:** `FixedConstraint` holds each of its Points with one where-dragged constraint (`SolverBuilder.fix_point`): a Point already pinned (the origin, a drag anchor) or named by a second Fix gets none, so a Point is never held twice. A constraint whose every Point is pinned (origin, external references, Fixed points) is left out of the system and checked against the pins (`solver.constraints_not_holding`: the constraint solved alone, holding when no Point moves more than 1e-4 of the constraint's own size, so an angle is judged to about 1e-2 degrees however large the sketch); a violated one makes the solve not converged and is named in the failed list. **4d:** once 4e was in, the slot was the only shape tool whose set was redundant. Every other tool, fresh and Fixed, measured at code 0: arc, circle, ellipse, ellipse arc, hexagon with and without reference circles, triangle, the rectangle and three-point rectangle, spline, and pattern and mirror instances (which add no constraints). The slot's new set (`models.Slot` docstring): each arc's own end-radius tie; two construction chords a-b and c-d (`chord1_id`, `chord2_id`, additive in `SlotResponse`), each centre on its chord and chord 1 perpendicular to the centreline; line1 parallel to and the same length as the centreline. That is seven equations for twelve parameters, DOF 5. Three sets were measured on a radius-dimensioned slot given a Horizontal or Vertical centreline (rotations of 5-175 degrees, 72 cases) and 120 random drags: this one ('new') 26/72 and 114/120 stay a slot; AtMidpoint on the chords with the end-radius ties dropped 48/72 and 117/120; a hybrid 36/72 and 117/120; the set on `main` 0/72 and 0/120 at code 0. 'New' was kept because each arc keeps its own end-radius (delete a chord and the arcs stay circular) and Arc Length (which replaces an arc's end-radius with an slvs arc) keeps working. **Known limitation, for part 6:** a large Horizontal / Vertical turn (well past about 30 degrees) can land on a mirrored or stretched slot at code 0; small turns and drags stay a slot (`test_independent_shape_sets.py` turns 4 degrees). **Deletion:** before deleting, the whole suite ran with an assertion that no override fires. It recorded 652 accepted non-zero solves in 48 tests: hand-built redundant polygons and slots, redundant-by-design tests, the circle report and mitred frame data, Fixed side checks, the arc merge and probes. Each was fixed (the slot set, the data, the tests rewritten to expect not converged). Deleted: `_residual_verified_convergence` and its geometry helpers, the Slot and Ellipse overrides, `_ellipse_owned_at_midpoint_constraint_ids`, `_REDUNDANCY_SAFE_CONSTRAINT_TYPES` and `_RESIDUAL_CHECKABLE_CONSTRAINT_TYPES`. The provisional floor and `_has_free_motion` were already gone (part 1). **4a with the deletion (the recommended rule):** 'before' converged and 'after' at code 4 / 5 with nothing moved is refused as redundant without the freedom analysis (`RedundancyCheck.implied_by_rank`); 'after' at code 0 still compares the counts. **Clients:** Flutter's `SlotDto` / `SketchSlotView` carry the chords; they are construction lines owned by the slot (intact check, hybrid drag, delete cascade, undo). DIDSA-VR's `shape_proposals.gd` counts them as the slot's own lines. The shape vectors are regenerated (only the 4 slot cases change). Neither client builds a shape's constraints itself: every shape tool calls the backend's route. Flutter's one client-side tie, a fresh midpoint Point's AtMidpoint, is independent. **Files (owner decision: regenerate):** throwaway scripts (not committed) converted the slots (slot report, lost-diameter sketch, `py_slvs_state/poisoning_sketch.json`). They also dropped the restating user constraints the audit named: the circle report's Horizontal, and the mitred member's first Angle in every copy (`frame_a_save_as_source.DIDSAprt`, `mitred_frame_member.didsa.json`, `table_top_frame/Frame_A.didsa`, the client's `frame_a_legacy.didsa` and fixture, DIDSA-VR's demo `Frame_A.didsa`). **Deviation:** `SCHEMA_VERSION` is not bumped (about 140 literal `schema_version: 1` sites in both repos; the API stays additive). A slot saved before this fails to load with the format's missing-field error (`chord1_id`), not a version error. | New `test_independent_shape_sets.py` (48, 7 from the reviews): every shape fresh and Fixed at code 0 and (Fixed) DOF 0 exact; pattern and mirror instances; a slot with a Horizontal Angle on its centreline (4d), one with a horizontal centreline and a dimensioned side, drags of each corner and centre; the chords over the API; a Fixed user Arc's end equal-radius next to its pins, with what is tied to it still moving (4e); a Fix on a whole Spline (4e); a violated pinned constraint named; shared pins counted once; a dimension between the origin and an external reference checked, not solved; every constraint names every Point it sends to the solver. New `test_converged_is_code_0.py` (51) replaces `test_residual_verified_convergence.py`: its scenarios kept and read by the new rule, restatements not converged, the API refusing a restated confirmed radius. `test_redundant_constraint_refusal.py` +3: the rank refusal, that rectangle dragged through the drag route, a restatement beside the rectangle tool's centre refused (not a conflict). Adapted: `test_sketch_freedom`, `test_dof_with_redundant_constraints`, `test_sketch_solver_answers`, `test_bugfix_provisional_size_constraints`, `test_stage15_constraints`, `test_stage_slot_entity`, the point-circle and line-circle side checks, `test_arc_length_constraint`, `test_py_slvs_state`. On `main`, 38 of the new tests fail. Flutter `sketch_controller_test.dart` (the slot tool's set and chords). DIDSA-VR `sketch_shape_vectors` (3 chord checks). | **Final code** (DIDSA-CAD `f422050`, DIDSA-VR `b5a5aed`, after both reviews): whole backend suite **4107 passed, 1 skipped, 0 failed** (4099 with `-n 8`, the 8 planetary-gear jobs on their own); DIDSA-VR `tests/ci.sh` **7106 SMOKE lines, 0 failures, 0 warnings**; DIDSA-VR `tests/ci_e2e.sh`, all 71 tests against a local backend from `f422050`, **1114 SMOKE lines, 0 failures**; both audits as below. The client is unchanged since `955b12e`, so its runs there stand. **First runs**, on DIDSA-CAD `955b12e` and DIDSA-VR `165eb45`, patched py-slvs `1.0.6+didsa.1`: whole backend suite (`-n 8`, the planetary-gear jobs on their own as CI does) **4100 passed, 1 skipped, 0 failed**; `flutter analyze` no issues; whole `flutter test` **5226 passed, 68 skipped**; DIDSA-VR `tests/ci.sh` **7104 SMOKE lines, 0 failures, 0 warnings**; DIDSA-VR `tests/ci_e2e.sh` (all 71 tests, backend from this branch with the first review's fixes, DIDSA-VR `b686586`) **1114 SMOKE lines, 0 failures**; its first run found two e2e tests making a dimension the backend now refuses (a restating angle to horizontal; a horizontal distance equal to a flat line's length, a double root), both changed in DIDSA-VR. `audit_sketch_redundancy.py` on the regenerated files: **32 sketches, all 32 at code 0, nothing named redundant** (before: 26 / 6). Every native file in both repos loaded and solved: 116 sketches, 115 at code 0; the one not is `poisoning_sketch.json` (code 1, by design). **Reviews:** `/code-review high` on #462 (fixes: the commit "Review fixes for #462"): (1) a Line tangent to an Arc at the end they share (the tangent arc tool's case) was a double root of the Tangent's distance form (zero Jacobian row: code 5), so the solve did not converge and 4a refused it by rank; at a shared rim Point `TangentConstraint` is now the radius to that Point perpendicular to the Line (`Sketch.add_tangent_constraint` picks the shared Point; code 0, the DOF drops by one). (2) The pinned check's tolerance was 1e-4 of the sketch's diagonal, so an angle between short Fixed lines in a large sketch passed 2 degrees out; it is now 1e-4 of the constraint's own size. (3) The rank refusal also asks that the measured dimensions hold. (4) This row's `fix_point` wording. Not changed: old files with a slot or a restating constraint (the owner's decision: regenerate, no migration). `/code-review high` on DIDSA-VR #120 (fixes `cc1e32c`): 3 more chord checks, the status entry's commits, the e2e helper's `.pyc` back to `main`'s; `/code-review medium` on `cc1e32c` (fixes `b5a5aed`): `cc1e32c` also read a Length on a slot's chord as its width and refused a corner grab, which the flat app and the projector spec do not, so that is reverted for parity (a spec question, both apps) and one of the checks goes with it. `/code-review medium` on `4a80000` (fixes: the commit "Review fixes for 4a80000"): the shared-point form is chosen when solving (`Sketch.tangent_solver_form`), so a Tangent stored the old way or joined to its arc by a merge is solved the same; a Line ending on its curve at both ends (a chord) cannot be made tangent; a merge that collapses the tangent Line is refused; the check's floor is 1e-3 mm (two Fixed Points an earlier solve made coincident agree only to its convergence); 4a refuses by rank only when the new constraint holds alone where the sketch is (`solver.constraints_not_holding`, the pinned check renamed: py-slvs answers 4 / 5 for an inconsistent system too). | Nothing on a device or headset. The Pi 5 server (needs this and S's patched build). S's patch is assumed: not run against unpatched py-slvs. **Open:** (1) the slot's large-turn flip above (part 6). (2) `add_rectangle`'s own axis constraints are made by the shape and not 4a-checked (they measured independent). (3) `_drop_constraints_between_pinned_points` (convert) is left in place; with 4e it is no longer needed. (4) Not done here (P4-II's client items in 'Found by 4a-4c'): Flutter still cancels every candidate of a refused ghost and VR only the refused one; a Fix on several picks still skips an implied pick without saying so. (5) The slot's internal ∥, =, ⟂ and Coincident glyphs show on the Flutter canvas, as the old slot's ∥ and Tangent did. (6) **Double roots read as redundant.** A constraint that holds where the sketch is only as a double root (the Jacobian loses rank there, though it does take a freedom) is answered code 5: a horizontal distance equal to a line's length (it forces the line flat) is refused as 'already defined'. Since converged means code 0 such a pair could not solve anyway, and SolveSpace reports the same; the Tangent at a shared endpoint was the one a tool makes, now reformulated. Others may exist; part 6. (7) Both clients word a solve that is not converged as a conflict whose parts are red; an edited value that only makes the sketch redundant (a double root) can name nothing (found by DIDSA-VR's review, not changed: `sketch_session.gd` and the Flutter equivalent are outside these PRs). |
| 6 Freedom from the solver (P6; branch `claude/loving-allen-kicdgc`, DIDSA-CAD PR #463, merged 10 Dec) | **Decision: the probes are replaced for code 0** and kept as the fallback; the doubt rule is unchanged. Why, from the numbers in the next columns: on every analysis the flags answered, they gave the probes' own DOF and free Points, except one sketch where the probes were wrong; they cost the one solve the analysis already made (with the free test) instead of 6-14 probe systems, 3.5-6.5x less time on the bench's sketches; and the probes' calibrated parts (nudge size, sliding, thresholds) no longer decide the common case. P4-II reports every converged solve at code 0, so the Jacobian alternative was not needed. **Patch `1.0.6+didsa.2`** (`backend/third_party/py-slvs/`, README): (1) `slvs_swig.hpp` copies each parameter's `free` back with its `val`; (2) `System::Solve` gives a parameter removed by substitution its partner's flag (it read "not free"); (3) not in the brief: `SolveBySubstitution` counts the equations it finds already reduced to "a = a" (a Vertical twice, a loop of Coincidents), exposed as `System.Absorbed`: SolveSpace drops such an equation silently, so the system reads code 0 with `Dof` one short and the parameter fixed (the repeated-Vertical case); the solve itself is unchanged; (4) not in the brief: `System::FindFreeParams` asks SolveSpace's free-test question (is the parameter's unit vector in the Jacobian's row space?) of every parameter at once: one Gram-Schmidt of the rows at the solution (two passes), free when `1 - sum Q[i][k]^2` > 1e-10, O(m^2 n). Not upstream's test, which cut each column's rank at an absolute 1e-8 in the sketch's units; this one does not depend on how an equation is scaled. Upstream re-wrote the symbolic Jacobian per parameter: on the polygons the flags then cost more than the probes (5-9 s against about 1 s, under load), and about n^4 on a long chain (the review: 49 s for 400 free Points, now 345 ms beside a plain solve of about 200 ms). The threshold is calibrated against upstream's test on the 785 sketches the suite analyses (9,358 parameters: fixed <= 6.7e-16, free >= 1.6e-7) and the flags are upstream's own on all of them (18,523 parameters with the substituted ones); their free tests took 81 s upstream, 3 s here. Version asserted in `backend/Dockerfile` and `tests/test_py_slvs_state.py`; `build_wheel.sh`, `environment.yml`'s note and the README follow it; DIDSA-VR's setup reads it from the patch. **`freedom.py`:** `analyse_freedom`'s base solve asks for the flags (`findFreeParams`); `_from_solver_flags` answers from `Dof` and the flags (a Point is free when either of its parameters is) unless something was absorbed or a helper parameter reads free (the Point a Point-, Line- or Circle-to-Circle distance or a Point on an Ellipse adds: it moves with the sketch, and `Dof` may then count a freedom no sketch Point shows); then the probes answer as before. `analyse_freedom(solver_flags=False)` and the module's `_SOLVER_FLAGS` (True) are for measuring and comparing the probes; `FreedomResult.answered_by` says which method answered (not part of equality). Docstring: "From the solver". **4a (item 4):** the component cut was not needed. Timing the route found the refused case spent 136 of its 141 ms in py-slvs's "which constraint to remove" search, made because the code-5 "after" is not converged and never read by the check: `check_redundancy` now solves with `solve_sketch(find_failed=False)` (new keyword, default unchanged). **Review** (`/code-review high` on #463, fixes in the commit "Review fixes for #463"): (1) 4a compared a count from the flags with one from the probes ("after" gained a helper Point) and refused a real dimension where the probes read a 0.01 mm feature one high: two counts now come from one method, both the probes' when one side fell back; (2) the free test's n^4 cost: item (4) above, rewritten; (3)-(5) the test helper restores the calibration observer, the flags path no longer emits the probes' "result" event, the side-by-side tool's docstring says which tests it can fail. `/code-review medium` on the fix commit (fixes in the commit "Review fixes for e39e337"): the free test's Gram-Schmidt runs two passes (one loses orthogonality on nearly dependent rows; the flags stay upstream's on all 785 sketches); the docs no longer call it upstream's own test (it is not: no absolute cut), and a test reads a rectangle alike at three scales; an undecided analysis (`answered_by` "unknown") or a lower bound no longer makes 4a re-answer the other side; the observer comment and a test's switch. Pre-existing, not changed: the probes overcount on long chains of ordinary size (25 free Points 10 mm apart: 27 for 26; 50: 54 for 51, found by the review); since part 6 only sketches with a free helper or an absorbed equation reach them. | New `test_sketch_freedom_from_solver.py` (62): the patch at py-slvs's level (flags returned, a substituted parameter takes its partner's, `Absorbed` on a repeated Vertical, flags only when asked); a code-0 sketch answered with one system; the repeated Vertical and a free helper fall back to the probes; nothing free needs no solve; a tiny feature (0.0001-10 mm) counted 3 where the probes read 2 or 4; 4a asks for no failed list; 4a compares counts from one method (the review's sketch, seen refused without the fix); a chain of 200 free Points answered with one system (timing reported); the same rectangle read alike at 0.001x, 1x and 1000x; and the flags' answer equal to the probes' on the reports, the slot, hexagon, 25 rectangles, rows of squares and the random sketches that converge (side by side in-test). `test_sketch_freedom.py`: the probe-mechanics tests (failing probes, the cap, an SVD failure, the 25 rectangles' probe count, the property test against `Dof`) force the probes. New tools, not collected: `tests/freedom_side_by_side.py` (a pytest plugin over every `analyse_freedom` call, and a script over saved files); `bench_freedom_cost.py` gains the flags column and 4a through the route. | **Side by side** (the plugin over the 39 test files that reach the analysis, 378 tests, 787 analyses after the review): 737 the same; 1 different (`test_stage15_constraints.py`'s 0.0001 mm distance: the probes read 2, the flags 3, the truth 3; at 0.01 and 0.1 mm the probes read 4); 44 fallbacks (41 a free helper: the point-, line- and circle-circle distance and ellipse tests; 3 absorbed: the repeated Vertical, a second Horizontal); 5 where the probes are forced into doubt (cap, SVD) and the flags answer exactly. The audit's files: **32 of 32 the same**; every native file in both repos (71 files, 115 sketches with constraints): all the same. **Bench** (this container, x86, quiet, median of 9, final code): slot on the origin: solve 1.6 ms, probes 17.9 ms (9 systems), flags 3.3 ms (1); hexagon across flats: 4.0, 30.5 (6), 8.3 (1); 25 rectangles: 1.5, 32.0 (14), 4.9 (1); all code 0 now (part 6's table had 25 rectangles at code 5, 16 ms and 268 ms). **4a through the route, 25 rectangles:** refused implied Parallel 13-15 ms either way (141 ms before the `find_failed` cut; 445 ms in P4-I's measure); created chance-held Horizontal flags 21 ms, probes 76 ms (540 ms in P4-I's); the same Horizontal unchecked (with `number`) 5 ms. **Whole backend suite** on the final commit (`e63cc33`, after both reviews): `-n 8` **4169 passed, 1 skipped, 0 failed** (4161 + the 8 planetary-gear jobs on their own, as CI runs them); `-n 1` (one process, planetary-gear jobs included) **4169 passed, 1 skipped, 0 failed**. CI on `e63cc33`: all 12 `build-and-test` jobs passed, amd64 and arm64 (core, gears, bevel_pair), so the Docker image builds the patched py-slvs on both. `ruff check` on the new files clean. | The Pi 5 server: its image needs rebuilding with `+didsa.2` (README, "The Pi 5 server"), and nothing was timed there. SolveSpace's absolute rank tolerance (`1e-4`, which still decides code 0 and `Dof`) was not studied beyond the tiny-distance case and the rectangle at three scales. Helper sketches keep the probes' cost and their limits (a smaller helper rule, e.g. pinning the sketch Points and asking whether the helpers move, was not tried). The Docker image was built only by CI, not here (no daemon). Nothing on a device or headset. |

**The API as built (for parts 2 and 3).** On every converged solve with `freedom` true (the default, so older clients get it): `dof` is the exact
count with the structural pins only (origin, external references, Fixed points; never the request's anchors), `dof_is_lower_bound` false, and
`free_point_ids` every Point that can still move (pinned Points never in it). `dof_is_lower_bound` true means the count is not exact (probe cap, or
the analysis could not decide); `dof` is then at least 1 and every Point that might move is in `free_point_ids`. `"freedom": false` returns
`free_point_ids: null` (keep the last answer) and py-slvs's raw `dof`, with the request's anchors pinned if the solve kept them;
`dof_is_lower_bound` is then false only when that count is exact (code 0, converged, no anchor kept). A solve that did not converge returns every
unpinned Point in `free_point_ids`, py-slvs's raw `dof` and `dof_is_lower_bound` true.

**Where this differs from the plan, and why** (all measured; details in `freedom.py`):
- **The count always comes from the probes**, never from `System.Dof`, even at `result_code` 0. SolveSpace solves "param = param" equations by
  substitution before its rank test and absorbs a repeated one there without a redundancy flag: the same Vertical twice on a Line (the API accepts it)
  gives `result_code` 0 and `Dof` 2 for a Line that has 3 (`test_a_repeated_vertical_is_counted_right_where_py_slvs_is_not`). The probes run anyway
  for the free Points, so this costs nothing. Part 4a's refusal will see such a repeat as redundant (DOF unchanged).
- **The nudge is bounded: 1e-3 x size, kept within 0.02-0.05 mm.** py-slvs's noise is absolute (2-4e-4 mm whatever the sketch's scale), and
  curvature bends a displacement by about nudge / radius: under the plain 1e-3 x size a radius-5 feature in a 1,000 mm sketch read a false second DOF.
- **Probes that slide are dropped.** On redundant systems about 45% of probes slide far along the solution set instead of projecting (up to 70 x the
  nudge); a displacement longer than its nudge is not a projection and is not used.
- **Points split into independent components**, each with its own rank, sharing the probes (25 rectangles: ~15 solves, not 75).
- **A probe py-slvs fails on is skipped, not fatal**, and "solved" is exactly the main solve's rule, now one function both use
  (`solver.solve_is_accepted`: code 0, or the residual check, the Slot or the Ellipse override, with the measured dimensions holding; since P4-II code 0 only), on finite
  positions. py-slvs's answers vary with what the process solved before: a slot the residual check accepts gave code 1 at
  its own solution only after other tests had run in the same process, and the circle report comes back as a lower bound after one particular
  failed solve in the same process (found, below). A component that never settles is reported as a lower bound with all its Points free, so
  doubt still never shows green. Only a base solve that does not solve gives "unknown".
- **Thresholds:** singular value 0.1 (the plan started from 0.2) and point share 0.05, on a 4-probe stability rule. Observed over 673 components of
  the sketch tests: boundary singular values noise <= 0.064, signal >= 0.445; a component with no freedom <= 0.016 against >= 0.65 with some; point
  shares <= 3e-8 against >= 0.246.

**Found, not fixed: py-slvs keeps state between solves (pre-existing, `main` too).** (Fixed since by S: see its row.) After one failed solve (code 1) of one particular sketch,
every later solve of the circle report's circle from a nudge fails (code 1, not converged) for the rest of the process: the main solve as well as
the probes, so a drag of that circle would fail on a server that had solved such a sketch. Reproduced on `main` (9f3bb74, every solve
`reportFailed=True`) and on this branch alike, so it is not the cheap solve. The sketch is one of those
`test_sketch_point_merge.py::test_no_absorbed_id_is_left_anywhere_in_sketch_to_dict` builds (73 Points, 81 constraints, the first merge whose
"before" solve flips it); a failed solve in general does not do it (two contradictory distances do not), and leaving out any one of the equal radius,
parallel, equal length, collinear, concentric, point on circle or point-line distance constraints stops it. Nothing tried resets it (`gc`, a
`reportFailed=True` solve, an empty system, a clean solve, the circle at its solution). Only the circle report among the freedom tests is affected;
the analysis then answers doubt (lower bound, every Point free), and `test_circle_report_has_one_dof_the_radius_and_its_centre_is_fixed`
asserts exact in a clean process and doubt in a poisoned one (it failed in two full-suite runs before that, both when it ran after the merge test
on the same worker). Needs its own session: find the libslvs global that survives (the C++ side of the py-slvs fork), or isolate solves.

**For part 4:** (Re-measured by S: this was py-slvs's state between solves; with the patched build the row moves from a nudge and reads exact.) With a height dimension on every square of a row of squares (they restate each other through the shared edges), py-slvs solves
the row where it is (code 5) but answers code 1 from any nudge (1e-6 mm included), and so does the main solve: a drag there fails too. The analysis
can get no probe to solve, so it reports doubt (a lower bound, every Point free) for a sketch that is fully defined. 4a's refusal of redundant
dimensions removes the cause (`test_a_redundant_row_of_squares_reads_exact_or_doubt_never_a_wrong_count`; without the extra heights the
row reads exact). A Horizontal Angle on a Slot's centreline is not in the Slot override's types, so a slot dimensioned that way does not converge
(the test uses a Horizontal); a Fix on a whole Spline does not converge (its tangents sit between pinned points: 4e).

Part 5 review notes (`/code-review high` on PR #453; fixed in the review commit unless listed here):
- Pre-existing, not done: `convert_body_edge` matches an existing centre only on its stored `(body_id, edge index)` and does not refresh first, so
  converting a rim whose index changed upstream since the last refresh can still stack a second centre and copy on one edge.
- Fixed by the second review (`/code-review medium` on the fix commit): a user Circle or Arc is moved by the refresh only when it is pinned whole, so a Fixed
  line ending on its rim no longer gets bent; a pinned Point shared by two entities, or a free Point shared by two moved centres' guesses, is moved once.
  What remains is a real conflict (a Fixed line on a moving rim): the re-solve fails and only the free Points' rigid guess is written back.
- Found while testing, pre-existing (part 4 territory): Fixing a user Arc keeps its end equal-radius constraint alongside the pins; py-slvs answers
  redundant (code 5), which the backend counts as converged without moving free geometry tied to the arc.
