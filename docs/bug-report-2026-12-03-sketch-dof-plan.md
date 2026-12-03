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

`backend/app/document/create_plane.py`, `_follow_circle_centre`: only a Circle whose radius Point is locked takes the edge's new radius.
`convert_body_edge` pins the converted copy's whole rim with a `FixedConstraint`. A lock alone is not enough (a user can Fix their own
circle), so the circle's radius must also still equal the radius stored in the reference's signature when it was captured. Any other
Circle on the same centre is the user's own: it moves with the centre and keeps its size. Tests in
`tests/test_circle_centre_reference.py`: `test_a_users_circle_drawn_on_a_converted_centre_keeps_its_own_dimensioned_radius` (before
the fix one features listing turned r 1.5 into 5.0; the converted copy still follows a resized hole) and
`test_a_users_fixed_circle_on_a_converted_centre_keeps_its_size_too` (before: 2.0 became 7.0).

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
  from `docs/sketch-rigidity-spec.md`) colour each entity with a **Gruebler-style count**: per cluster of connected points, raw DOF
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
   sets, and turn an over-defining dimension into a reference dimension (the backend already has `reference_dimensions.py`). Then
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

### 1. Backend: exact DOF and per-point freedom (DIDSA-CAD)

**1a. Cheap solve first, diagnostics only when needed.** In `_solve_sketch_once`, solve with `reportFailed=False`. Only when the final
`converged` (after every override) is `False`, rebuild the system from `start_positions` and solve again with `reportFailed=True`, and
take `system.Failed` from that one. This preserves behaviour: `solver_reported_failed_constraint_ids` is only ever read when not
converged. Check that the written-back positions on the non-converged path are the same as today (same Newton, same start).
Test: the 25-rectangle sketch (`tools/` script in the prototype: 25 rectangles, H/V, one LineDistance + companion Parallel each) solves
in well under 100 ms; every existing solver test passes unchanged.

**1b. `analyse_freedom(sketch) -> FreedomResult(dof: int, dof_is_lower_bound: bool, free_point_ids: frozenset[str])`** in a new
`app/sketch/freedom.py`, as above. Rules:
- Pinned points: the origin, `external_references`, every `FixedConstraint` point. **Not** drag anchors: freedom is a property of the
  sketch, not of the current drag.
- Provisional constraints are excluded (same as the solve: `_solver_constraints`). A provisional radius that nothing else fixes is
  therefore free, and one that an Equal Radius fixes is not. This replaces the provisional floor.
- Count: `system.Dof` when the main solve's `result_code == 0`; otherwise the adaptive probe, capped (64 probes). At the cap, report the
  rank found with `dof_is_lower_bound = True`.
