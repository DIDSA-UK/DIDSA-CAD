# Worker briefs: the origin (Part O, O1-O7)

> **After O5a (16 Dec):** `tools/origin_regen/` and the transition fields named below were removed by the O5a cleanup (DIDSA-CAD #470). A branch that still carries version 1 files recovers the script with `git show b2a01e5:tools/origin_regen/regen.py`. This file is the briefs as they were written.

Kick-off prompts for the implementation sessions of [`origin-scope.md`](origin-scope.md) (the "scope" below), Part O of
[`bug-report-2026-12-03-sketch-dof-plan.md`](bug-report-2026-12-03-sketch-dof-plan.md) (the "plan"). Paste one brief per session. Each brief
is short on purpose: the scope holds the schema, the owner's decisions (D1-D6, 8 Dec 2026), the consumer lists and the file list, and the
session must read it.

| Wave | Session | Repos to attach | Starts when | Model, effort |
|---|---|---|---|---|
| 1 | **O1** Backend: origin references, `AxisRef`, visibility, format v2, files | DIDSA-CAD, DIDSA-VR | now (coordinate the files with P4-II) | Opus, high |
| 2 | **O2** Sketch: projected origin and axis lines (backend + Flutter sketcher) | DIDSA-CAD, DIDSA-VR (env script, files) | O1 merged | Opus, high |
| 2 | **O3a** Flutter 3D origin, tree contract v7, pickers, Measure, triad | DIDSA-CAD, DIDSA-VR (env script) | O1 merged, no tree chunk open | Opus, high |
| 2 | **O3b** AI plan: axes and the origin in plans | DIDSA-CAD, DIDSA-VR (env script) | O1 merged | Sonnet, medium |
| 3 | **O4** Assemblies: origins in mates, Mate to origin | DIDSA-CAD, DIDSA-VR (env script) | O3a merged | Opus, high |
| 4 | **O5a** VR: contract v7, sketch axis lines, new wire; DIDSA-CAD transition cleanup (**done 16 Dec: DIDSA-VR #123, DIDSA-CAD #470, merged**) | DIDSA-VR, DIDSA-CAD | O2, O3a, O3b merged | Sonnet, high |
| 5 | **O5b** VR: origin in 3D, picks, mates, Mate to origin (**done 16 Dec: DIDSA-VR #125, DIDSA-CAD #472, merged**) | DIDSA-VR, DIDSA-CAD | O4, O5a merged | Sonnet, high |
| 6 | **O6** (recommended, not scheduled) VR follow-ups: the gaps found after O5b (its backend change and two VR items moved to O7) | DIDSA-VR | O5b merged; after the owner has tried O5b on the headset | Sonnet, high |
| 6 | **O7** Origin follow-ups: a converter for the owner's version-1 files, the roadmap, and the cheap fixes (backend, Flutter, VR) (**done 16 Dec: DIDSA-CAD #474, DIDSA-VR #126, merged**) | DIDSA-CAD, DIDSA-VR | now (independent of O6) | Sonnet, high |

**Why these models.** Opus where the session designs against code the scope cannot settle line by line: O1 changes a schema across about
30 backend files and regenerates every native file in two repos; O2 changes the solver's pinned set and the refresh, and must keep part 1's
calibration; O3a is a contract change plus 3D drawing and picking in `part_screen.dart`; O4 has to measure what the assembly solver makes of Mate
to origin. Sonnet where the backend's answer is settled and the client follows it: O3b, O5a, O5b (high for their size and the second repo).
Effort is the session's own; the reviews keep their levels (`/code-review high`, then `medium`) whatever the model.

**Order with the DOF plan.** O1 and P4-II both regenerate the repos' native files: the second to merge reruns its script on the other's
outputs. O2 touches `solver.py` and `freedom.py` lightly: if S, P4-I or P4-II is open at once, the second to merge rebases and reruns
`tests/test_sketch_freedom.py`.

Every brief ends with the same **common rules** block; it is repeated so a brief can be pasted alone.

---

## O1. Backend: origin references, AxisRef, visibility, format v2

```
Implement O1 of DIDSA-CAD's docs/origin-scope.md (sections 4, 11.1 rows marked O1, and 12): PointRef.fixed_point "origin"; AxisRef
(fixed_axis | edge_ref | face_ref | sketch_line_ref) replacing PatternDirectionRef and PatternAxisRef everywhere they are used (pattern
directions and axis, Surface and Move Face direction, Move Body rotation axis) and the Sketch-Line-only Revolve / Revolve surface axis_ref (now
`axis`); MateEntityRef.axis_ref; one resolver module (app/document/origin_refs.py) and one validator each for axes and points; the graph's
_axis_dependency; Part.hidden_origin_items replacing hidden_reference_planes; API_FEATURES "origin.references". The HTTP API stays additive
(scope 4.2: Revolve keeps accepting and returning axis_ref, visibility keeps the plane fields, until O5a's cleanup). SCHEMA_VERSION 2 and every
native file in both repos regenerated with a script committed under tools/origin_regen/ (scope 12: the file list, the inline documents, Flutter's composer literal,
DIDSA-VR main.gd _SNAPSHOT_SCHEMA_VERSION, generate.py's native_document, step_assembly.build_native_payload's default). Helix keeps its
PlaneRef; Measure and mates' UI are not this session's.

Read first: the scope's sections 1-4, 11.1, 12 and 15, and the plan's owner decision on file compatibility. Tests: tests/test_origin_refs.py
(new: each consumer with a fixed axis, an edge, a face, a sketch line where it applies; the origin PointRef in three-point planes, a sketch
origin and a mate; each error type kept; the native round trip of every changed field; the visibility PATCH with origin_item_ids and with the
old plane fields; Revolve create given axis, given the old axis_ref, given both or neither (422); Revolve update given neither keeps the axis;
a Revolve about an axis not in the sketch plane refused with axis_not_in_sketch_plane (scope 4.3); a plan mate with the origin point_ref
through test_ai_plan_validate.py (scope 9)); update the tests scope 11.1 names. A revolve about the Z
axis with no sketch line must build. Check every regenerated file loads in the backend, Flutter and VR test suites.

Setup: from DIDSA-VR's root, tools/setup_test_env.sh with no argument (every piece: the regenerated files are checked in all three
suites), then
source /opt/tools/env.sh ($CAD_PY is the backend python).

Common rules:
- Branch from each repo's main. Read the plan's "How to run each session" and follow it.
- Run the whole backend suite (cd backend && $CAD_PY -m pytest -q -n 8 tests), flutter analyze + flutter test, and VR tests/ci.sh; report the
  counts.
- Open a PR per repo (DIDSA-CAD first). Review each with /code-review high, giving an explicit target (repo path, PR number or base and
  commits, "do not review the other repo"; see the plan). Check each finding's file is in your diff. Apply fixes in one commit, then
  /code-review medium on that commit.
- Add a row to the Progress table at the end of docs/origin-scope.md (add the table if it is not there): what landed, tests added, what ran,
  what did not. Update the plan's Part O readiness row.
- Say what you could not verify, including that the owner's own files and the Pi server need the new version together. Never claim device or
  headset behaviour.
```

## O2. Sketch: the projected part origin and the axis lines

```
Implement O2 of DIDSA-CAD's docs/origin-scope.md (section 5 and the O2 rows of 11): every sketch's pinned origin Point sits at the part origin
projected onto the sketch plane (owner D4; the frame, SketchFeature.origin and Pick origin are unchanged); every world axis parallel to the
plane (D6) is a locked construction Line from the origin Point to a pinned tip (Sketch.world_axis_lines, SketchResponse.world_axis_lines,
native key world_axis_lines, no version bump); the refresh places them first and part 5's re-solve carries what is tied to them; an axis that
stops being parallel goes, or is reported lost when used; every place of scope 5.3 treats origin geometry as it treats the origin. Flutter's
sketcher (scope 5.4): axis lines drawn infinite (D2), dashed, in the axis colours, hit along their whole length, snapped onto; tips never shown,
picked, snapped or numbered; API_FEATURES "origin.sketch_axes". The origin step runs on every sketch, not only those with external references
(scope 2 and 5.1: the refresh is gated today); backend trim / extend / split treat an axis Line as infinite. Rerun tools/origin_regen/ with
the refresh (import, list features, export), keeping the committed files' shapes as scope 12 says, and list the files it changed.

Read first: the scope's sections 1, 2 and 5, part 5's Progress row in the plan (the refresh re-solve) and part 1's (freedom.py's pinned set and
calibration). Tests: tests/test_sketch_part_origin.py (new): a sketch on XY (origin at (0, 0), X and Y lines), on XZ and YZ, on an offset plane
and a box's top face (the lines projected), a tilted plane (none or one), a face sketch with its frame at the corner (the origin where the part
origin projects); a line drawn Coincident to the origin stays on the part origin after Pick origin, flip and rotate while free geometry moves with
the frame; Point on Line / Collinear / Symmetric about an axis line; delete, move, trim of origin geometry refused; numbering, merge and prune
leave them alone; a redefined plane that loses an axis (unused: gone; used: lost reference); test_sketch_freedom.py passes unchanged with its
calibration. Flutter: the controller and canvas tests for drawing, hit-testing and refusing the tips; a fake API returning world_axis_lines.

Setup: from DIDSA-VR's root, tools/setup_test_env.sh backend and tools/setup_test_env.sh flutter (one piece
per run), then source /opt/tools/env.sh.

Common rules:
- Branch from DIDSA-CAD main (after O1 merged). Read the plan's "How to run each session" and follow it.
- Run the whole backend suite, flutter analyze + flutter test; report the counts and the GPU skips. Run DIDSA-VR tests/ci.sh against the
  regenerated files.
- Open a PR (and one in DIDSA-VR if its files change). Review each with /code-review high, giving an explicit target (repo path, PR number or
  base and commits, "do not review the other repo"; see the plan). Check each finding's file is in your diff. Apply fixes in one commit, then
  /code-review medium on that commit.
- Add a Progress row in docs/origin-scope.md. Say what you could not verify (how the lines read on a device). Never claim device or headset
  behaviour.
```

## O3a. Flutter: the origin in 3D, tree contract version 7, pickers, Measure

```
Implement O3a of DIDSA-CAD's docs/origin-scope.md (sections 6 and 7, the O3a rows of 11): tree contract version 7 (spec sections 7, 8, 9, 11,
12, 13: the Origin folder holds the origin point, the three axes and the three planes, keys K#point:origin and K#axis:x/y/z, the input
origin_items_hidden, the picker rule of owner decision D5 written into section 13); reference.py, generate.py (VERSION 7, new cases,
--changed listed in spec 9), test_reference.py, vectors.json, the rollup vectors; Flutter adopts v7 in the same PR. Flutter 3D: the point and
axes drawn at world zero at a screen-constant size, hidden per item (Part.hidden_origin_items, Show / Hide Origin), selectable
(SelectionEntityKind originPoint / originAxis) and accepted by every feature picker scope 7 lists (Revolve sends `axis`); AxisRefDto replacing
the two pattern DTOs; the triad (D3: anchorTriadAtOrigin deleted, no triad while a tool panel is open); Measure's origin_item in the backend
(measure.py, analytic for axes and planes) and the client; API_FEATURES "origin.measure". Mate pickers are O4's.

Read first: the scope's sections 1, 2, 6, 7 and 11.2-11.3, docs/assembly-tree/spec.md sections 7-13 and the tree overhaul scope's section 15
(how E1 ran a contract change). Check no tree chunk is open (the plan's "Sequencing with the tree work"); take the next free contract version.
Tests: the reference tests, the vectors CI and test_assembly_tree.py; Flutter's vector runner on v7; part_screen_test: a revolve about the Z
axis picked in 3D and from the tree sends axis {fixed_axis: z}; a three-point plane through the origin; hiding the Y axis from its row; a
feature picker locks another part's Origin rows; the triad is not painted under a tool panel; Measure point-to-plane and axis-to-axis against
the backend's numbers.

Setup: from DIDSA-VR's root, tools/setup_test_env.sh backend and tools/setup_test_env.sh flutter (one piece
per run), then source /opt/tools/env.sh.

Common rules:
- Branch from DIDSA-CAD main (after O1 merged). Read the plan's "How to run each session" and follow it.
- Run the reference tests, the whole backend suite, flutter analyze + flutter test; report the counts and the GPU skips.
- Open a PR. Review it with /code-review high, giving an explicit target (repo path, PR number or base and commits, "do not review the other
  repo"; see the plan). Check each finding's file is in your diff. Apply fixes in one commit, then /code-review medium on that commit.
- Add a Progress row in docs/origin-scope.md. Say what you could not verify (what is drawn: the viewport skips without a GPU). Never claim
  device or headset behaviour.
```

## O3b. AI plan: axes and the origin in plans

**Done: DIDSA-CAD #468, merged 15 Dec 2026** (Progress row and "Built in O3b" in the scope). The brief below is kept as it was handed out.

```
Implement O3b of DIDSA-CAD's docs/origin-scope.md (section 9): one AxisStep (fixed_axis | sketch_line_ref) for Revolve's axis (replacing
RevolveStep.axis_ref), Pattern's directions and axis (replacing PatternDirectionStep and PatternAxisStep: a circular pattern about Z becomes
possible) and Move Body's rotation axis; MateEntityRefStep's point_ref may be the origin and gains axis_ref (fixed_axis only); create-plane
points may be the origin. Backend validator (ai_plan.py, ai_plan_schemas.py) and Flutter (ai_plan.dart, ai_plan_translator.dart,
ai_plan_summary.dart, the prompt in ai_scoping_prompt.dart, the backend gate in ai_plan_features.dart) in one PR, with docs/ai-modelling/03,
04, 07, 09 and 12. No old plans (owner): version stays 1, the old revolve axis_ref is refused, no alias. Keep the hand-off lean (scope 9): do
not teach origin mates in any prompt; the axis text replaces today's lines and the prompt does not grow (report its length before and after,
in-app and external, each mode).

Read first: the scope's sections 1, 4 and 9, and docs/ai-modelling/03-structured-plan-schema.md. Tests: test_ai_plan_validate.py (each new
shape, both refusals of exactly-one, the old revolve axis_ref refused, a revolve about Z of an XY sketch refused), test_validation_uses_body_cache.py, the translator tests (a plan revolving about Z, a circular pattern
about Z, a mate of a component's origin to the assembly's), ai_scoping_prompt_test.dart. The AI eval fixtures need nothing beyond O1's files
(checked: no plan uses these fields).

Setup: from DIDSA-VR's root, tools/setup_test_env.sh backend and tools/setup_test_env.sh flutter (one piece
per run), then source /opt/tools/env.sh.

Common rules:
- Branch from DIDSA-CAD main (after O1 merged). Read the plan's "How to run each session" and follow it.
- Run the whole backend suite, flutter analyze + flutter test; report the counts.
- Open a PR. Review it with /code-review high, giving an explicit target (repo path, PR number or base and commits, "do not review the other
  repo"; see the plan). Check each finding's file is in your diff. Apply fixes in one commit, then /code-review medium on that commit.
- Add a Progress row in docs/origin-scope.md. Say what you could not verify (no live model was run unless you say so). Never claim device
  behaviour.
```

## O4. Assemblies: origins in mates, Mate to origin

```
Implement O4 of DIDSA-CAD's docs/origin-scope.md (section 8, the O4 rows of 11): the root part's Origin is the assembly origin; each
occurrence's Origin (point, axes, planes) is pickable by the mate pickers in the tree (owner D5: the mate pickers set the picker flag O3a
added, takesOtherPartsOrigin; Measure already takes any part's Origin rows since O3a) and in 3D (the Origin of the component in hand drawn at
its placement while a mate picker is open, with O3a's origin_items.dart and its transform argument); MateEntityRefDto already has axisRef (O3b added it: fill it, do not add it again); mates take
point_ref {fixed_point}, axis_ref {fixed_axis} and plane_ref {fixed_plane} on any occurrence and on the root (""); mate_suggest's AXIS kind;
Width's sides may be origin planes; a Mate to origin action on a component that is not grounded (D1: the first component stays grounded, no
auto-mate).

Read first: the scope's sections 1, 2, 4.3 and 8, "Built in O3a ... handed over" at the end of section 7, O3a's Progress row, and section 15
(the solver measurement only this session can make). Also fix the two bugs section 14 hands to O4, each with a test: O2's (a Point merge can
absorb a Sketch Point a Mate names) and O3a's (Mirror's plane, Pattern's direction and axis, Move Body's and Move Face's 3D picks take another
occurrence's face or edge; refuse it as Revolve does). The backend already accepts
a mate whose side is the root's own content (scope 8); first measure Mate to origin's recommended form (three coincident origin-plane
mates) and record what the solver answers (DOF, converged, conflicts) before building it; fall back as section 8 says if it does not settle.
Tests: backend (a coincident origin-origin mate places a part; an axis_ref concentric with a hole's face; Mate to origin gives DOF 0 and survives
a reopen; a grounded component refuses it); part_screen_test (another part's Origin rows pickable in New Mate, locked in Extrude's sketch
picker (Measure's are tested since O3a); the in-hand component's Origin picked in 3D sends its occurrence id; Mate to origin makes the mates).

Setup: from DIDSA-VR's root, tools/setup_test_env.sh backend and tools/setup_test_env.sh flutter (one piece
per run), then source /opt/tools/env.sh.

Common rules:
- Branch from DIDSA-CAD main (after O3a merged). Read the plan's "How to run each session" and follow it.
- Run the whole backend suite, flutter analyze + flutter test; report the counts and the GPU skips.
- Open a PR. Review it with /code-review high, giving an explicit target (repo path, PR number or base and commits, "do not review the other
  repo"; see the plan). Check each finding's file is in your diff. Apply fixes in one commit, then /code-review medium on that commit.
- Add a Progress row in docs/origin-scope.md. Say what you could not verify. Never claim device or headset behaviour.
```

## O5a. VR: contract v7, sketch axis lines, the new wire; then the transition cleanup

**Done 16 Dec (DIDSA-VR #123, DIDSA-CAD #470, both merged; the brief below is as it was given).** What O5b inherits is in `origin-scope.md` section 10, "Handed over by O5a to O5b", and the O5a row of its Progress table. The 12 red e2e tests are green, the transition fields and `tools/origin_regen/` are gone.

```
Implement O5a of DIDSA-CAD's docs/origin-scope.md in DIDSA-VR (section 10 "O5a", section 5.4's VR impact, the O5a rows of 11.4): copy
vectors.json v7 to tests/fixtures/assembly_tree_vectors.json and adopt it in occurrence_tree_model.gd, occurrence_tree_view.gd, build_tree.gd
(origin_items_hidden from VR's "Origin, axes" and "Ref. planes" switches) and table_tree_window.gd; the sketch's axis lines (sketch_session.gd
keeps world_axis_lines and treats tips as the origin; sketch_view.gd draws the lines across the sheet window in the axis colours, the (0, 0)
cross a grey frame mark; snap_resolver.gd snaps onto the lines, never to a tip); Revolve sends `axis`; fake_cad.gd returns the new fields.
Then a small DIDSA-CAD PR removing the transition fields of scope 4.2 (and tools/origin_regen/) once a grep of both clients shows nothing sends
or reads them; Revolve's axis_ref only, never Helix's (scope 10), and never the permanent MateEntityRef.axis_ref (backend, the plan's MateEntityRefStep.axis_ref, Flutter's AiMateEntityRefStep.axisRef and MateEntityRefDto.axisRef: see "Built in O3b" in scope 9). Flutter still writes and reads some of them (section 7's handover lists
them: setVisibility's reference_planes, the hidden_reference_planes fallback, FeatureDto's Revolve axis_ref): remove those in the same PR.

Read first: DIDSA-VR's CLAUDE.md (test registration, DIDSA_NO_LANDING, secrets_file_path), the scope's sections 1, 5.4 (with "Handed over by
O2 to O5a"), 6, 7's closing "Built in O3a ... handed over" (tree v7 as built, and the Flutter transition reads and writes the cleanup removes),
10 and 11.4, and the Progress rows of O1-O3b. O2 left 12 of VR's e2e tests red (they count or index a sketch's lines and read
an axis Line; the scope lists them): make them green by keeping the axis geometry apart, not by loosening the tests' checks. A user Line drawn
on an axis wins a pick tie over it, as in Flutter. Tests: tests/occurrence_tree_model.gd on v7 (version 7, the per-kind counts), the tree tests that count Origin rows
(tree_c8, tree_x11, design_table_build_tree, design_table_visibility_tree), a new sketch test (lines drawn, a tip never picked, a drag of an
axis line refused), the frame tests unchanged (sketch_origin, design_table_sketch_origin, design_table_sketch_frame: check none assumed the
origin at (0, 0) on a face sketch); a live-backend e2e test: a sketch on a box's top face whose origin Point lands on the projected part origin
and whose X / Y lines come back (tests/e2e_ci_list.txt).

Setup: from DIDSA-VR's root, tools/setup_test_env.sh (Godot, render, backend), then source /opt/tools/env.sh. For the e2e test, run a local
backend from DIDSA-CAD main with tools/start_backend.sh.

Common rules:
- Branch from each repo's main (after O2, O3a, O3b merged). Read the plan's "How to run each session" and follow it.
- Run GODOT=... tests/ci.sh, tests/ci_render.sh and tests/ci_e2e.sh against the local backend; for the cleanup PR the whole backend suite and
  flutter test. Report the counts.
- Open a PR per repo. Review each with /code-review high, giving an explicit target (repo path, PR number or base and commits, "do not review
  the other repo"; see the plan). Check each finding's file is in your diff. Apply fixes in one commit, then /code-review medium on that commit.
- Add a Progress row in DIDSA-CAD docs/origin-scope.md; update DIDSA-VR docs/status.md and docs/backend-api-notes.md.
- Say what you could not verify. Never write "works on the headset".
```

## O5b. VR: the origin in 3D, picks, mates, Mate to origin

**Done 16 Dec (DIDSA-VR #125, DIDSA-CAD #472, both merged, VR first; the brief below is as it was given).** What O6 inherits is in `origin-scope.md` section 10, "Handed over by O5b", and the O5b row of its Progress table; the gaps are in section 14, "Gaps found after O5b". VR: 7280 headless, 134 render, 73 e2e tests (1146 lines), no failures; nothing was run on a headset. Two things the brief did not say: Mate to origin ended up in the World tree's bar only (the other bars have no room), and `PATCH /move-body-features` reads a null as "keep", so a turn is cleared with an angle of 0.

```
Implement O5b of DIDSA-CAD's docs/origin-scope.md in DIDSA-VR (section 10 "O5b"): origin_axes.gd's point and axes become pickable (hit-tested
by hand as plane_markers.gd does its planes); a pick feeds the revolve axis, the pattern direction and axis, Move Face / Move Body and the mates
tool; mates_tool.gd builds point_ref {fixed_point}, axis_ref {fixed_axis}, plane_ref {fixed_plane} on any occurrence and on the root; the World
tree's Origin rows are pickable while the mates tool picks (owner D5); measure_tool.gd sends origin_item for an origin pick; Mate to origin in
VR's component menu, in the form O4 built (D1: the first component stays grounded).

Read first: DIDSA-VR's CLAUDE.md, the scope's sections 1, 8 and 10, section 7's closing "Built in O3a ... handed over" (Measure as built: what
origin_item answers against a picked sub-shape, angle_degrees; a feature takes only its own part's axis), and O3a's, O4's and O5a's Progress
rows. Tests: headless picks of the point and
each axis (ray to item), a revolve about Z from a picked axis, a mate of an occurrence's origin to the root's through the fake backend, the
tree rows pickable only under the mates tool; a live-backend e2e test of Mate to origin (DOF 0) in tests/e2e_ci_list.txt.

Also in O5b (left open by O1's review and O5a; each needs a test):
- A dimension to an axis Line in the sketch (point-to-axis distance first; angle to an axis if the backend takes it, check before building):
  `sketch_session.gd` `_ghosts_for` returns none for an axis Line today. The backend allows distances and angles against an axis Line (scope 5.3);
  Flutter does it. Draw it against the infinite line, never the tip.
- Features made elsewhere with the new reference kinds (O1's review): `pattern_tool.gd` reads only `sketch_line_ref`, so Edit on a Circular Pattern
  about a fixed, edge or face axis opens with no axis; a rectangular pattern's edge or face direction is not loaded; a Move Face along an edge
  or a face axis is summarised "along a line"; a mate reference that is an `axis_ref` is neither highlighted nor listed as skipped (`mates_tool.gd`).
- Not O5b's, by design: the Z axis in a sketch (it is the sheet's normal, so there is no line; in 3D it is an Origin item and is picked there).

Setup: from DIDSA-VR's root, tools/setup_test_env.sh (Godot, render, backend), then source /opt/tools/env.sh. For the e2e test, run a local
backend from DIDSA-CAD main with tools/start_backend.sh.

Common rules:
- Branch from DIDSA-VR main (after O4 and O5a merged). Read the plan's "How to run each session" and follow it.
- Run GODOT=... tests/ci.sh, tests/ci_render.sh and tests/ci_e2e.sh against the local backend; report the counts.
- Open a PR. Review it with /code-review high, giving an explicit target (repo path, PR number or base and commits, "do not review the other
  repo"; see the plan). Check each finding's file is in your diff. Apply fixes in one commit, then /code-review medium on that commit.
- Add a Progress row in DIDSA-CAD docs/origin-scope.md (a small docs PR); update DIDSA-VR docs/status.md and docs/backend-api-notes.md.
- Say what you could not verify (picking feel, reach). Never write "works on the headset".
```

## O6. VR follow-ups: the gaps found after O5b (recommended, not scheduled)

Start when the owner has tried O5b on the headset: the reach, the flicker and the look of the lit axes decide some of the items below, and tuning them
once is cheaper than twice. Items 1 to 4 are VR. **Moved to O7 and done there (16 Dec, DIDSA-CAD #474, DIDSA-VR #126):** the backend's Move Body null (old item 5), reading `origin.mates` (item 3) and refusing a
manual mate of a grounded component to the assembly's Origin (item 4). Take them in order and stop when the owner's report says
the rest is not wanted.

```
Implement O6 of DIDSA-CAD's docs/origin-scope.md in DIDSA-VR (section 14, "Gaps found after O5b"; section 10, "Handed over by O5b").
Read first: DIDSA-VR's CLAUDE.md, section 10's "Handed over by O5b", the O5b row of the Progress table, DIDSA-VR docs/status.md's O5b entry, and the
owner's headset notes if there are any (ask for them; if none, say so and tune nothing by guess).

1. Origin planes in 3D (VR). Draw and hit-test the three planes of the assembly's Origin and of the component under the laser while the Mates tool
   or Measure picks (world_origin.gd, origin_pick.gd; plane_markers.gd is the model for the squares). A pick is plane_ref {fixed_plane} with the
   occurrence's id ("" for the root), as the tree rows already send. Test: ray to plane item, the pick through the fake backend, the plane lit
   when a stored mate names it. Decide with the owner what a plane's reach is (a flat square is easy to hit; keep it behind a nearer face).
2. Mate to origin's reach (VR). A tablet-side or overflow way to reach it from the PARTS tab and a room's tree, and from the tool wheel; say in words
   why a nested component and a pattern copy are refused. Keep the render tests' bar-width checks green (they are what caught the extra label).
3. The in-world Origin's visibility (VR). Ask the owner whether the "Origin, axes" and "Ref. planes" switches should hide the pickable items in 3D
   (D5 lets a picker reach any part's Origin, so the default is: the switches do not hide what a picker is looking for, and the status line says so).
   Give a pattern copy's own Origin a 3D hover.
4. Small fixes (VR). An in-world dimension for Measure to the assembly's Origin if a hit spot can be chosen (else leave it on the tablet
   and say so). A render test that draws the
   Origin in 3D and the sketch's axis lines (Xvfb + Mesa), so the look is at least looked at in a picture. Time the per-frame hit test over a large
   assembly (benchmark in spikes/, numbers in the PR, not a pass/fail).

Common rules: as the other briefs. Branch from DIDSA-VR main; ci.sh, ci_render.sh and ci_e2e.sh against a local backend with the
counts reported; a PR; /code-review high with an explicit target, fixes in one commit, then /code-review medium on that commit; a Progress row in
docs/origin-scope.md; DIDSA-VR docs/status.md and docs/backend-api-notes.md. Say what you could not verify. Never write "works on the headset".
```

## O7. Origin follow-ups: the do-now list and the cheap items (after the O1-O5b assessment, 16 Dec)

From the assessment of O1-O5b (all accepted as built). It takes the do-now items (a converter for the owner's own version-1 files, the
roadmap) and the cheap items: one Flutter label, three backend fixes and two VR items moved here from O6. O6 keeps the rest. Independent of
O6: start it now.

```
Implement "O7: origin follow-ups" in DIDSA-CAD and DIDSA-VR. This is the do-now list and the cheap items from the assessment of
O1-O5b (DIDSA-CAD docs/origin-scope.md: the Progress table, section 14 "Gaps found after O5b", section 15). Every item is small. If one turns
out bigger than described (it needs a new route, a new tree-contract version, or more than about a day), stop that item, write it into
docs/roadmap.md with what you found, and go on with the rest.

1. A converter for the owner's own files (do now). Native format 2 refuses version-1 files, and tools/origin_regen/ was deleted in the
   O5a cleanup (DIDSA-CAD #470). Recover it with `git show b2a01e5:tools/origin_regen/regen.py` into tools/origin_convert/convert.py and make
   it a one-off converter for arbitrary files:
   - It takes paths (files or folders: *.didsa, *.DIDSAprt, *.didsa.json) and writes the converted files to --out <folder>. It never
     overwrites in place unless given --in-place, and then keeps a .v1 copy beside each file. It keeps the relative layout, so an assembly's
     relative_path links still work.
   - Both passes, as regen.py does them: the version-1 -> 2 key rewrite, then the O2 pass (import, list features, splice the refreshed
     sketches back) with the keep-the-shape step (scope section 12). --kept lists the sketches where that step was used.
   - A file already at version 2 gets only the O2 pass, and only if it lacks world_axis_lines.
   - It reports each file as converted, unchanged, or failed with the reason. It is not a loader path: the backend still refuses version 1.
   - Tests in backend/tests/test_origin_convert.py. Use version-1 inputs taken from pre-O1 main (commit 8184422), e.g.
     `git show 8184422:backend/tests/data/table_top_frame/Frame_A.didsa`, plus one assembly folder with its parts. Commit them as test data
     under backend/tests/data/origin_convert_v1/. Check: each converted file imports; a converted assembly opens its parts; --in-place keeps
     the .v1 copy; a version-2 file is left alone; a malformed file is reported, not fatal.
   - docs/backend-setup.md gets a section "Upgrading to native format 2 (origin, Dec 2026)". In order: back up the server's store; convert
     its files (find where the project store and the backend keep native files on the Pi and name the folders); update the server; update
     the Flutter build; update the VR APK; open one converted file in each. Also cover VR's cloud mirror folder in Documents and session
     snapshots. Do not run anything against a real server or device.

2. The roadmap (do now). Copy every unbuilt item of scope section 14 into docs/roadmap.md as an "Origin follow-ups" section: the "Not in
   scope" list and what this session leaves of "Gaps found after O5b". Mark the items this session builds as done in section 14 (the three
   moved from O6 are already out of the O6 brief in docs/origin-worker-briefs.md). Section 14 then points at the roadmap. In section 15, strike DIDSA-VR point_drag.gd: it was
   checked after O5a and refuses the axis lines and treats the tips as pinned (point_drag.gd around 64 and 144).

3. Flutter: a sketch with a lost axis line. If a used axis stops being parallel, the backend reports world_axis_lines.<axis> with reason
   axis_not_parallel (backend/app/document/router.py around 1105 and 1160). Check what reaches FeatureDto (lostReferences,
   lostReferencePointIds, hasLostReference). Today lostReferenceReason (client/lib/viewport3d/feature_tree_helpers.dart around 198) counts
   points only, so the row reads "open to re-attach" with nothing to re-attach. Name the axis and the cause instead, e.g. "X axis no longer
   in the sketch plane: remove what uses it". Test it in feature_tree_helpers' tests. Strike section 15's "lost-reference paths" item.

4. Backend: a rack coupler's rack side may be an axis. coupler._is_straight_edge (backend/app/document/coupler.py around 133) takes only
   a subshape_ref edge, so a rack side given MateEntityRef.axis_ref (an Origin axis, through the occurrence's placement) is refused (O1's
   review handed this to O4, which did not pick it up). Accept an axis_ref wherever the rack's line is read, resolving it the way
   assembly_solver._resolve_local_geometry already does. Add a test where a rack travels along a component's Origin X and the pinion turns.
   If the travel direction is read in more than coupler.py, list where; if it is more than a check and one resolution, use the stop rule.

5. Backend: the flaky planetary jobs test. backend/tests/test_planetary_gear_jobs.py failed on timing under `pytest -n 8` in O1, O2 and
   O3a, and passes alone. Find which tests and why (fixed sleeps, wall-clock bounds, a shared process pool). Make them wait on the state
   they check, with a generous upper bound. Do not loosen what they assert, and never skip or mark them. Show it: two full `-n 8` runs
   with no failure in that file.

6. Backend: clearing a Move Body's turn (moved from O6). PATCH /parts/{part_id}/move-body-features/{feature_id} (router.py around 9148)
   reads a null rotation_axis / rotation_angle_degrees as "keep". Use payload.model_fields_set for these two fields, as the mates routes do,
   so an explicit null clears and an omitted field keeps. Test both. Pattern's axis behaves the same: leave it, and note it in the roadmap.
   Then check Flutter's Move Body edit (does it clear a turn?) and Flutter's Circular Pattern edit (does it read back an edge or face axis?).
   Fix either if it is small; otherwise record it in the roadmap.

7. DIDSA-VR: read API_FEATURES origin.mates (moved from O6). Hide the World tree bar's Mate to origin button when the backend does not
   list it, as VR does for other features (scripts/design_table/cad_api.gd around 61-79 reads api_features; mates_tool.gd around 1842-1866
   has Mate to origin). Test it with fake_cad.gd answering without the feature.

8. Refuse a manual mate of a grounded component to the assembly's own Origin up front (moved from O6). In VR today it is stored but not
   solved, and the message ("Float it first, or mate the other part to it") offers a remedy that does not exist for the root. Refuse it
   before sending, in the words Mate to origin uses (origin_pick.gd's mate_to_origin_refusal). Check Flutter's New Mate for the same case
   (a grounded occurrence against occurrence_id "" Origin items) and do the same there if it lets it through. A test in each client that
   changes.

Read first: DIDSA-VR's CLAUDE.md, then in DIDSA-CAD's docs/origin-scope.md sections 8, 12, 14 and 15 and the Progress table, the O6 brief in
docs/origin-worker-briefs.md, and docs/backend-setup.md.

Setup: from DIDSA-VR's root, tools/setup_test_env.sh with no argument (every piece), then source /opt/tools/env.sh.

Common rules:
- Branch from main in each repo you change. One PR per repo. DIDSA-CAD merges first (its changes are additive; VR's do not depend on them).
- Run the whole backend suite, flutter analyze + flutter test, DIDSA-VR tests/ci.sh, and tests/ci_e2e.sh against a local backend from your
  DIDSA-CAD branch. Report the counts. New test files are registered (VR: tests/run_all.sh, tests/README.md, tests/e2e_ci_list.txt for
  live-backend tests).
- Review each PR with /code-review high, giving an explicit target (repo path and PR number; "do not review the other repo"). Check each
  finding's file is in your diff. Apply the fixes in one commit, then run /code-review medium on that commit.
- Add an O7 row to the Progress table in DIDSA-CAD docs/origin-scope.md, and update the plan's Part O row
  (docs/bug-report-2026-12-03-sketch-dof-plan.md).
- Never commit secrets.cfg, export_presets.cfg or anything under models/. Never skip or disable a test.
- Say what you could not verify: nothing on a headset or device, and nothing run against the owner's real files or the Pi server.
```

## AI Modelling test prompts (hand-run by the owner, after O3b)

Not a session: prompts to paste into the AI Modelling screen to see whether a real model uses what O1-O4 added (a revolve about a world axis,
a circular pattern about Z, mates). Run each in-app; optionally run the complex one through "Share with external AI" too and import the zip.
No live model was run by any session, so these are the first check of the shorter prompt.

**1. Simple (part, Multi-body Part mode)**

```
A flanged bush. Bore 20 mm, outside diameter 30 mm, overall length 25 mm, with a flange 45 mm across and 5 mm thick at the bottom.
Its axis is the Z axis and its bottom face sits on the XY plane. Model it as one revolved profile.
```

Check:
- The plan's revolve uses `"axis": {"fixed_axis": "z"}` on a sketch on XZ or YZ, with no construction axis line.
- A refusal with the reason `axis_not_in_sketch_plane` means the model put the profile on XY: note whether it recovered on its own.
- Measure from the Origin's Z axis to the bore face (10 mm) and to the outside face (15 mm).

**2. Medium (part, Multi-body Part mode)**

```
A pipe flange centred on the Z axis, its back face on the XY plane. Disc 150 mm diameter and 18 mm thick, with a raised hub 80 mm diameter
standing 25 mm above the disc's front face. A 60 mm bore goes right through. Eight 18 mm bolt holes through the disc, evenly spaced on a
120 mm pitch circle, the first one on the +X side. 2 mm chamfer on the disc's outer front edge.
```

Check:
- The circular pattern uses `"axis": {"fixed_axis": "z"}` (before O1 this needed a sketch line).
- There are 8 holes, the first on +X.
- Measure from the Origin's Z axis to a hole's cylindrical face: 51 mm (the 60 mm pitch radius minus the 9 mm hole radius).
- The chamfer is on the disc's outer front edge.

**3. Complex (mated assembly, Assembly mode)**

```
A shaft on two pillow blocks, as an assembly of separate parts.
- Base plate: 300 x 100 x 12 mm, four 11 mm holes for the blocks.
- Pillow block (the same part used twice): a 60 x 40 x 50 mm high block with a 25 mm bore along its 40 mm length, centred 35 mm above its
  base, and two 11 mm vertical bolt holes 44 mm apart through its base. The blocks sit on the plate, 200 mm apart centre to centre.
- Shaft: 25 mm diameter, 320 mm long, through both bores, sticking out 40 mm past the right-hand block.
- Pulley: 100 mm diameter, 30 mm wide, 25 mm bore, with a 50 mm hub that stands out 10 mm on one side. It sits on the shaft's right-hand end,
  flush with the shaft's end face.
- Collar: 40 mm diameter, 15 mm wide, 25 mm bore, on the shaft against the left-hand block's outer face.
Mate everything so the plate is fixed, the blocks are held on the plate with their bolt holes over the plate's holes, and the shaft,
pulley and collar can only spin together about the shaft's axis.
```

Check:
- 5 part files and 1 assembly; the pillow block is saved once and placed twice.
- The shaft, pulley and collar are revolves about a world axis or extrudes, with no `axis_not_in_sketch_plane` failures.
- The bores are concentric with the shaft; the pulley is flush with the shaft end.
- The mates report lists `intended_motion` for the spinning group, and nothing else is under-constrained.
- Mate to origin on the base plate: if it is the first (grounded) component it is refused, "Grounded: Float it first" (D1).
- Optionally, the same prompt through "Share with external AI", then Import plan with the zip: the external hand-off builds with the new
  axis shapes.
