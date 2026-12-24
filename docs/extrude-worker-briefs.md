# Extrude: worker briefs

Written 24 Dec 2026. **Method:** `docs/how-we-build.md`. **Scope:** `docs/extrude-scope.md`.

## Progress

**Base commits for the whole-plan review:** DIDSA-CAD `fc0b705`, DIDSA-VR `48753bd`. The plan was checked against both on 24 Dec 2026.

| Session | Work | Model, effort | Why | Repos | Starts when | State |
|---|---|---|---|---|---|---|
| **A** | Backend: open walls, direction, thin Sweep, Revolve's spline fix | Strongest, high | Kernel geometry with known traps; one rule shared by three tools | DIDSA-CAD | Documents merged | Merged, PR #539 |
| **B** | Backend: through all, up to face, curved included | Strongest, high | Kernel geometry, saved files, and a test gate | DIDSA-CAD | A merged | Merged, PR #541 |
| **C** | Flutter: Extrude and Sweep panels, picking, two small fixes | Strongest, high | A new pick inside `part_screen.dart` | DIDSA-CAD | B merged | Merged, PR #546 |
| **D** | AI modelling: thin, draft, through all, direction | Mid-tier, high | The backend's answer is settled; the plan format follows it | DIDSA-CAD | B merged | Merged, PR #544 |
| **E** | VR: the same, and profile picking | Mid-tier, high | The backend's answer is settled | DIDSA-VR (DIDSA-CAD to run the backend) | B merged | Merged, DIDSA-VR PR #137 |
| **F1** | Brief F part 1: fixes from the whole-plan review | Strongest, high | What the server saves, and Cancel in `part_screen.dart` | Both | The review merged | Merged, PR #553 and DIDSA-VR PR #138 |
| **F2** | Brief F part 2: the direction pick on the phone | Strongest, high | A new pick inside `part_screen.dart` | DIDSA-CAD | F1 merged | Merged, PR #555 |
| **G** | VR: an edge as the direction | Mid-tier, high | One more kind of target in a pick that exists | DIDSA-VR | F1 merged | Merged, DIDSA-VR PR #139 |

C, D and E can run side by side. C does not touch `client/lib/ai/`; D does not touch `part_screen.dart` or any panel. Both add to `document_api_client.dart`: **C owns the new parameters; if D merges first, D adds only what it needs, with the
names below, and C keeps them.**

## Facts every worker needs

- The trials are in the scope, section 3. Do not repeat them; the scripts are in `docs/extrude-trials/` if you need to add a case. **A positive offset is on the right of a bent chain and on the left of a straight one.**
- `POST .../extrude-features` does not build anything today: it checks the payload and saves (`create_extrude_feature`). Revolve and Sweep build before saving (`resolve_revolve`, `resolve_sweep`).
- When the Part is rebuilt, `_apply_feature_to_bodies_impl` lets Extrude's errors through, except `invalid_profile_ref`, and that fails the **whole** `/mesh` answer.
- An open chain is "exactly one" or nothing: `detect_open_chain` (`backend/app/sketch/profile.py`). The profile answer's `open_chain` is false whenever a closed profile exists.
- `detect_open_chain` does **not** always walk the way the line was drawn: draw A, then add B at A's **start**, and the walk starts at A's end, so A is walked backwards and its left becomes its right. For Side 1, turn the chain round when its
  earliest-drawn entity is walked end to start. Do that in the new code; Loft and Surface use `detect_open_chain` too and must not change.
- `POST .../splines` stores a row of straight pieces; it becomes smooth, and its points move a little, when the sketch is first solved (`POST .../solve`).
- A thin Extrude of a closed shape **with a hole** gives every line of it a wall, with or without a direction, and is built before it is saved (B, step 9). Without a hole or a direction it is saved without building, as before.
- An Extrude that a rebuild has to leave out says why in `warnings`; `/mesh` still answers. It does not fail the request, so an app must show the warning.
- References to faces and edges are found in any feature by walking its fields (`map_subshape_refs`, `backend/app/document/subshape_identity.py`), and followed or reported lost by `refresh_feature_subshape_refs` there.
- The trial scripts name `/opt/tools/cad-env`, which only DIDSA-VR's setup makes. With only DIDSA-CAD attached: `/opt/sdks/micromamba run -n didsa-backend python <script>.py`.
- The backend environment: `DIDSA-VR/tools/setup_test_env.sh backend`, or the session hook when only DIDSA-CAD is attached.

## Agreed between sessions

All fields are optional. In a PATCH, a field left out keeps its value; for the ones marked (null clears), `null` clears it.

**Extrude** (`ExtrudeFeatureCreate` / `Update` / `Response`, `ExtrudeFeature`, the native file):