- Free points: two probes always (or the adaptive probes' rows when they ran).
- A probe that does not converge (result not 0/4/5) makes the result unknown: fall back to today's values and report every point free.
  Never report green on doubt.
- Calibrate the two thresholds (singular value, per-point displacement) on the fixtures below, and write the observed gap into the
  docstring. Start from: nudge 1e-3 x the sketch's bounding size (min 1 mm), per-point tolerance 0.05 (the `_has_free_motion` value),
  singular value threshold 0.2 on unit nudges.
- A floating rigid shape (no tie to the origin) has its translation and rotation free, so its points come back free. That matches the
  product decision recorded in `dof_analysis.dart` (green needs grounding) without any special case.

**1c. API.** `SolveResult` / `SolveResultResponse` gain `free_point_ids: list[str]` and `dof_is_lower_bound: bool`; `dof` becomes the
exact count. Compute it on every solve the client acts on (`solveAndRefresh`, create/patch/delete constraint, Resolve), but **not** on
the drag-move hot path (solves with anchors). The client keeps the last answer during a drag and gets a fresh one on drag end. Remove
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
- Retire `docs/sketch-rigidity-spec.md` and `docs/sketch-rigidity-vectors.json` in DIDSA-CAD (mark superseded, point to `freedom.py`)
  and VR's `tests/sketch_rigidity_vectors.gd` with them. Update VR `docs/backend-api-notes.md` and `docs/status.md`.
- E2E: one live-backend test drawing the rectangle with one distance and checking only the left edge is "fully" (add to
  `tests/e2e_ci_list.txt`).

### 4. Stop making redundant constraints (backend + both clients)

Each item: after it, the sketch the tool makes solves with `result_code == 0`. Assert that in the tests.

- **4a. Redundancy check on create.** In the backend's constraint-create path: solve before and after; if both converge and the DOF did
  not drop, the new constraint is redundant. A **dimension** is then made a reference (driven) dimension, and the response says so
  (`made_reference: true`; client toast "Already defined: added as a reference dimension"). A **relation** (Horizontal, Parallel, ...)
  is not added (`422 {"type": "redundant_constraint"}`; client toast "Already implied"). A conflicting one keeps today's take-back flow.
  Owner decision (recommend yes): refuse redundant relations rather than keep them quietly.
- **4b. Line tool inference** (client `SketchController`, VR `sketch_session.gd`): inferred relations go through 4a and a refused one is
  dropped silently (no toast for inference). This fixes report 2's cause.
- **4c. Line-to-line distance** (`confirmGhostValue`'s `lineDistance` branch, VR equivalent): create the companion Parallel only when the
  lines are not already parallel by constraint (a refused Parallel via 4a). This fixes report 1's cause.
- **4d. Shape tools emit independent sets.** Audit each with the probe and `result_code`: slot (3 redundant today; it needs 7
  independent equations for 12 parameters and DOF 5), polygon (documented redundant chain), circle cardinal points (independent today,
  keep), ellipse and ellipse arc (the fixed-ellipse redundancy), rectangle variants, pattern and mirror instances. No old files to keep:
  regenerate the repo's `.didsa` files (owner decision above) so they hold the new, independent sets.
- After 4, **delete** the repair stack in `_solve_sketch_once` (`_residual_verified_convergence`, the Slot and Ellipse overrides, the
  provisional floor if part 1 has not already, `_has_free_motion`) and `_REDUNDANCY_SAFE_CONSTRAINT_TYPES` /
  `_RESIDUAL_CHECKABLE_CONSTRAINT_TYPES`. Rule from then on: a converged solve is `result_code == 0`; a redundant result is a bug in
  whatever made the constraint. Before deleting, run the whole backend suite with an assertion that no override fires, to find any tool
  that still makes redundancy.

### 5. Lost-diameter follow-ups (backend)

- `refresh_external_references` moves reference points (and converted copies) but never solves. Geometry tied to them by constraints
  stays where it was until the next edit, and the profile is built from those stale points. Re-solve a scratch copy after a refresh that
  moved anything, and write it back only if it converged (external references stay pinned). (With no compatibility owed, the attached test file is simply re-saved once.)
- Consider whether a GET (`_sketch_reference_state` in the features listing) should mutate sketches at all, or whether refreshing belongs
  in rebuild. Out of scope for the bug, but it is why exiting the sketch changed the model.

## Part O. The origin: strategy

### What exists

- **Sketcher:** every sketch has one origin Point, pinned by the solver, drawn as a small indigo square, snappable, usable in
  constraints. On a face or offset plane that point is the sketch's **placement** origin (`SketchFeature.origin`,
  `docs/view-override-edit-alone-sketch-origin-plan.md`), not the part origin. The part origin is not shown and not referable there.
  There are no sketch axes.
- **3D (Flutter):** the three default planes (`viewport3d/reference_planes.dart`) are drawn, hit-tested, hideable
  (`Part.hidden_reference_planes`), and referable as `PlaneRef.fixed_plane`. There is a corner triad and a view cube for orientation, but
  **no origin point and no axes as selectable objects**.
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

- **O1. Backend model.** Stable ids for the origin set: point `origin`, axes `x`/`y`/`z`, planes `XY`/`XZ`/`YZ` (the existing ids). Add
  `PointRef.origin: bool` (or `fixed_point: "origin"`); an axis reference usable everywhere (`AxisRef`: `fixed_axis` | `edge_ref` |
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
- **O3. Flutter 3D.** An "Origin" row at the top of the feature tree (point, 3 axes, 3 planes; per-item eye; replaces the planes-only
  visibility: `Part.hidden_reference_planes` becomes `hidden_origin_items`, no migration); draw the origin and axes at world zero at a screen-constant size; hit-testing and
  every picker (sketch plane, revolve axis, pattern axis, mirror plane, plane creation, measure, mates) accept them.
- **O4. Assemblies.** The root part's Origin is the assembly origin. "Mate to origin" (coincident origin-origin plus the three planes,
  or one "fix at origin" action) for the first component; each occurrence's own origin is pickable for mates.
- **O5. VR parity.** Draw and pick the origin set in VR (design table and assembly tools); a VR plan from O1's API.

Owner decisions for part O: whether a newly placed first component is mated to the origin automatically; axis line extent in sketches;
whether the existing corner triad stays.

## Verification notes

- Measured here: the backend solver and prototype on the attached parts and synthetic sketches (numbers above). The fix in item 4: both
  new tests fail before and pass after; the whole backend suite passed (3985 passed, 1 skipped) with the first form of the fix (lock
  only), and the reference / convert / sketch / circle tests (566 passed) with the final form, which only narrows which circles follow.
- Not run: the Flutter client and VR client (no code changed there yet). Nothing was tried on a device or the headset.
