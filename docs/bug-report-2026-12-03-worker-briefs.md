# Worker briefs: sketch DOF plan (2026-12-03)

Kick-off prompts for the implementation sessions of [`bug-report-2026-12-03-sketch-dof-plan.md`](bug-report-2026-12-03-sketch-dof-plan.md)
(the "plan" below). Paste one brief per session. Each brief is short on purpose: the plan holds the detail, the evidence and the owner's
decisions, and the session must read it.

**Before any session:** done. Branch `ccr-f9d7fc9b-klg9m7` (the plan, this file, the lost-diameter fix, the attached test parts) is
in `main` (DIDSA-CAD #443, #444, 4 Dec). Checked 8 Dec: nothing merged since touches the sketcher, the solver or the DOF code in either
repo, so P1-P5 stand as written; the tree work (contract v6) changed Part O, which the plan and the O0 brief now reflect.

**8 Dec: P1 (#454) and P5 (#453) are merged together with the plan update.** They found pre-existing bugs; the plan's "Found by parts 1 and 5" says where each went.
New session **S** (the solver's own state bug) runs in wave 2 and gates P4-I; P4-I and P4-II carry the other findings.

**9 Dec: S (DIDSA-CAD #457, DIDSA-VR #115) and P2 (#458) are merged.** P3 is done (DIDSA-VR #117 and the doc PR #460, 9 Dec; see its Progress row) and is the last session before P4-I. Since S, the backend runs
py-slvs `1.0.6+didsa.1` (`+didsa.2` since P6: the free flags), built from source with DIDSA-CAD's patch: `tools/setup_test_env.sh backend` builds it (about 20 s; a C/C++
compiler, `patch` and PyPI access, the compiler installed with apt when missing) and replaces PyPI's wheel in an older env, so every
session below gets it from the usual setup line. The owner rebuilds the Pi 5's backend image (`backend/third_party/py-slvs/README.md`).
S also added **part 6** to the plan, a measured spike after P4-II (**P6** below), and an audit of the repo's saved sketches for
redundancy (part 4's "Audit" note, `backend/tests/audit_sketch_redundancy.py`) that P4-I and P4-II re-run.

**9 Dec, later: P4-I is merged** (DIDSA-CAD #461, DIDSA-VR #119): the backend refuses redundant constraints and dimensions (`422 redundant_constraint`). **P4-II is next**; the plan's "Found by 4a-4c: where each issue goes" adds to it (and to P6), and the P4-II and P6 briefs below name what.

**10 Dec: P6 is merged** (DIDSA-CAD #463): freedom is read from py-slvs's own flags for code-0 solves (`1.0.6+didsa.2`), the probes are the fallback. The owner rebuilds the Pi 5's image and runs the on-device checks under part 6's "As built" in the plan. Every session in this file is now done.

| Wave | Session | Repos to attach | Starts when | Model, effort |
|---|---|---|---|---|
| 1 | **P1** Backend freedom analysis | DIDSA-CAD, DIDSA-VR (for the env script) | done (merged with P5 and the plan update in one PR) | Opus, high |
| 1 | **P5** Refresh re-solves | DIDSA-CAD, DIDSA-VR (env script) | done (merged with P1 and the plan update in one PR) | Opus, medium |
| 1 | **O0** Origin design (with the owner) | DIDSA-CAD, DIDSA-VR | done (`docs/origin-scope.md`, `docs/origin-worker-briefs.md`) | Opus, high |
| 2 | **P2** Flutter colours | DIDSA-CAD, DIDSA-VR (env script) | done (#458) | Sonnet, medium |
| 2 | **P3** VR colours | DIDSA-VR, DIDSA-CAD | P1 merged. **Done 9 Dec** (DIDSA-VR #117, DIDSA-CAD #460) | Sonnet, high |
| 2 | **S** Solver state: patch py-slvs, then 5b | DIDSA-CAD, DIDSA-VR (env script) | done (#457, DIDSA-VR #115); the owner rebuilds the Pi 5 | Opus, high |
| 3 | **P4-I** Refuse redundant constraints (4a-4c) | DIDSA-CAD, DIDSA-VR | P3 merged. **Done, merged 9 Dec** (DIDSA-CAD #461, then DIDSA-VR #119) | Opus, high |
| 4 | **P4-II** Independent shape sets, delete the repair stack (4d, 4e, deletion) | DIDSA-CAD, DIDSA-VR | P4-I merged. **Done, merged** (DIDSA-CAD #462, DIDSA-VR #120) | Opus, high |
| 5 | **P6** Freedom from the solver's own rank tests (a measured spike) | DIDSA-CAD, DIDSA-VR (env script) | P4-II merged. **Done, merged** (DIDSA-CAD #463, 10 Dec; the plan's Progress row 6): the probes replaced for code 0; py-slvs `1.0.6+didsa.2`, the owner rebuilds the Pi 5 | Opus, high |

**Why these models.** Opus where the work needs judgement the plan cannot settle in advance: P1 calibrates a numerical method
(thresholds, the probe's failure modes) that every later part trusts; P5 is small but every earlier attempt at this code had a subtle
hole the reviews found; O0 designs a schema across both repos with the owner; P4-I changes behaviour in three codebases at once (the
backend's refusal, two clients' undo and ghost paths); P4-II deletes the solver's safety net and must find every source of redundancy
first. Sonnet where the backend's answer is settled and the client work follows it: P2 and P3 replace counting with a set the backend
sends, against tests the brief names. P3 gets high effort for its extra pieces (an e2e test, deleted fixtures, a second repo's PR).
S is Opus: it builds a patched native library and changes the environment every test and the server run on, then re-measures
part 1's calibration. P6 is Opus for the same reasons: it extends that patch, and it must show a new DOF method gives the probes'
answers everywhere before deciding, from measurements, whether to replace them. Effort is the session's own; the reviews keep the levels in the briefs (`/code-review high`, then `medium`) whatever the model.

P1 and P5 both edit `backend/app/sketch/solver.py` callers lightly; if both are open at once, the second to merge rebases.
O1-O5 get their own briefs from O0's output, not from this file: **O0 is done (8 Dec)**; the scope is `docs/origin-scope.md` and the
briefs `docs/origin-worker-briefs.md`.

Every brief ends with the same **common rules** block; it is repeated in each so a brief can be pasted alone.

---

## P1. Backend: exact DOF and per-point freedom

```
Implement part 1 of docs/bug-report-2026-12-03-sketch-dof-plan.md in DIDSA-CAD (backend only): 1a (solve with reportFailed=False, re-solve
with True only when the result is not converged), 1b (app/sketch/freedom.py: analyse_freedom by tangent-space probing with py-slvs as the
oracle), 1c (SolveResult/SolveResultResponse gain free_point_ids and dof_is_lower_bound; SolveRequest.freedom opt-out; remove
_has_free_motion and the provisional floor), and the tests listed under "Tests" in part 1.

Read first: the plan's sections "The DOF problem", "The strategy", part 1, and the owner decision on file compatibility. The prototype
numbers in the plan are your acceptance targets: the three files in backend/tests/data/bug_report_2026_12_03/ give probe DOF 1 (circle),
3 (slot), and 3 / 0 for the two sketches of Sketch_circle_lost_diameter.didsa; the rectangle with one line distance gives DOF 1 with only
the two corners on the free side free. Calibrate the thresholds and write the observed singular-value gap into freedom.py's docstring.
Keep the convergence overrides in _solve_sketch_once (part 4 deletes them). The API change must be additive: clients that ignore the new
fields keep working.

Setup: from DIDSA-VR's root, tools/setup_test_env.sh backend, then source /opt/tools/env.sh ($CAD_PY is the backend python).

Common rules:
- Branch from DIDSA-CAD main. Read the plan's "How to run each session" and follow it.
- Run the whole backend suite (cd backend && $CAD_PY -m pytest -q -n 8 tests) before the PR; report the counts.
- Open a PR. Review it with /code-review high, giving an explicit target (repo path, PR number or base and commits, "do not review the
  other repo"; see the plan). Check each finding's file is in your diff. Apply fixes in one commit, then /code-review medium on that commit.
- Add a Progress row for this part at the end of the plan: what landed, tests added, what ran, what did not.
- Say what you could not verify. Never claim device or headset behaviour.
```

## P5. Backend: a reference refresh re-solves the sketch

```
Implement part 5 of docs/bug-report-2026-12-03-sketch-dof-plan.md in DIDSA-CAD (backend only): after refresh_external_references moves
anything, re-solve a scratch copy of the sketch with the references pinned and write it back only if it converged. Move only the centre
and the converted copy in _follow_circle_centre and let the solve carry everything tied to them (the review findings about shared rim
points and user arcs on a converted centre). Add the tests part 5 lists. Refuse a re-attach to an edge another centre Point already
tracks (422). The owner accepted that a trimmed copy stops following (part 5): only check that a refresh with a copy_circle_id naming no
Circle is harmless. Do not move the refresh out of the features listing (noted as out of scope).

Read first: the plan's "Already fixed" section (item 4, copy_circle_id) and part 5. Start from
backend/tests/test_circle_centre_reference.py; the attached part's test there must keep passing.

Setup: from DIDSA-VR's root, tools/setup_test_env.sh backend, then source /opt/tools/env.sh ($CAD_PY is the backend python).

Common rules:
- Branch from DIDSA-CAD main. Read the plan's "How to run each session" and follow it.
- Run the whole backend suite (cd backend && $CAD_PY -m pytest -q -n 8 tests) before the PR; report the counts.
- Open a PR. Review it with /code-review high, giving an explicit target (repo path, PR number or base and commits, "do not review the
  other repo"; see the plan). Check each finding's file is in your diff. Apply fixes in one commit, then /code-review medium on that commit.
- Add a Progress row for this part at the end of the plan: what landed, tests added, what ran, what did not.
- Say what you could not verify. Never claim device or headset behaviour.
```

## P2. Flutter: colour from the backend

**Done (9 Dec, #458).** Kept for the record.

```
Implement part 2 of docs/bug-report-2026-12-03-sketch-dof-plan.md in DIDSA-CAD's Flutter client (client/): parse free_point_ids and
dof_is_lower_bound; an entity is green only when the last solve converged and none of its defining points is free (unknown points count
as free); the padlock is hasGeometry && converged && dof == 0 && !dofIsLowerBound; delete the counting half of
client/lib/sketch/dof_analysis.dart and every use of it in sketch_canvas.dart and the drag gating; the throttled mid-drag solve
(SketchController._solveDuringDrag) sends freedom: false and keeps the last colours.

Read first: the plan's "The DOF problem" and part 2, and part 1's Progress row (what the backend now returns). Write tests for the three
reported cases (rectangle with one line distance: only the left edge green; the circle file; the slot file) through a fake API returning
the backend's sets, and keep the on-device case in part 2 (arc centre on the origin must not drag).

Setup: from DIDSA-VR's root, tools/setup_test_env.sh flutter (and backend if you run anything against a live backend), then
source /opt/tools/env.sh.

Common rules:
- Branch from DIDSA-CAD main (after P1 merged). Read the plan's "How to run each session" and follow it.
- Run flutter analyze and the whole client suite (flutter test) before the PR; report the counts and the GPU skips.
- Open a PR. Review it with /code-review high, giving an explicit target (repo path, PR number or base and commits, "do not review the
  other repo"; see the plan). Check each finding's file is in your diff. Apply fixes in one commit, then /code-review medium on that commit.
- Add a Progress row for this part at the end of the plan: what landed, tests added, what ran, what did not.
- Say what you could not verify (how the colours read on a device). Never claim device or headset behaviour.
```

## P3. VR: colour from the backend

**Done 9 Dec (DIDSA-VR #117, DIDSA-CAD #460).** Three points differ from the brief below (see the plan's Progress row): VR has no mid-drag backend solve (its projector runs locally and only the drop sends `solve-and-refresh`), so nothing there sends `freedom: false` or "keeps the last colours" mid-drag, and the drop always asks for the set; the deck's `Colours: Structure / Exact` switch went with the count; and the padlock needs the same solve to carry the set as `dof` (an older backend's 0 is not trusted). The fake backend is `tests/helpers/fake_cad.gd`, not `tests/fake_cad.gd`.

```
Implement part 3 of DIDSA-CAD's docs/bug-report-2026-12-03-sketch-dof-plan.md in DIDSA-VR: sketch_session.gd stores free_point_ids from
each solve; sketch_rigidity.gd's entity_state and point_drag.gd's gating read the set instead of counting; the mid-drag solve sends
freedom: false; tests/fake_cad.gd returns the field. Delete tests/sketch_rigidity_vectors.gd and tests/fixtures/sketch_rigidity_vectors.json
with their entries; add the live-backend e2e test part 3 describes. Then a small DIDSA-CAD PR deleting docs/sketch-rigidity-spec.md and
docs/sketch-rigidity-vectors.json and fixing the docs that link to them.

Read first: DIDSA-VR's CLAUDE.md (test registration rules, DIDSA_NO_LANDING, secrets_file_path in tests that load main.tscn), the plan's
"The DOF problem" and part 3, part 1's Progress row (the API as built) and part 2's (the Flutter rules VR should match: an unlisted point
is free, the padlock, drag gates read the set, the mid-drag solve keeps the last colours; the two docs P3 deletes carry P2's banner).

Setup: from DIDSA-VR's root, tools/setup_test_env.sh (Godot, render, backend; the backend env now builds DIDSA-CAD's patched py-slvs,
which needs a compiler and PyPI), then source /opt/tools/env.sh. For the e2e test, run a local backend from DIDSA-CAD main with
tools/start_backend.sh.

Common rules:
- Branch from each repo's main (after P1 merged). Read the plan's "How to run each session" and follow it.
- Run GODOT=... tests/ci.sh, and tests/ci_e2e.sh (or at least the new e2e test) against the local backend; report the counts.
- Open a PR per repo. Review each with /code-review high, giving an explicit target (repo path, PR number or base and commits, "do not
  review the other repo"; see the plan). Check each finding's file is in your diff. Apply fixes in one commit, then /code-review medium on
  that commit.
- Add a Progress row for this part at the end of the plan (DIDSA-CAD) and update DIDSA-VR docs/status.md and docs/backend-api-notes.md.
- Say what you could not verify. Never write "works on the headset".
```

## S. Backend: make py-slvs deterministic (and 5b)

**Done (9 Dec, DIDSA-CAD #457, DIDSA-VR #115).** Kept for the record. The owner's step left: rebuild the Pi 5's backend image.

```
Implement section S of DIDSA-CAD's docs/bug-report-2026-12-03-sketch-dof-plan.md, then 5b. py-slvs keeps one static System for the
process, and its SolveLinearSystem leaves X[i] (SYS.mat.Z) unchanged for a singular row, so a redundant system's Newton step uses a value
an earlier, unrelated solve left behind. Section S has the cause (file and function in py-slvs 1.0.6's sdist), the one-process
experiment that confirmed it, and the build steps.

First check whether a newer py-slvs or SolveSpace libslvs already fixes it. Otherwise patch it (zero X on entry; X[i] = 0 for a skipped
row), build py-slvs from the patched source, keep the patch in the repo, and pin the build wherever the backend's environment is made
(requirements, DIDSA-VR tools/setup_test_env.sh, CI). Write down what the owner must run on the Pi 5 server; do not assume access to it.
Only if a build is impossible, the zero-residual priming solve in section S, as a stopgap, and say so.

Tests: one process, deterministic: the poisoning sketch from test_sketch_point_merge.py, then the circle report from a nudge, which must
converge; make test_circle_report_has_one_dof_the_radius_and_its_centre_is_fixed assert the exact count with no poisoned branch. Re-run
part 1's calibration (sliding-probe rate, singular-value and point-share gaps, the row of squares) and record before and after in
freedom.py's docstring and the Progress table. Then 5b (part 5): convert_body_edge decides existing references against the current
bodies before matching, with its test.

Read first: the plan's "Found by parts 1 and 5", section S, part 1's Progress row ("Found, not fixed"), and backend/app/sketch/freedom.py.

Setup: from DIDSA-VR's root, tools/setup_test_env.sh backend, then source /opt/tools/env.sh ($CAD_PY is the backend python). A build
needs a compiler, CMake and SWIG; if any is missing and cannot be installed, say so.

Common rules:
- Branch from DIDSA-CAD main (after P1 and P5 merged); DIDSA-VR too if tools/setup_test_env.sh changes. Read the plan's "How to run each
  session" and follow it.
- Run the whole backend suite twice (-n 8 and -n 1) before the PR; report the counts.
- Open a PR per repo that changes. Review each with /code-review high, giving an explicit target (repo path, PR number or base and
  commits, "do not review the other repo"; see the plan). Check each finding's file is in your diff. Apply fixes in one commit, then
  /code-review medium on that commit.
- Add a Progress row for S and 5b at the end of the plan. Say what you could not verify (the Pi 5 install above all). Never claim device
  or headset behaviour.
```

## P4-I. Refuse redundant constraints (4a, 4b, 4c)

```
Implement 4a, 4b and 4c of DIDSA-CAD's docs/bug-report-2026-12-03-sketch-dof-plan.md, in the backend and both clients: the backend
refuses a new constraint or dimension that does not lower the DOF of a converged sketch (422 redundant_constraint, kind dimension or
relation; the owner decided both are refused, none is turned into a reference dimension); Flutter and VR show the two messages, cancel a
ghost dimension cleanly, and VR's take-back does not treat the 422 as a conflict; the line tool's inferred relations are dropped
silently when refused; the line-to-line distance's companion Parallel is created only when not refused.

Read first: the plan's "The strategy", part 4 (4a-4c and its "Audit" note), and the Progress rows of parts 1-3 and S. Use part 1's
analyse_freedom for the DOF before and after (since S, py-slvs no longer carries state between solves, so the answers are deterministic).
Re-run backend/tests/audit_sketch_redundancy.py before and after: the user-made redundancies it lists (the mitred frame's angles, the
circle report's Horizontal) are what 4a refuses. Tests: the rectangle repro ends with result_code 0 and no Parallel; drawing the circle-plus-line case leaves no
Horizontal; a redundant dimension and a redundant relation each give the 422; a conflicting one still takes the old path; refuse only on
an exact answer (a lower bound creates the constraint as today); the row of squares' redundant height is refused and the row reads exact.

Setup: from DIDSA-VR's root, tools/setup_test_env.sh, then source /opt/tools/env.sh.

Common rules:
- Branch from each repo's main (after P1-P3 and S merged). Read the plan's "How to run each session" and follow it.
- Run the whole backend suite, flutter analyze + flutter test, and VR tests/ci.sh plus the e2e tests that create constraints, against a
  local backend from your DIDSA-CAD branch; report the counts.
- Open a PR per repo (DIDSA-CAD first; VR's CI e2e needs it merged). Review each with /code-review high, giving an explicit target (repo
  path, PR number or base and commits, "do not review the other repo"; see the plan). Check each finding's file is in your diff. Apply
  fixes in one commit, then /code-review medium on that commit.
- Add a Progress row at the end of the plan. Say what you could not verify. Never claim device or headset behaviour.
```

## P4-II. Independent shape sets, pinned constraints, delete the repair stack (4d, 4e, deletion)

```
Implement 4d, 4e and the repair-stack deletion of DIDSA-CAD's docs/bug-report-2026-12-03-sketch-dof-plan.md: every shape tool (slot,
polygon, ellipse, ellipse arc, rectangle variants, pattern and mirror instances; circle cardinal points are already independent) emits an
independent constraint set, so a freshly made shape solves with result_code 0; constraints whose every point is pinned leave the solver
and are checked as residuals (a violated one is a conflict); then delete _residual_verified_convergence, the Slot and Ellipse overrides,
_REDUNDANCY_SAFE_CONSTRAINT_TYPES and _RESIDUAL_CHECKABLE_CONSTRAINT_TYPES, so converged means result_code 0.

Read first: the plan's "Is it the free solver?" and part 4 (4d, 4e, the deletion step), the owner decision on file compatibility (regenerate
the repos' .didsa files with a throwaway script; no migration code), and the Progress rows so far. Before deleting, run the whole backend
suite with an assertion that no override fires, and fix whatever still makes redundancy. Check both clients for shape code that creates
constraints itself. The plan's "Found by parts 1 and 5" adds three cases, a test each: a Horizontal Angle on a Slot's centreline (4d), a
Fixed user Arc's equal-radius constraint next to its pins (4e), and a Fix on a whole Spline (4e). The plan's "Found by 4a-4c" adds:
4a's two unanswerable cases and a drag test (the deletion step's "4a with the deletion": decide 4a's rule for a code 4 / 5 "after", a
test each), and two client decisions made the same in Flutter and VR (a refused ghost's other candidates; saying a skipped implied pick).
If the owner finds 4a's check slow on the line tool, cut it to the touched component (part 6's item 4). Re-run
backend/tests/audit_sketch_redundancy.py on the regenerated files: nothing should be redundant (part 4's "Audit" note: the slot report
and the lost-diameter sketch read code 5 with nothing named, most likely the Slot's own set). Part 6 (P6) starts from your result, so say
in the Progress row whether every converged solve is now result_code 0.

Setup: from DIDSA-VR's root, tools/setup_test_env.sh, then source /opt/tools/env.sh.

Common rules:
- Branch from each repo's main (after P4-I merged). Read the plan's "How to run each session" and follow it.
- Run the whole backend suite, flutter analyze + flutter test, VR tests/ci.sh and tests/ci_e2e.sh against a local backend from your
  branch; regenerated files must load in all three. Report the counts.
- Open a PR per repo that changes. Review each with /code-review high, giving an explicit target (repo path, PR number or base and commits,
  "do not review the other repo"; see the plan). Check each finding's file is in your diff. Apply fixes in one commit, then
  /code-review medium on that commit.
- Add a Progress row at the end of the plan. Say what you could not verify. Never claim device or headset behaviour.
```

## P6. Freedom from the solver's own rank tests (a measured spike)

```
Run part 6 of DIDSA-CAD's docs/bug-report-2026-12-03-sketch-dof-plan.md: now that part 4 has made converged solves result_code 0, find out
whether SolveSpace's own DOF count and free-parameter test can replace the freedom analysis's probe solves. Extend the py-slvs patch in
backend/third_party/py-slvs/ (return each parameter's free flag from py_slvs/src/swig/slvs_swig.hpp's solve; give a parameter removed by
substitution its partner's flag in System::Solve), turn the flags into a DOF and a free-Point set for code-0 solves, and run that side by
side with analyse_freedom: the same DOF and free Points on every freedom test and on the files backend/tests/audit_sketch_redundancy.py
reads. Time both with backend/tests/bench_freedom_cost.py (add the new column), and time 4a's check through the route (part 6's
item 4: a refused implied Parallel and a created chance-held Horizontal on 25 rectangles). Then decide from the numbers: replace the probes for
code 0 (keeping them as the fallback for anything else, the doubt rule unchanged) or keep them, and record why; if they stay, cut 4a's
cost as item 4 says, unless P4-II already did. If P4-II reports that some
converged solves are still not code 0, try part 6's alternative instead (export the Jacobian, rank and null space with numpy).

Read first: part 6, part 4's "Audit" note and P4-II's Progress row, S's Progress row and backend/third_party/py-slvs/README.md, and
backend/app/sketch/freedom.py's docstring (why the probes; the repeated-Vertical case, test_a_repeated_vertical_is_counted_right_where_py_slvs_is_not).

Setup: from DIDSA-VR's root, tools/setup_test_env.sh backend, then source /opt/tools/env.sh ($CAD_PY is the backend python). After each
patch change, rebuild with backend/third_party/py-slvs/build_wheel.sh "$CAD_PY" <dir> and pip install --no-deps --force-reinstall the wheel.

Common rules:
- Branch from DIDSA-CAD main (after P4-II merged). Read the plan's "How to run each session" and follow it.
- Bump the patch's local version (1.0.6+didsa.2) and the two places that assert it (backend/Dockerfile, backend/tests/test_py_slvs_state.py);
  DIDSA-VR's setup script reads it from the patch. CI builds amd64 and arm64; check both legs.
- Run the whole backend suite twice (-n 8 and -n 1) before the PR; report the counts.
- Open a PR. Review it with /code-review high, giving an explicit target (repo path, PR number or base and commits, "do not review
  DIDSA-VR"; see the plan). Check each finding's file is in your diff. Apply fixes in one commit, then /code-review medium on that commit.
- Add a Progress row for part 6 at the end of the plan: the numbers and the decision. Say what you could not verify (the Pi 5 rebuild is
  the owner's, and its timings). Never claim device or headset behaviour.
```

## O0. Origin: design session with the owner

```
Run O0 of DIDSA-CAD's docs/bug-report-2026-12-03-sketch-dof-plan.md (Part O): a design session, no implementation. Output:
docs/origin-scope.md in DIDSA-CAD, plus kick-off briefs for O1-O5 in the format of docs/bug-report-2026-12-03-worker-briefs.md.

Read first: Part O of the plan (its "What exists" includes the tree's Origin folder, already under every part row since contract v6),
docs/assembly-tree/spec.md sections 7 and 13 and docs/assembly-tree-overhaul-scope.md section 15 (answer 2: the owner's Origin decision),
the owner decision on file compatibility (replace the scattered references, no migration),
docs/view-override-edit-alone-sketch-origin-plan.md (the sketch placement origin already built), and DIDSA-VR's
scripts/design_table/sketch_math.gd (VR builds sketch frames itself).

Ask the owner (one question at a time, each with a recommendation): first component auto-mated to the origin; sketch axis lines infinite
or clipped; whether the corner triad stays; confirm O2's recommendation that the sketch's pinned origin becomes the projected part
origin; and whether mate pickers may pick another part's Origin items (tree contract v6 locks them in pickers; O4 needs them). Then:
list every consumer to change in both repos (grep fixed_plane, hidden_reference_planes, fixed_axis, FixedAxis, axis_ref, PointRef,
MateEntityRef, origin_folder, originFolder, default_plane, default_planes_hidden; ai_plan.py and the AI eval fixtures; the tree's
spec, vector tools and vectors), write the exact schema (PointRef.fixed_point "origin", AxisRef, the origin visibility field, the tree
contract's new Origin rows and version), the O2 frame change and its VR impact, the native-format change and the files to regenerate, and split O1-O5 into
sessions with dependencies.

Common rules:
- Branch from DIDSA-CAD main. Open a PR with the two documents; review with /code-review medium, giving an explicit target (repo path, PR
  number; "do not review DIDSA-VR"). Check every code pointer you write against the code; say which you could not check.
```