| Field | Type, default | Meaning | From |
|---|---|---|---|
| `thickness`, `thickness_direction` | as today | On an open chain: `outward` = Side 1, `inward` = Side 2, `symmetric` = both sides, half each. Side 1 is the **left** of the chain in the sketch's own x and y. The chain's direction is that of its **earliest-drawn** line, start to end (see Facts); an arc always runs counter-clockwise, so its left is toward its centre, however it was drawn. On an open chain `thickness` must be more than 0 (400, as thin Revolve); on a closed profile a negative one means what it means today | A |
| `direction_ref` (null clears) | `AxisRef`, none | Distances run along it. The backend turns it round if it points against the sketch normal | A |
| `end_type` | `"distance"` (default), `"through_all"`, `"up_to_face"` | | B |
| `end_side` | `"positive"` (default), `"negative"`, `"both"` | Which way, along the normal or the direction. `both` only with `through_all`. Ignored for `distance` | B |
| `end_ref` (null clears) | `PlaneRef`, none | The face (flat or curved), fixed plane or Create Plane feature to stop at. Required for `up_to_face`, refused otherwise. In a PATCH, an `end_type` other than `up_to_face` clears a stored one by itself | B |

- `start_distance` still says where it starts, except for `through_all` + `both`, which ignores it. `end_distance` is still sent and kept, so going back to `distance` works, but is not used and not checked against the start.
- The native file writes each new field only when it is not the default. A file without them is unchanged, byte for byte.

**Sweep:** `thickness` (null clears; more than 0) and `thickness_direction`, meaning what they mean for Extrude.

**Profile answer** (`ProfileDetectionResponse`): new `open_chain_ignored: bool = false`, true when there is a closed profile **and** at least one open chain (D4).

**Errors,** all 422 with `detail.type`:

| `type` | When | From |
|---|---|---|
| `thin_extrude_failed`, `thin_sweep_failed`, with `reason` | `too_thick`, `overlaps`, `offset_failed` | A |
| `direction_in_sketch_plane` | The direction is within 1 degree of the sketch plane | A |
| `draft_not_supported`, with `with`: `direction`, `through_all`, `up_to_face` | P3 | A, B |
| `through_all_needs_cut` | Through all on a boss | B |
| `invalid_end`, with `reason` | `missing`, `not_wanted`, `both_sides` (with up to face), `depends_on_this_feature` (the end is made from this Extrude) | B |
| `up_to_face_misses` | The face does not cover the whole profile, or is behind the start | B |
| `reference_not_upstream`, with `field`: `end_ref` or `direction_ref` | A **new or changed** end or direction comes from a feature listed after this Extrude (for a create with `insert_before`: after that place). A stored one still opens, builds and can be edited | F1 |
| `invalid_path_ref`, with `reason`: `depends_on_this_feature` | A Sweep's path is made from that Sweep | F1 |

**Putting old values back:** `restore: bool = false`, in the PATCH of an Extrude and of a Sweep (from F1), for Cancel and Undo. It saves without building, and without the checks a changed sketch or tree can make fail. Checks on the payload itself stay, and a loop is still refused.
A reference that is put back is the one it was (its signature and lost state), not whatever has its number now. It is not stored. An app sends it only when the server lists `extrude.restore`; without it the old values go as a plain PATCH, as before.

**Warnings:** `ExtrudeFeatureResponse.warnings: list[str] = []` (from B), `SweepFeatureResponse.warnings` (from F1), `"<code>: <sentence>"` as Thicken's. A warning here means **the feature is left out of the part**, and the feature list says so on its row.
F1 adds `no_usable_profile`, `no_usable_profile_thin` (the sketch has no shape the feature can use any more) and `draft_multi_profile`, which failed the whole `/mesh` before.

**`api_features`** (`backend/app/main.py`): `extrude.open_wall`, `extrude.direction`, `sweep.thin` (A); `extrude.end_conditions` (B); `extrude.restore` (F1). An app hides what the server does not list.

## Brief A. Backend: walls from open sketches, direction, thin Sweep

**Goal.** One rule for "the cross-section of a thin wall", used by Extrude and Sweep, and by Revolve for the shapes it refuses today. **Not yours:** end conditions (B), any app, the AI plan.

**Read:** the scope, sections 2 and 3; "Facts" and "Agreed" above.

**Where** (`backend/app/`)
- `document/thin_profile.py`: `_offset_wires`, `_straight_offset`, `_closing_wire`, `ring_for_closed_wire`, `ring_for_open_wire`
- `document/shell_ops.py`: `thicken_shell_to_solid`; `document/thicken.py`: `self_intersection_warnings` (how the overlap check is called)
- `document/extrude.py`: `_solid_for_extrude_feature`, `_prism_for_profile`, `_thin_extrude_failed`
- `document/revolve.py`: `_thin_revolve_solid`; `document/sweep.py`: `resolve_sweep_from_bodies`, `_sweep_wire`
- `document/surface.py`: `_resolve_direction`; `document/graph.py`: `build_feature_graph`, `_sweep_dependencies`, `_axis_dependency`
- `document/loft.py`: `wire_for_open_chain`
- `document/router.py`: `create_extrude_feature`, `update_extrude_feature`, `create_sweep_feature` and its update, `_require_revolvable_sketch_feature`, `_validate_draft_payload`, `_validate_axis_ref`, `_feature_response`
- `document/native_format.py`, `document/schemas.py`, `document/models.py`; `sketch/schemas.py`: `ProfileDetectionResponse`

**Build**
1. In `thin_profile.py`, `wall_section_open(wire, thickness, direction, plane, x_axis) -> TopoDS_Face`: the 2D offset for lines and arcs, the thickened short wall's base for a chain with a spline or ellipse arc. If the first method's result fails the checks in step 2, try the other.
   Find Side 1 by **measuring** which side of the chain the result is on, never from the sign.
