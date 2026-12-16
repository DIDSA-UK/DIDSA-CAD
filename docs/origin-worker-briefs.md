# Worker briefs: the origin (Part O, O1-O5)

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
| 6 | **O6** (recommended, not scheduled) VR follow-ups: the gaps found after O5b, plus one small backend change | DIDSA-VR, DIDSA-CAD | O5b merged; after the owner has tried O5b on the headset | Sonnet, high |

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
once is cheaper than twice. Items 1 to 4 are VR; item 5 is the one small backend change. Take them in order and stop when the owner's report says
the rest is not wanted.

```
Implement O6 of DIDSA-CAD's docs/origin-scope.md in DIDSA-VR and DIDSA-CAD (section 14, "Gaps found after O5b"; section 10, "Handed over by O5b").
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
   Give a pattern copy's own Origin a 3D hover. Read API_FEATURES origin.mates and hide Mate to origin when it is false.
4. Small fixes (VR). Refuse a manual mate of a grounded component to the assembly's own Origin up front, with Mate to origin's wording; an in-world
   dimension for Measure to the assembly's Origin if a hit spot can be chosen (else leave it on the tablet and say so). A render test that draws the
   Origin in 3D and the sketch's axis lines (Xvfb + Mesa), so the look is at least looked at in a picture. Time the per-frame hit test over a large
   assembly (benchmark in spikes/, numbers in the PR, not a pass/fail).
5. Backend (DIDSA-CAD). PATCH /move-body-features: use payload.model_fields_set for rotation_axis (an explicit null clears it) and rotation_angle_degrees,
   as the mates routes do; test: set a turn, patch null, the row answers no axis and a zero angle; omitted still keeps. Then VR's move_body_tool.gd
   patch_body sends the null again (or keep the 0 angle: both are right). Check Flutter's Move Body edit and Circular Pattern Edit read the new
   reference kinds back; report, do not fix, anything that is not.

Common rules: as the other briefs. Branch from DIDSA-VR main and DIDSA-CAD main; ci.sh, ci_render.sh and ci_e2e.sh against a local backend with the
counts reported; a PR per repo; /code-review high with an explicit target, fixes in one commit, then /code-review medium on that commit; a Progress row in
docs/origin-scope.md; DIDSA-VR docs/status.md and docs/backend-api-notes.md. Say what you could not verify. Never write "works on the headset".
```