2. Checks for every section: one valid face; area between 0.5 and 2 times length times thickness, unless a trial shows a good wall outside that; and no overlap (`BRepAlgoAPI_Check` on a short prism of it). Fail with a `reason` from the table.
3. `wall_section_closed`: `ring_for_closed_wire`, and when that fails (lines mixed with splines) the base of a short hollowed prism (`_thin_wall_solid_for_direction`). Find out why the overlap check complains about a smooth closed spline (scope 3.3) before you trust or skip it there.
4. Extrude: thin on, no closed profile, one open chain: prism the section between the two distances. **Closed profiles with no direction keep today's code exactly.**
5. Extrude: `direction_ref`, for solid and thin. Closed thin with a direction uses `wall_section_closed` on the outer wire and on each hole, so holes keep their walls as today. Add the graph dependency.
6. Sweep: thin. Sweep the section's outer wire, and cut the swept inner wire for a tube. Holes in the profile are not given walls, as in Revolve.
7. Revolve: when the 2D ring fails, use the new sections, with the side still chosen against the axis. Every Revolve that works today must give the same volume.
8. Rename `_require_revolvable_sketch_feature` to what it now means and use it for all three. Open chain without thickness is still refused; the message says to turn Thin on.
9. Extrude create and update **build before saving** when the feature is an open wall or has a direction. On a rebuild, the new error types, and a direction whose edge or face is lost, skip that feature with a log line and do not fail `/mesh`. A plain Extrude's errors go through as today.
10. Native file, schemas, `open_chain_ignored`, `api_features`, `docs/status.md`.

**Tests:** `test_extrude_open_wall.py`, `test_extrude_direction.py`, `test_sweep_thin.py`, and additions to `test_revolve_thin.py`.
- Line, L, U, arc, spline, line + spline: each side and both, exact or hand-worked volumes; boss, boss into a body, and cut.
- **Side 1 stays on the same side** when a straight line gets a bend, **at its end and at its start**; on XY, XZ, YZ, a custom plane and a flipped sketch; and for the same line drawn the other way, it is the other side.
- Too thick, overlapping, 15 degree corner, inward spiral: right, or refused with a reason. Never a bad solid.
- Direction: edge, sketch line, axis, one pointing backwards, one in the sketch plane; deleting the source feature; draft refused.
- Sweep: open and closed, along a corner, a bend and a closed path.
- Revolve: open spline, each side; every old test unchanged.
- Files: a round trip, and a file saved before this one gives identical output.
- A dimension edited later that makes a wall impossible: `/mesh` still answers.

**Done when:** the tests pass, the core suite passes, and the three tools give the same wall for the same open sketch.

**Say what you could not verify,** including the time a spline wall takes (measure it here; the Pi is the owner's).

## Brief B. Backend: through all, and up to a face

**Goal.** Extrude can stop at the far side of the bodies it cuts, or at a face or plane, flat or curved. **Not yours:** the apps, Rib, anything in the scope's "Left for later".

**Read:** the scope, sections 2 and 3.2; "Facts" and "Agreed" above. Run `docs/extrude-trials/up_to_face.py` once: it is the method.

**Gate (the owner's decision D2): test before you implement.** Add these to the trial script first, and write the results into the scope's section 3.2:
- the start plane lying **on** the end face, and touching it at an edge
- a body with a half-cylinder groove, stopping at the near and the far half; a hole wall split into two faces
- a fillet face, a face of an imported STEP part, a lofted or swept face, an offset surface
- two profiles up to one face, one covered and one not; a profile with a hole
- an open wall and a slanted direction up to a cylinder

If a **curved** kind gives a bad solid and no simple check catches it, leave that kind out: refuse it with `up_to_face_misses`, list it in the scope, and tell the owner. If cylinders or hole walls fail, stop and ask.

**Where** (`backend/app/document/`): `extrude.py` (`_solid_for_extrude_feature`, `_prism_for_profile`, `resolve_feature_tool_shape`, `_apply_feature_to_bodies_impl`, `resolve_subshape_from_bodies`), `split.py` (`_bbox_corners_and_diagonal`, `plane_block`),
`create_plane.py` (how a `PlaneRef` is resolved; it refuses a curved face, so `end_ref`'s face needs its own way in), `graph.py` (`_plane_ref_dependency`), `router.py` (as in A), `subshape_identity.py` (`map_subshape_refs`, `refresh_feature_subshape_refs`), `native_format.py`, `schemas.py`, `models.py`.

**Build**
1. New module `extrude_end.py`: `far_distance(...)` (from the bodies' box, along the normal or direction, with a margin) and `trim_to_face(...)`.
2. Through all: the length is worked out again on every rebuild, from the target bodies as they are at that point in the tree. One way, or both ways.
3. Up to: the trial's method. First the face itself, then the extended surface, then refuse. Trim each profile separately.
4. A target that meets nothing, or a face behind the start: `up_to_face_misses`.
5. Solid, thin, open wall and direction all go through the same two functions.
6. Validation, build before saving, and the rebuild rule, as A did them. When the end face is later lost or no longer covers the profile, that feature is skipped, carries a warning, and `/mesh` still answers.
7. The end face counts as a reference: deleting its feature cascades, and it is followed or flagged as lost like every other face reference.
8. Native file, `api_features`, `docs/status.md`.
9. Small fix from A: a thin Extrude of a closed shape **with a hole** and no direction is saved and then fails the whole `/mesh`. Build that case from `closed_wall_section` along the normal, as `_closed_wall_prisms` does with a direction. Closed shapes
   without a hole keep today's code. Update the line about it in "Facts".

A's building blocks to reuse: `_extrude_direction`, `_prism_of_section`, `_one_or_compound`, `resolve_extrude` and the `own_failure` list in `extrude.py`; `_validate_extrude_shape` in `router.py`. The kernel's 2D offset must only be called through
`offset_process.py`, because it can crash the server.

**Tests:** `test_extrude_end_conditions.py`.
- Through all: exact volumes; the part made thicker afterwards is still cut through; two targets; a slanted direction; both ways; boss refused; two pieces when a cut severs a body.
- Up to: the scope's table through the API with volumes; a fixed plane and a Create Plane feature; boss fused into the body whose face it stops at (one solid); cut up to a face inside the same body.
- The end face moves (an earlier depth changes): the extrude follows. The face is filleted away: flagged.
- Pattern and Mirror of such a feature; insert at a point in the tree; round trip; an old file unchanged.
- Switching back to `distance` gives the old solid.
- Thin, closed, one and two holes, no direction: exact volumes, each side, and `/mesh` answers.

**Done when:** the gate's results are in the scope, the tests and the core suite pass.

**Say what you could not verify.**

## Brief C. Flutter: the panels

**Goal.** Everything A and B built can be used in the flat app, plus Symmetric and the two small fixes. **Not yours:** `client/lib/ai/`, VR.

**Read:** "Facts" and "Agreed" above; the scope, section 2; `docs/flutter-widget-test-lessons.md`.

**Where** (`client/lib/`)
- `viewport3d/extrude_panel.dart`, `sweep_panel.dart`, `thin_wall_controls.dart` (`locked`, `openProfile`), `surface_panel.dart` (how it offers a direction), `thicken_panel.dart`
- `viewport3d/part_screen.dart`, by symbol: `_checkExtrudeEligibility`, `_checkRevolveEligibility`, `_treePickerEmptyNote`, `_openPanelForTarget`, `_refreshRevolveOpenProfile`, `_openExtrudePanel`, `_ensureExtrudeFeatureExists`, `_confirmExtrude`, `_cancelExtrude`, `_openSurfacePanel`, `_startPathPicker`, `_openThickenPanel`, `_splitFeatureWarnings`
- `api/document_api_client.dart`: `createExtrudeFeature`, `updateExtrudeFeature`, the Sweep pair, `FeatureDto`; `api/sketch_api_client.dart`: `ProfileDetectionDto`

**Build**
1. The client's new fields, and `apiFeatures()` deciding what is offered.
2. Extrude accepts an open sketch: Thin locked on, **Side 1 / Side 2 / Both sides**, from every way in (tree picker, long press, shortcut, the empty picker's note). `ThinWallControls` gets its wording passed in, so Revolve keeps "Away from axis".
3. "The open line in this sketch is not used" when `open_chain_ignored` (Extrude, Revolve, Sweep).
4. **Ends at:** Distance / Through all / Up to face. Through all shows only for a cut. Up to face starts a pick of one face or plane; picking the same one again clears it. Flip turns `end_side` round. For a new pick, choose the side the face is on.
5. While the end face is being picked, body picking pauses, and the panel says which of the two a tap will do. Back and Esc leave the pick first, then the panel.
6. **Symmetric:** one depth, half each way. An edit opens with it on when start is minus end.
7. **Direction:** as `surface_panel.dart`, on the same row style.
8. Draft greys out with a reason when it cannot be combined (P3).
   Also: show an Extrude's `warnings` as Split's are shown. The server leaves out an Extrude it can no longer build and says so only there.
9. Sweep: `ThinWallControls`, and open sketches accepted.
10. Errors in plain words for every type in the table. **Small fixes:** a failed check says "Could not check the sketches" and offers Retry, not New sketch; Thicken shows its warnings the way Split does.

**Tests:** `extrude_panel_test.dart`, a new `sweep_panel_test.dart`, `thicken_panel_test.dart`, and a group in `part_screen_test.dart`: each way in with an open sketch; the end pick, its Back and Esc; the exact request body for each choice; editing brings every choice back;
Cancel restores what was there; a server without the new features shows today's panel; a network error in the check.

**Done when:** `flutter analyze` is clean, the tests pass, and a run against a real local backend makes a U-channel, a through-all cut and a boss up to a cylinder.

**Say what you could not verify:** touch feel, small phones, the Side 1 / Side 2 preview on a device.

## Brief D. AI modelling

**Goal.** A plan may use thin walls (Extrude, Revolve, Sweep), draft, through all, and a direction. **Not yours:** up to face (scope section 6), panels.

**Read:** "Agreed" above; `docs/ai-modelling/03-structured-plan-schema.md` and `05-backend-plan-validation.md`.

**Where:** `backend/app/document/ai_plan_schemas.py` (`ExtrudeStep`, `RevolveStep`, `SweepStep`, `AxisStep`), `ai_plan.py` (`_handle_extrude`, `_handle_revolve`, `_handle_sweep`, `_hole_count`, `_axis_ref`), `client/lib/ai/`: `ai_plan_translator.dart`, `ai_scoping_prompt.dart`,
`ai_plan_summary.dart`, `ai_plan_features.dart`.

**Build**
1. Extrude: `thickness`, `thickness_direction`, `draft_angle`, `draft_outward`, `direction` (an `AxisStep`), `end_type` (`distance` or `through_all`), `end_side`. Revolve and Sweep: `thickness`, `thickness_direction`.
2. The same refusals as the API, in words an AI can act on. An open sketch without a thickness says to add one.
3. `_hole_count` for an open wall is 0.
4. The app's translator sends them; the summary says them ("Cut through all", "2 mm wall, Side 1"); the prompt explains them briefly, with Side 1 as "left of the line as drawn", and says to prefer `through_all` for through holes.
5. `ai_plan.*` entries in `api_features`, and `missingApiFeatures` naming them.
6. Small, in the backend tests: `test_occurrence_moves.py::test_a_route_that_fails_at_the_bar_leaves_the_real_parts_appearance_alone` leaves a part with a made-up colour in the shared store, so a whole-document round trip run after it in the same
   process can fail. Make it clean up after itself. Do not weaken it or the tests that fail.

**Tests:** plan validation for each field and refusal; the translator's request bodies; the prompt's step list matches the schema (follow the existing test for that).

**Done when:** a hand-written plan with an open U wall, a through-all hole and a draft validates and builds against a real backend.

**Say what you could not verify:** any real AI provider's use of it.

## Brief E. VR

**Goal.** The same on the design table, and choosing which profiles to extrude. **Not yours:** the backend.

**Read:** "Facts" and "Agreed" above; DIDSA-VR `docs/backend-api-notes.md` (the thin Revolve part), `docs/phase-7-plan.md` section 7.1, `tests/README.md`.

**Where** (DIDSA-VR `scripts/design_table/`): `features/extrude_tool.gd`, `features/revolve_tool.gd` (the open-chain handling to copy), `features/sweep_tool.gd`, `part_features.gd` (`extrude_request` and Sweep's), `table_editor.gd` (`seed_ready`, `seed_open_chain`, `extrude_distances`, `targets_option`),
`sketch_picks.gd`, `build_tree.gd` (the row's second line).

**Build**
1. Open sketch: Thin locked on, Side 1 / Side 2 / Both; from an open sketch on the table and from a finished one picked with the laser.
2. Ends at: Depth / Through all (cut only) / Up to face, with a face or plane pick that does not fight the Targets pick.
3. Direction: the existing axis pick.
4. Sweep: thin and open.
5. Profile picking (`profile_refs`) when a sketch has more than one. **Drop it if it fights the sketch pick, and say so.**
6. An edit loads and sends every new field; turning one off sends `null` (`patch_body`). **An edit must not lose what the flat app set,** even if the tool does not show it.
7. Show an Extrude's `warnings` (the server leaves out an Extrude it can no longer build and says so only there). Hide what the server's `api_features` does not list. Update `backend-api-notes.md`, `docs/status.md` and the changelog.

**Tests:** headless additions beside `design_table_revolve_thin.gd`, and `e2e_extrude_options.gd` against a real backend; add any new file to `tests/run_all.sh`, `tests/README.md` and `tests/e2e_ci_list.txt`.

**Done when:** `tests/ci.sh` and the new e2e tests have no failures.

**Say what you could not verify:** anything on a headset.

## Brief F. Fixes from the whole-plan review, and the direction pick on the phone

**Two sessions, one after the other:** F1 is part 1 (both repos), F2 is part 2 (DIDSA-CAD). Both change `_cancelExtrude` and `_patchExtrude`. One PR per repo. **Not yours:** Extrude Surface's direction, anything in the scope's "Left for later".

**Read:** "Facts" and "Agreed" above; "Whole-plan review" below; `docs/flutter-widget-test-lessons.md`.

**Part 1. The important findings** of the whole-plan review: its "What one fix session should do", in that order, with a test for each of R1 to R6 that fails without the fix. Settled by the manager:
- **R2:** refuse only a **new or changed** `end_ref` / `direction_ref` that is later in the tree. An update that sends back the stored one, and a file that has one, still work. `target_body_ids` keep today's rule.
- **R1:** an optional PATCH field `restore: bool = false` on Extrude and Sweep: save the values without the build and without the checks that a changed sketch can make fail; the usual rebuild then leaves the feature out with its warning. The checks on the payload itself stay. List it in `api_features`
  (`extrude.restore`); an app sends it only when the server has it. Put field, error type and Sweep's `warnings` into "Agreed between sessions".
- **R3:** session E noted that setting `activating_edit` takes away the only way to re-pick a Sweep's path in an edit. That must keep working: if it cannot, only stop the profile picks from being erased and the sketch pick from starting for Extrude, and say so.

**Part 2 (F2). Extrude along a picked edge or sketch line, in the flat app** (the owner's decision, 24 Dec 2026).

**Where** (`client/lib/viewport3d/`): `extrude_panel.dart` (`initialDirection`, `_onRunAlongChanged`, `_otherDirection`); `part_screen.dart`: `_setExtrudeEndPicking`, `_leaveExtrudeEndPick`, `_saveExtrude`, `_patchExtrude`, `_cancelExtrude` (the end pick to follow),
`_patternDirectionRefDtoFor`, `_patternAxisRefDtoFor` (a picked entity to an `AxisRefDto`), `_axisRefDtoForAxisEntity` and the inverse beside it.

1. Direction gets a choice "Pick an edge or line". It starts a pick of **one straight edge or sketch line**; an Origin axis picked in the view counts as well. Picking the same one again clears it, back to the sketch normal.
2. It behaves as the end pick does: body picking waits with its picks kept, the panel says what a tap will do, Back and Esc leave the pick first, and the Part is shown without this Extrude meanwhile, because the server numbers the edges that way.
   Only one of the two picks is open at a time.
3. The panel names what was picked ("Along the picked edge"). An edit shows a stored edge or line as picked and lets it be changed; one it cannot pick itself (a face's axis) is still kept as it is.
4. A curved edge is not accepted, and says so. Draft stays greyed out with a direction (P3). Refusals such as `direction_in_sketch_plane` are shown in the words the app has already.
5. Only where the server lists `extrude.direction`.

**Tests:** in `extrude_panel_ends_test.dart` and the Extrude group of `part_screen_test.dart`: pick an edge, a sketch line and an axis, with the exact request body; the same one again; Back and Esc; changing from the direction pick to the end pick; edit and Cancel; an older server.

**Done when:** `flutter analyze` is clean, the tests pass, and a run against a real local backend makes an extrude along a slanted edge and one along a sketch line, with the right volumes.

**Say what you could not verify:** picking on a phone.

## Brief G. VR: an edge as the direction

**Goal.** Direction in VR's Extrude also takes a straight edge of a body (the owner's decision, 24 Dec 2026). Can run beside F2. **Not yours:** the backend, Sweep's path.

**Read:** "Facts" and "Agreed" above; DIDSA-VR `tests/README.md`.

**Where** (DIDSA-VR `scripts/design_table/`): `extrude_picks.gd` (`start`, `hover`, `pick`, `_pick_along`, and `_pick_end` with `_roll_back`: the pick to follow for anything on a body), `table_editor.gd` (`_hover_edges`, `_toggle_edge`, `edge_refs`), `features/extrude_tool.gd` (`_along_text`).

**Build**
1. While "along" is picked, the laser also finds body edges. The nearest of line, axis and edge lights up, and the trigger takes it as `direction_ref: {"edge_ref": ...}`.
2. In an edit, and once a preview is there, the part is shown as it was before this Extrude, as for the end face, because the server numbers the edges that way. Without that, edges are not offered; lines and axes still are.
3. A curved edge is not taken, and the status line says so. An edge, plane or line later in the tree is not offered (F1's rule).
4. The status text names the three kinds. An edge that came from the phone is kept as now.
5. `docs/status.md`, the changelog.

**Tests:** headless in `design_table_extrude_options.gd` (edge picked, curved refused, edit rolled back, line and axis as before); `e2e_extrude_options.gd`: along a slanted edge, with the right volume.

**Done when:** `tests/ci.sh` and that e2e test have no failures.

**Say what you could not verify:** aiming at an edge on a headset.

## Not yet briefed


- Nothing. Every brief is built and merged.

## Hand-over

- **24 Dec 2026, manager 1, closed:** F1 (#553, DIDSA-VR #138), F2 (#555) and G (DIDSA-VR #139) checked and merged. Not reviewed by anyone after they were written: the last fix commits of F1 (`660424c`; VR `0571c43`), F2 (`5f05d75`) and G (`5647e9c`); each has tests and passed CI.
  Left: the owner's checks (scope, section 7) and what is under "Known, left as they are" below. Nothing has been tried on a device.

- **24 Dec 2026, the owner:** the manager starts the workers itself and watches them, for this feature. The owner still merges every PR.

- **24 Dec 2026, the owner, later:** the manager may merge this feature's PRs, after the checks in section 5 of the method. Workers still do not merge. P1 (Side 1 is the left of the line as drawn) and P5 (thickness measured in the sketch)
  are accepted. The owner wants the wall centred on the sketch as a choice: that is **Both sides** (`symmetric`, half each side), and every app must offer it.
- **24 Dec 2026, manager 1, all built:** C (#546), D (#544) and E (DIDSA-VR #137) checked and merged. Next: the whole-plan review (section 7) in a fresh session, then one session for its fixes. For that review:
  - Not reviewed by anyone after they were written: the last fix commits of A (after its second review), C (`588b468`) and E (`e7ab0b2`).
  - **Known gap:** the scope (section 1, item 3) says a direction is an edge, a sketch line or an axis. The phone offers only the normal and X, Y, Z, because brief C pointed at `surface_panel.dart`, which has the same limit. The server and VR can do more.
    **The owner, 24 Dec 2026: add it.** Brief F.
  - Older than this plan, found on the way: in VR `activating_edit` is never set, so a Build-row Edit of an Extrude or Sweep also starts picking a sketch (needs its own change); a thin inward Revolve of a circle by more than its radius looks wrong.
  - The owner has been given C's list to try on a phone and E's for the headset. Nothing has been reported back yet.
- **24 Dec 2026, manager 1, later:** A (#539) and B (#541) checked and merged. B's gate passed and no curved kind is left out. C, D and E are started side by side. Next: check and merge them, then the whole-plan review by a fresh manager.
  The scope's checks for the owner gain two on the Pi: the 80 MB helper process, and how long up to a face takes.
- **24 Dec 2026, manager 1:** plan checked. Every file, symbol, route and test named in A to E exists. Corrected: which way an open chain runs (Side 1), negative thickness, where references are followed, the trial environment. These fixes
  are merged with A's PR (A starts from the branch `claude/extrude-manager-docs`).
- **24 Dec 2026, planner:** scope and briefs written, trials run, nothing built. Next: the documents merged to `main`, a manager checks the plan and records the base commits, then A.
- **The owner may want to look at** P1 to P6 in the scope before A starts.

## Whole-plan review

**24 Dec 2026, done.** Reviewed with `/code-review high`: DIDSA-CAD `fc0b705`..`5e7f181`, only the files of #539, #541, #544 and #546; DIDSA-VR `48753bd`..`4e444a9` (#137). It gave 8 findings. Each was then tried or read in the code:
**7 are real and important, 1 is real but small, none was wrong.** The parts work well one by one. What is wrong is between them, and mostly about an Extrude that can no longer be built.

### Must be fixed

"Tried" is a small test through the API on a real kernel, or in the real VR editor on its fake backend. The tests were not committed.

| # | What goes wrong for the user | Where | Checked |
|---|---|---|---|
| **R1** | **Cancel does not cancel.** A solid Extrude's sketch loses a line. On the phone, opening that Extrude locks Thin on and saves a 2 mm wall as its preview. Cancel sends the old values, the server refuses them (400; 422 `up_to_face_misses` for an end that no longer fits), and the wall stays. Sweep does the same, and so does Undo of an edit in VR | `router.py` (`update_extrude_feature`, the Sweep update); `part_screen.dart` `_cancelExtrude`, `_cancelSweep`; VR `table_editor.gd` `_apply_edit` (`feature_stack`) | Server's answers tried, Extrude and Sweep; the apps read |
| **R2** | **An Extrude may depend on something later in the tree, and other features then break without a word.** VR offers every plane and sketch in an edit, also later ones, and the server accepts them. (a) Block, cut, fillet on the cut's edge, plane: ending the cut at that plane made it run after the fillet, and **the fillet moved to an outer edge of the block**. The edit answered 200, with no warning and no lost reference | `extrude.py` `resolve_extrude` (refuses only a loop); VR `extrude_picks.gd` (`_pick_end`, `_pick_along`) | (a) tried |
| | (b) With a later plane that stands on a later body, a sketch on this Extrude's face loses its frame in `GET /features` though `/mesh` is right. (c) Editing that Extrude on the phone shows the part without it, because the phone leaves out what comes later. The phone cannot pick a later plane itself | (b) `router.py`, every use of `excluded_feature_ids_after` | (b) tried; (c) the server's part tried |
| **R3** | **VR: an edit can switch "1 profile" to "all profiles".** Edit an Extrude or Sweep of some profiles, pull the trigger on a line of a closed sketch, change the depth, Apply: `profile_refs: []` is sent | VR `table_editor.gd` `_pick_sketch` erases `ext_profiles` / `sw_profiles` during an edit; `activating_edit` is never set to true, so an Edit starts the sketch pick at all | Tried for Extrude; Sweep read |
| **R4** | **A thin Sweep that can no longer be built vanishes and nothing says so,** in either app. Its answer has no `warnings` | `extrude.py` `_apply_feature_to_bodies_impl`, the Sweep branch; `SweepFeatureResponse`; both apps | Tried: `/mesh` 200, no body |
| **R5** | **An Extrude or Sweep whose sketch has no usable shape any more vanishes, with empty `warnings`:** a second open line drawn beside the first, or a closed shape opened | `extrude.py`, same function: the result `None` records no warning | Tried, both cases, and Sweep |
| **R6** | **The phone says that an Extrude was left out only inside its own panel.** The tree row looks healthy. Session C built what its brief asked ("as Split's are shown"), but Split's warning is a note, and this one means the feature is gone. VR says "Left out" on the row | `part_screen.dart` (the tree's feature rows, beside `lostReference:`), `assembly_tree_view.dart` | Read: no use of `warnings` in the tree |

R2 holds two of the review's findings, which have one cause.

### Small

- **An AI plan runs when the server's feature list could not be read** (`ai_plan_translator.dart` `execute`). It takes an older server **and** a failed `/health`; the shape would then be wrong without a message. It is on purpose in the code ("a failed `/health` claims nothing"). For a plan with one of
  `kExtrudePlanFeatures` it should stop and say so: one line and a test.
- **The remembered depth is lost from VR to the phone.** For an end that goes backwards VR keeps the unused depth as 0 to -5; the phone takes that as no depth and uses 10 (`extrude_panel.dart` `_depthWhenNotShown`). Only seen when going back to a distance. Read, not tried.
- Known, left as they are: a helper process killed twice leaves the Extrude out until the next edit (A); a thin inward Revolve of a circle by more than its radius (older than this plan);
  if an edit sends the same face number again after that reference was lost, Cancel keeps the face that has the number now (F1); a Revolve that can no longer be built still disappears without a message;
  in VR the Up to face pick can take a wrong face if the Build tree's Roll back / Forward is used while it is open (G); on the phone Select Other cannot offer a hidden edge as the direction (F2);
  the phone sends an edge by its drawn number, which can differ from the server's on a body with a cone's tip or a sphere (older than this plan, every edge pick).

### What one fix session should do (brief F, part 1)

1. **R2 first, at the server:** refuse an `end_ref` or `direction_ref` from a feature listed after the Extrude (as `origin_reference_not_upstream` does for sketches), with a type and words in both apps and in "Errors" above; VR does not offer them. Files that have one already must still open. Then (a), (b) and (c) cannot be made any more.
2. **R4, R5, R6 together:** one rule, "a feature that is left out always says why, on its row". `warnings` on Sweep too.
3. **R1:** let Cancel and Undo put back values that do not build, as a rebuild would leave them: saved, left out, with the warning. The refusal stays for new values. A flag in the PATCH is enough.
4. **R3** in DIDSA-VR: set `activating_edit` around the activation in `begin_tool_edit`, as the tools expect (every tool that reads it must be tested), and never erase the profile picks while `editing`.
5. The first two small ones.

That is about as much as one session should take. With part 2 (the direction pick) it may be too long: **if so, split it, part 1 first.** R1 and part 2 both change `_cancelExtrude` and `_patchExtrude`, so they must not run side by side.

### What was looked at and found right

- **Side 1 is the same everywhere.** The server measures it (left of the earliest-drawn line in the sketch's own x and y; tests on XY, XZ, YZ, a custom plane, flipped). The phone, VR and AI plans only pass on `outward` / `inward` / `symmetric`, and all name them Side 1 / Side 2 / Both sides. The prompt's words agree with the rule, arcs included.
- **End choices.** Neither app offers what the server refuses: through all for a boss, both ways up to a face, draft with an end, a direction or a wall. What they cannot know beforehand (a face that misses, a direction in the sketch plane) comes back in words.
- **Editing in one app what the other made** keeps the direction edge, the end, its side, the negative wall and the profiles, apart from R2 (c), R3 and the remembered depth.
- **The unreviewed last commits** (`77975f3b` of A, `588b468` of C, `e7ab0b2` of E) were read line by line: nothing found.
- Run again on `5e7f181`: this plan's 7 backend test files (283 passed), 7 of its client test files (71 passed), VR's `design_table_extrude_options` (passed). Not the whole suites. CI passed on the last commits of #539, #541, #544 and #546; #137 could not be looked up from here.

### Is every decision built?

| # | Built? |
|---|---|
| D1 the package, direction included | **Yes, except one part:** a direction can be an edge, a sketch line or an axis on the server, but **no app can pick an edge.** The phone has X, Y, Z; VR has a sketch line or an Origin axis (the hand-over says VR can do more; that is the line, not the edge). AI plans: axis or sketch line. Brief F adds edge and line on the phone; VR's edge pick is in no brief |
| D2 up to a curved face, tested before building | Yes. The gate passed, no curved kind left out (scope 3.2) |
| D3 Side 1 / Side 2 / Both sides, and the preview shows which | Yes, in both apps. The preview was never looked at on a device |
| D4 the closed shape is used, and the panel says so | Yes: Extrude, Revolve and Sweep on the phone, Extrude and Sweep in VR |
| P1 Side 1 is the left as drawn | Yes |
| P2 through all for cuts only, one or both ways | Yes: server, both apps, AI |
| P3 draft only with typed distances and no direction | Yes: refused by the server, greyed out in both apps, in the prompt |
| P4 distances along the direction, toward the normal's side | Yes |
| P5 with a direction, thickness is measured in the sketch | Yes |
| P6 a face that does not cover the profile is refused | Yes when saving. After a later edit the Extrude is left out, and the phone hardly says so (R6) |
| The owner's "centred on the sketch" (24 Dec) | Yes: Both sides, in both apps and the prompt |

### Is every "Done when" met?

| Brief | Met? |
|---|---|
| **A** tests and core suite pass; the three tools give the same wall | Yes. Extrude and a straight Sweep are compared by a test; Revolve uses the same section code but chooses its side against the axis, and has its own volume tests |
| **B** the gate's results in the scope; tests and core suite pass | Yes |
| **C** analyze clean, tests pass, a run on a real backend makes a U-channel, a through-all cut and a boss up to a cylinder | Yes, by the PR's table of volumes. That test was thrown away, so nothing repeats it |
| **D** a hand-written plan with an open U wall, a through-all hole and a draft builds on a real backend | Yes, by the PR. Thrown away as well |
| **E** `tests/ci.sh` and the new e2e tests have no failures | Yes, as the manager checked at the merge; here only the headless test was run |

What was built differently is in the scope, sections 3.3a, 4.1 and 4.2. What was never tested on a device is in its section 7.
