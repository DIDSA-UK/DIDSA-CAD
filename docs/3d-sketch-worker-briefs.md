# 3D sketch: worker briefs

Written 25 Dec 2026. **Method:** `docs/how-we-build.md`. **Scope:** `docs/3d-sketch-scope.md`. The drawing rules and trials it rests on: `docs/fabrications-investigation.md`, sections 3.1, 3.2 and 4.1 only.

## Progress

**Base commits for the whole-plan review:** DIDSA-CAD `75c3859`, DIDSA-VR `6b8808f`. The manager checks the plan against both and corrects these if `main` has moved.

| Session | Work | Model, effort | Why | Repos | Starts when | State |
|---|---|---|---|---|---|---|
| **A** | Backend: the model, the solver, the steps | Strongest, high | A solver with known traps; everything stands on it | DIDSA-CAD | Documents merged | Merged, PR #559. Gate passed. What it adds to "Agreed": scope, section 4, "As built" |
| **B** | Backend: the feature in a part, saved files, use by other tools | Strongest, high | A saved format and shared reference types | DIDSA-CAD | A merged | Merged, PR #560. What it adds to "Agreed": scope, section 5, "As built (brief B)" |
| **C** | Flutter: the drawing rules, no screen; the shared cases | Strongest, high | A new way of working, and the reference for VR | DIDSA-CAD | Documents merged; beside A | Merged, PR #558 |
| **D** | Flutter: the screen; draw, walk, plane, type, undo, open again | Strongest, high | A new interaction in the largest files | DIDSA-CAD | B and C merged | Merged, PR #563. Step 9 went to E |
| **Owner** | **Tries D on a phone and with a mouse.** Changes go into E's brief | | | | D merged | |
| **S** | Backend: no stray points after deleting lines (the owner found them) | Strongest, high | What a delete may take is a judgement, and it touches saved sketches | DIDSA-CAD | D merged | Merged, PR #567. What it adds to "Agreed": the `delete` row, and scope, section 4, "As built" |
| **E1** | Flutter: select, sizes, relations, drag; the owner's changes to the look | Strongest, high | A new interaction | DIDSA-CAD | The owner has tried D; beside S | Merged, PR #568. What it adds: scope, section 5, "As built (brief E1)" |
| **E2** | Flutter: Pull, Mirror, Box frame, Split, bends | Strongest, high | A new interaction | DIDSA-CAD | E1 merged | Merged, PR #570. What it adds: scope, section 5, "As built (brief E2)" |
| **E3** | Flutter: faces and corners of the part in the sketch; 3D lines in other tools | Strongest, high | The largest files | DIDSA-CAD | E1 merged; beside E2 | Merged, PRs #571 and #574. What it adds: scope, section 5, "As built (brief E3)" |
| **E4** | Flutter: drawing ends with a tick, and Walk becomes a plus sign, as the owner agreed | Strongest, high | Small; by E2's session, which knows the pad | DIDSA-CAD | E2's PR is ready | Merged, PR #575. What it adds: scope, section 5, "As built (brief E4)" |
| **Edge numbers** | A fault older than this plan: after a corner where three rounded edges meet, every tool took another edge than the one picked | Strongest, high | Every edge pick in the app stands on it | DIDSA-CAD | E2 and E3 merged; beside E3's step 6 and E4 | Merged, PR #577. What it adds: `edge_ref_indices` and `edge_kinds` in the JSON of `/mesh`; scope, section 5, "As built (brief E3)" |
| **F** | AI plans can make a 3D sketch | Mid-tier, high | The server's steps are settled | DIDSA-CAD | B and C merged | Merged, PR #562 |
| **G1** | VR: the drawing rules and the session, no scene | Strongest, high | A new way of working, in another language | DIDSA-VR (DIDSA-CAD to run the backend) | E2 and E3 merged | Merged, DIDSA-VR PR #140. What G2 and G3 call: the table in that PR |
| **G2** | VR: draw and change one on the table | Strongest, high | A new interaction | DIDSA-VR | G1 and E4 merged | Merged, DIDSA-VR PR #141. Where it departs from the brief, and what G3 needs: that PR |
| **G3** | VR: copies, the part, its lines in other tools | Strongest, high | Many hooks | DIDSA-VR | G2 merged | Merged, DIDSA-VR PRs #142 and #143. What VR still can not do: the second PR |
| **G4** | A part with only sketches lives in the VR world, its lines can be gripped, and the user chooses which sketches show | Strongest, high | Parts without a mesh are new everywhere in the world | DIDSA-VR, DIDSA-CAD | G3's first PR merged; beside G3 and G5 | Merged, DIDSA-CAD PR #582 and DIDSA-VR PR #145. What it adds: scope, section 5, "As built (brief G4, the server)", and what each reader does: the VR PR |
| **G5** | VR: zoom to any size on the design table, cut off at its edges, turning about what is in view | Strongest, high | How the part is handled is felt all the time | DIDSA-VR | G3's first PR merged; beside G3 and G4 | Merged, DIDSA-VR PR #144 |

A and C can run side by side, and so can D and F: neither pair shares a file. **F is merged after D,** because D makes the app able to open a Sweep along a 3D line. Then the whole-plan review, then the owner's checks on real devices. **Only after those does Fabrications start.**

**What the manager may do for this plan** (the owner, 25 Dec 2026: "authorised to merge, start workers, code review the full implementation"). This replaces "does not merge" and "the owner pastes the start line" in `docs/how-we-build.md`, for the 3D sketch only:
- **Start workers,** one session for each brief, in the table's order.
- **Merge a worker's PR** once every check in `docs/how-we-build.md` section 5 is met: CI passed on the last commit, both reviews done, important findings fixed.
- **Run the whole-plan review** and start the session that fixes what it finds.

It does not replace the owner's try-out after D, or their device checks at the end: the manager says what to try and waits.

## Reading as little as possible

**The rules are in `docs/how-we-build.md`, section 8** ("Keep tokens down"). For this plan:
- **Do not read this document whole.** The start line in `docs/how-we-build.md`, section 10, prints your part.
- **Read only the line ranges your brief gives.** They are for `75c3859`. If a line has moved, `grep -n` the symbol and read as many lines from there.
- **Files too big to read whole, besides those in `CLAUDE.md`:** `backend/app/document/` `schemas.py` (53k tokens), `extrude.py` (52k), `models.py` (49k), `native_format.py` (34k), `ai_plan.py` (24k), `gears_routes.py` (21k); `backend/app/sketch/solver.py` (19k);
  `client/lib/sketch/sketch_screen.dart` (49k), `client/lib/viewport3d/sketch_geometry_3d.dart` (27k), `client/lib/ai/ai_scoping_prompt.dart` (25k); `docs/3d-sketch-model/index.html` (12k, very long lines).
- **Tests:** while working, only your own. A, C and F add files or touch little: leave the whole suite to CI, and wait for it before saying "done". B, D, S, E1, E2 and E3 run it once at the end, because they touch shared code. `2>&1 | tail -30`.

## Facts every worker needs

- **The app is Y up.** X red, Y green, Z blue. Front is XY, Right is YZ, Top is XZ. Backend units are millimetres.
- Trial scripts: `docs/fabrications-trials/`. `sk3.py` is a 50-line solver with shared coordinates; `solver_inferred.py` has the plane form and the scaling. Run with `/opt/sdks/micromamba run -n didsa-backend python <script>.py`. Do not repeat what they show; add cases if you need them.
- **Two rules that stop false "over-defined" answers** (investigation, 3.2). (1) When all the points of a relation share a coordinate, write its equation in that plane (py-slvs `wrkpln`). (2) Solve in units of the sketch's own size, not in mm.
- "Along X" and "along Y" on one line, or any `same` that would put a line's two ends together, must be refused **before** solving. The solver would collapse the line and call it solved.
- py-slvs result 5 can come with a **right** answer. The 2D code treats code 0 as solved and nothing else (`solve_is_accepted`, `backend/app/sketch/solver.py:1193`).
- `base_feature_id` (`backend/app/document/graph.py:152`) cuts a body id at the first `#`.
- Touch in the viewport today: `client/lib/viewport3d/part_viewport.dart`, `_handleDrawCursorMove` (6824), `_recomputeDrawCursor` (6891), `_commitDrawCursor` (6915), `_cursorDragSensitivity` (2033); a gesture under `_tapTravelThreshold` (1851, 10 px) is a tap. They only know a sketch **plane**.
- Keys already taken in the 3D view (`client/lib/viewport3d/keyboard_shortcuts.dart`): A, C, D, F, L, P, R, T, X, Z alone; plain arrows turn the view. Space opens the view cube. **S, G and Tab are free there.**
- The clickable model: `docs/3d-sketch-model/index.html`. Only C needs its code.

## Agreed between sessions

**The sketch** (`state` in every answer; also what the native file holds). Ids are strings of up to 64 letters, digits, `-` and `_`, made by whoever adds the thing and used once. `origin` always exists, at 0, 0, 0, and is not listed.

```
points:    [{id, x, y, z}]
lines:     [{id, a, b, construction: false}]
bends:     [{point_id, radius}]                   a corner where exactly two lines meet
relations: [{id, kind, points: [], lines: [], axes: "", part: null, inferred: false}]
sizes:     [{id, kind, points: [], lines: [], axis: "", plane: "", part: null, value, label: null}]
```

| Relation `kind` | Takes |
|---|---|
| `same` | 2 points (either may be `origin`); `axes`: any of `x`, `y`, `z` together, such as `yz` for a line along X |
| `on_line`, `middle` | 1 point, 1 line |
| `parallel`, `square`, `in_line` | 2 lines |
| `equal` | 2 or more lines |
| `in_plane` | 1 or more points; `part.plane` (a `PlaneRef`) |
| `beside`, `square_to` | 1 line; `part.plane`. `beside`: the line runs parallel to the plane, at any distance (drawn on a plane taken from a face, but through another point) |
| `on_edge` | 1 point; `part.edge` (a straight body edge, `SubShapeRef`) |
| `follow` | 1 point; one of `part.vertex`, `part.circle_centre`, `part.edge_middle` (`SubShapeRef`) |
| `pinned` | 1 point; its present position |
| `mirror` | 3 points: one, its copy, the middle; `axes`: the one axis it is mirrored along |

| Size `kind` | Takes | `value` |
|---|---|---|
| `length` | 1 line | mm, more than 0 |
| `along` | 2 points, `axis` | mm, more than 0. The side is where the points are now (level with each other: the positive side) |
| `slope` | 1 line, `plane`: `front`, `right`, `top`, `a` as its start | degrees from level (on `top`, from X), more than 0 and less than 90; the quarter is where the line is now |
| `angle` | 2 lines | degrees, more than 0, less than 180 |
| `to_line`; `to_plane` | 1 point and 1 line; 1 point and `part.plane` | mm |

**No size may be 0** (nor a slope 90): the side would be forgotten, and the frame could flip when it is changed back. It is `invalid_step`, reason `use_relation`, and the app offers the relation that means the same: `same`, or `on_line` for `to_line`, or `in_plane` for `to_plane`.

**The feature:** `type` `"sketch_3d"`. All under `/document/parts/{part_id}/sketch-3d-features`:

| Call | Body | |
|---|---|---|
| `POST` (takes `insert_before`) | `{state?}` | Makes one; an empty one is allowed |
| `GET /{id}` | | |
| `POST /{id}/edit` | `{steps: [...], dry_run: false}` | All or nothing. `dry_run` answers without saving |
| `PUT /{id}/state` | `{state}` | Puts a whole state back, for Undo and Cancel. Checked, not solved; `index` is null in its errors |

Deleting uses the ordinary feature delete. **The answer** to all of them:

```
{id, type, state, solved: true, freedoms: 3, free_point_ids: [], shared: {point_id: [gx, gy, gz]}, dropped: [relation ids], made: {step index: [ids]}, warnings: []}
```

`shared`: numbers; equal numbers are one coordinate; 0 means it cannot move. `dropped`: `inferred` relations left out because the sketch already implied them. `warnings`: objects `{type, ...}`, not texts: `lost_reference` (`id`: the relation or size), `cannot_solve` (`blamed`, `line_id?`), `bend_corner`, `bend_too_short` and `bend_removed` (`point_id`), `relation_narrowed` (`id`, `axes`). As every feature, the answer also has `locked`, `produces`, `has_lost_reference`, `lost_references` and `reference_reasons`.

**Steps** (`op`), done in order, then **one** solve. A later step may use what an earlier one made.

| `op` | Fields |
|---|---|
| `add_point` | `id, x, y, z` |
| `add_line` | `id, a, b, construction` |
| `add_relation`, `add_size` | the shapes above |
| `set_size` | `id, value` (or `label`) |
| `set_line` | `id, construction` |
| `set_bend` | `point_id, radius` (null takes it off) |
| `move` | `points: {id: [x, y, z]}` |
| `delete` | `ids`: any mix. Relations and sizes on a deleted thing go too. An end of a deleted line that no line uses goes, unless it is `pinned` or has a `follow`, the user put it on a line that stays (Split, or an `on_line` or `middle` that is not `inferred`), or a size from it to a line, or to a point that a line uses, holds something that would else move more. What was level by way of it stays level (new `inferred` relations, in `made`). All of it: scope, section 4, "As built" |
| `split` | `line_id`, and `parts` or `spacing`. New points are kept on the line and evenly spaced |
| `pull` | `line_ids, axis, distance, copies, join`. A negative `distance` goes the other way along the axis; 0 is `invalid_step` |
| `mirror` | `line_ids, axis`, and about: `point_id` or `line_id` (its middle) |
| `box` | `at` (a point id), `width, depth, height` (x, z, y), `feet`: false leaves the four bottom lines out |

`pull` and `mirror` keep the relation between copy and original as the investigation 3.2 did. `join` joins corners (points where two or more of the lines meet), never loose ends. No step ever lays a line over another: that part of the step does nothing.

**No size kind** holds a typed distance along a *sloping* line, or a typed angle on a *sloping* plane: the point goes there, the number is not kept, and the app does not say it is. A typed 0 or square angle arrives as `same` with `inferred: true`, so it is dropped, never refused.

**Errors,** 422 with `detail.type`; nothing is saved:

| `type` | With |
|---|---|
| `invalid_step` | `index`, `reason` |
| `collapses_line` | `index`, `line_id` |
| `already_implied` | `index`: a relation or size the **user** added that the sketch already fixes. For a size, `measured`: what it is now |
| `cannot_solve` | `index` if one step is to blame, `blamed`: relation and size ids |
| `sketch_too_large` | more than 1,000 lines |
| `depends_on_this_feature` | `index`: the sketch would follow something built from itself, such as a corner of a tube swept along it |

**Using it elsewhere.** `Sketch3DEntityRef {feature_id, entity_type: "line" | "point", entity_id}`, as a new optional field `sketch_3d_ref`:
- `SketchOrEdgeRef` (a line): Sweep, surface paths, loft guides. In the flat API shape: `sketch_3d_feature_id`, `sketch_3d_line_id`.
- `AxisRef` (a line) and `PointRef` (a point).
- The native file writes the field only when it is set, so **a file without a 3D sketch stays the same, byte for byte.** `SCHEMA_VERSION` stays 2: an older server refuses the unknown feature type, which is right.

**`api_features`:** `sketch_3d` (B); `ai_plan.sketch_3d` (F). An app hides the tool when the server does not list it.

## Brief A. Backend: the model, the solver, the steps

**Goal.** `backend/app/sketch3d/`: a sketch in memory, solved correctly, changed by the steps above. **Not yours:** routes, files, parts (B). Anything in `backend/app/sketch/`.

**Read:** the scope, sections 4 to 6 (lines 54-96); the investigation, 3.1 and 3.2 (lines 60-88) and "Relations and sizes" (lines 180-194); `docs/fabrications-trials/sk3.py` (50 lines) and `solver_inferred.py` (89 lines).

**Where to look** (`backend/app/sketch/`, to follow, not to change)

| File | Lines |
|---|---|
| `solver.py` | `_PySlvsBuilder` 349-440; `_independent_constraint_groups` 996-1020; `_build_system` 1070-1130; `solve_is_accepted` 1193-1230 |
| `freedom.py` | 1-25: when py-slvs's own count is exact |
| `redundancy.py` | `check_redundancy` 71-126 |

**Gate, first.** Rebuild the cases of `solver_inferred.py` on your own model, at 10 mm, 1 m and 40 m. If a correct frame still comes back over-defined, decide by a test of your own and not by the code alone: every equation holds, and adding it did not raise the rank of the system. Write what you did into the
investigation, 3.2. **If a wrong answer can pass as solved, stop and ask.**

**Build**
1. `models.py`: plain dataclasses for "Agreed". `part` is one small dataclass with the reference types of `app.document.models` (check for an import circle; if there is one, move the dataclass to `document/models.py`). `validate.py`: shapes, ids, unknown ids, a line with two equal ends.
2. `shared.py`: shared coordinates (union-find) from `same`, `pinned`, `follow` and `origin`. A clash (a line's ends brought together) is `collapses_line`.
3. `solver.py`: py-slvs over the shared coordinates, in units of the sketch's size, with the plane form. Side and quarter come from where things are before the solve. `follow`, `in_plane`, `beside`, `square_to`, `on_edge` and `to_plane` take already resolved positions, passed in as numbers.
4. A solve that fails changes nothing and names what is to blame (`blamed`).
5. Freedoms: the count, `free_point_ids`, and `shared`.
6. Implied relations: an `inferred` one is dropped and listed; a user's is `already_implied`. Order matters: the user's sizes first, then their relations, then inferred ones.
7. `steps.py`: the plain steps, all or nothing on a copy, one solve at the end. Changing a size must not flip a frame: from 1500 to 5 goes in stages if a straight solve would flip or fail.
8. `pull`, `mirror`, `split`, `box` as steps, with their relations.
9. A bend: refused when the two lines are too short for the radius, or when the corner has other than two lines. The sketch keeps the sharp corner; the arc is geometry for B.

**Tests:** `backend/tests/test_sketch3d_*.py`.
- The investigation's four frames (trestle, table, portal, platform), each made by steps, each `solved`, with the freedoms worked out by hand; then change every size and check positions.
- Every relation and size kind: alone, on one plane, on an axis line, in space; a size of 0 or a slope of 90 refused; and one that is already implied, both inferred and the user's.
- Sizes 10 mm, 1 m, 6 m, 40 m for `slope`, `angle`, `square`, `parallel`.
- Pull with 5 copies, joined and not; pull twice in the same place adds nothing; mirror about a point and about a middle that then moves.
- Two loose frames in one sketch; an impossible size is refused and nothing moves; a random walk of 500 changes never flips a corner.
- 300 members under 0.5 s here (say what you measured).

**Done when:** the tests and CI pass, and the gate's result is written down.

**Say what you could not verify.**

## Brief B. Backend: the feature in a part

**Goal.** A 3D sketch is a feature: made, changed, saved, copied, followed and used. **Not yours:** the solver (A), the apps, AI plans (F).

**Read:** the scope, section 5 (lines 78-87); A's entry in `docs/status.md` (`grep -n "3D sketch" docs/status.md | tail -3`, then those lines).

**Where** (`backend/app/document/`; `CurveFeature` is the pattern to follow at each stop). Read about 40 lines from each number unless a range is given.

| File | Lines |
|---|---|
| `models.py` | `Feature` 27, `PointRef` 443, `AxisRef` 479, `SketchOrEdgeRef` 518-546, `CurveFeature` 743-765 (its fields) |
| `router.py` | the three reference converters 793-885; the feature list's `CurveFeature` case 1008-1050 and 1399; `_feature_response` 1187; `_validate_axis_ref` 2717; `create_curve_feature` 8105-8220 with its update |
| `gears_routes.py` | 1-170 only: how a separate routes file is laid out |
| `feature_insert.py` | `takes_insert_before` 130 |
| `schemas.py` | `SketchOrEdgeRefSchema` 877-905, `CurveFeatureResponse` 1082 |
| `native_format.py` | 1100-1130, 1488-1510, 1924-1945 |
| `graph.py` | `_sketch_or_edge_ref_dependency` 434-452, `build_feature_graph` 625-660, `_axis_dependency` 1061, `_create_plane_dependencies` 1109, `_curve_dependencies` 1162 |
| `sweep.py` | `_resolve_path_segment` 401-450, `resolve_path_wire` 670-740 (the text before it explains direction) |
| `fill_surface.py` | 39-62 |
| `origin_refs.py` | `_sketch_line_axis` 62-93, `resolve_axis_ref` 102-150 |
| `create_plane.py` | `resolve_point_ref_position` 1080-1115 |
| `extrude.py` | `_apply_feature_to_bodies_impl`: only 2544-2563, how a feature with no body is handled; `order_with` 1454-1485: how a loop is refused |
| `body_cache.py` | `feature_fingerprint` 101-120 |
| `subshape_identity.py` | `map_subshape_refs` 138-160; `remember_replaced_refs` and `put_back_ref_identity` 163-184, used in `router.py` 7112-7130 and 8812-8826; `refresh_feature_subshape_refs` 229-300 |
| `ai_plan.py` | 383-391 and 474-482: both read `sketch_id` of every feature whose `produces` is `SKETCH` |
| `remint_identity.py` | 25-74 |
| `backend/app/main.py` | `API_FEATURES` 77-100 |

Then `grep -n` the three reference types' names in `backend/app/document/*.py` for places not listed here, and read only the hits.

**Build**
1. `Sketch3DFeature` with the state as nested dataclasses, `Produces.SKETCH`. In a new `sketch_3d_routes.py`, not in `router.py` (follow `gears_routes.py`): the four calls.
2. Resolve `part` references against the bodies **before** this feature, and hand A's solver numbers. After a change of the part, give `steps.solve` the old planes too (`before`), or a `to_plane` size can end up on the wrong side. A's entry points: `steps.edit`, `steps.solve`, `steps.read`, `validate.check_state`; what it adds to "Agreed": the scope, section 4, "As built".
3. When the part changes, the sketch follows: solve again during the rebuild on a **copy**, never by changing the saved sketch in a read. A lost reference keeps its last position and is reported as every other lost one is; a sketch that no longer solves keeps its last shape and carries a warning. `/mesh` always answers.
4. Every reader (the answer, Sweep, planes, axes) gets the points through **one** function, `resolved_sketch_3d(part, feature, bodies, excluded)`.
5. `sketch_3d_ref` in the three reference types, with their dependencies and cascade delete. Deleting a line that a later feature uses is that feature's lost reference, not an error.
6. Sweep: lines in space, and the arc of a bend. Check that the profile does not twist round a 3D corner; say what it does.
7. **Undo keeps what a point follows.** A state from an app has only body, kind and index. Call `remember_replaced_refs` at **every** change, and `put_back_ref_identity` **only in `PUT state`** (Undo and Cancel), as Extrude and Sweep do with `restore`. Never in `edit` for a reference given there: the user may be picking the face or corner that has that index now.
8. **Refuse a loop** (`depends_on_this_feature`) in `edit`, `PUT state` and creation, before saving; **and from the other side,** when a feature is changed to use a 3D line (`sketch_3d_ref`): a Sweep's normal update does not check today, nor do planes, axes and curves. One shared check beside `order_with`. A loop would stop the whole part from building.
9. **AI plans must still work on a part that has a 3D sketch:** in the two places in `ai_plan.py`, look for a `SketchFeature`, not for `Produces.SKETCH`.
10. Native file, both directions; copying a part; opening a file into a session that already holds it.
11. The feature list's answer: enough for an app to draw a 3D sketch without a second call (`state` and `shared`).
12. `api_features`, `docs/status.md`.

**Tests:** `test_sketch_3d_feature.py`, `test_sketch_3d_references.py`.
- Through the API: each call, each error, `dry_run` saves nothing, `insert_before`, roll-back.
- A tube swept along a bent 3D line: volume against area times length. A plane through three 3D points; a revolve or pattern about a 3D line.
- A point on a body's corner and one on its face: change the body, both follow, and so does the Sweep. Remove the corner: reported, `/mesh` answers.
- Round trip; an old file gives identical output; copy of a part; the body cache notices a changed size.
- Undo: `PUT state` with the state from before an edit brings back exactly that answer; and with a point on a body's corner, change the body afterwards: the point still follows the **same** corner.
- A sketch point snapped to a tube swept along that sketch is refused, and the part still builds. The same the other way: a Sweep whose corner a sketch follows, changed to run along that sketch.
- An AI plan's dry run on a part that has a 3D sketch.

**Done when:** the tests and the core suite pass.

**Say what you could not verify.**

## Brief C. Flutter: the drawing rules

**Goal.** Pure Dart that says, for a view, a cursor and a sketch, what the next tap does, and what is kept; and the API client for the calls in "Agreed". No widgets, no viewport. **Not yours:** the screen (D). Any file outside `client/lib/sketch3d/`, `client/lib/api/sketch_3d_api.dart`, their tests and the cases file, except step 11.

**Read:** the scope, sections 1, 2 and 4 (lines 9-39 and 54-77); the investigation, 4.1 (lines 107-194).

**The clickable model** is the reference where the words are not enough. Its lines are very long, so **do not open the file** (these numbers are for `main` as you find it, not `75c3859`): print one function when you need it, with `sed -n '<line>p' docs/3d-sketch-model/index.html`. Lines: what catches the cursor `onGeometry` 95 to `meets` 106;
the plane `onPl` 107-124; an axis `rail` 125-132; which of them `aim` 133-138; a tap `commit` 143-149; what is kept `keeps` 173; the zoom `refit` and `go` 82-88; typed digits `key` 188-192.
**How the 2D sketcher ends a run:** `_chainFirstPointId`, `client/lib/sketch/sketch_controller.dart:3524` and `4301`, 20 lines each.

**Build** (`client/lib/sketch3d/`)
1. `sketch_3d_state.dart`: the state in "Agreed", from and to JSON.
2. `aim.dart`: `Aim {ray origin, ray direction, right, up, reach(depth) in mm}`. The rules know only this, so that a finger, a mouse and a VR controller are the same. "Nearest axis" and distances are worked out square to the ray.
3. `targets.dart`: what the cursor catches, in the order of the investigation's table, on axes, on an axis lock, on Front, Right, Top or any plane, and for the part's corners, middles, centres, edges and flat faces (passed in as points, segments and planes).
4. `proposal.dart`: `Proposal {end, relations, sizes, words, keeps, off_point}`: exactly what a tap will send. Each kept relation fixes a coordinate nothing before it fixes. Order: joined or on a line, along an axis or on the plane, level or in line with, parallel or square.
5. Typed digits: length; length and angle; across and up. An untyped one follows the cursor. A typed number is a size (`length`, `slope`, `along`), and one that was not typed never is. **Typed 0 across or up, or an angle of 0 or 90 (180, 270), is sent as the matching `same` relation, not as a size:** the server refuses such a size. Put these in the cases file.
6. `drawing.dart`: the state machine, giving steps for `/edit`: start, line, walk and start here, finish by tapping again, **Pull (with copies, corners joined or not) and Mirror on the finished run,** each one step of `/edit` (E draws their buttons), lock, plane on and off, Snap and Infer on and off, "Stay on the plane" (and "Go to the point" on a locked axis; key G). A run goes on through existing points and ends only on its own first point or by tapping again. The plane goes back to where the user was drawing after a Pull or Mirror.
7. Finger and mouse on one state: changing keeps the line and the digits; back on a finger the cursor sits at the end of the line; with a mouse, a click before the pointer has moved means finish; the cursor moves with the view while it zooms.
8. `view_fit.dart`: the first length sets the scale; when to zoom, and by how much.
9. `docs/3d-sketch-cases.json`, for Dart and VR: at least 40 cases of sketch, mode, aim and digits against end point, relations and sizes. Choose the aims so that nothing sits on the edge of a reach.
10. `client/lib/api/sketch_3d_api.dart`: the four calls and their errors, tested with a fake HTTP client. D and F both use it.
11. `client/lib/api/document_api_client.dart:395-460`: `PathRefDto` gets its 3D line form (`sketch_3d_feature_id`, `sketch_3d_line_id`), in `==` and `hashCode` too. F and E use it. Nothing else in that file.

**Tests:** `client/test/sketch3d/`: the cases file; every trap in the investigation's list; the four frames drawn by scripted swipes with a small fake server; a chain through four points on different planes; Snap off; every sentence the view can say.

**Done when:** the tests pass and `flutter analyze` is clean.

**Say what you could not verify.**

## Brief D. Flutter: the screen

**Goal.** The owner can make a 3D sketch on a phone and with a mouse: open, draw, walk, plane, type, undo, close, open again. **Not yours:** changing sizes and relations, Pull, Mirror and the rest (E); using a 3D line in other tools (E).

**Read:** the scope, sections 1 and 2 (lines 9-39); C's and B's entries in `docs/status.md` (`grep -n "3D sketch" docs/status.md | tail -5`, then those lines); `docs/flutter-widget-test-lessons.md` before the widget tests (4k tokens).

**What C built** (`client/lib/sketch3d/`): `Drawing` (`drawing.dart`) holds the run and gives a `DrawingEdit` for each action; `DrawingPointer` is the finger or mouse on it; `Sketch3DApi` makes the calls. Send edits **one at a time** and pass each answer to `accepted(edit, ...)` or `refused(edit, ...)`.
`undo(edit)` takes it back and everything after it; put `Drawing.state` back on the server once `waiting` is 0. `finish`, `startPull`, `startMirror` and `startHere` can each return an edit to send. A line that would cover part of another is not drawn, and the view says so. C has only met a small fake server: test against the real one early. `cannot_solve` can come with an empty `blamed`: it needs a plain message of its own.

**Where**

| File | Lines |
|---|---|
| `client/lib/viewport3d/part_viewport.dart` | the draw cursor's fields 395-470; what a gesture does in `drawCursorMode` 5462-5475, 5568-5580, 5710-5750, 5813-5830; `_toLocalRay` 5073; the cursor 6817-6990; the crosshair 8525-8545. For `sketchGeometries` (287) `grep -n` only |
| `client/lib/sketch/sketch_screen.dart` | `_buildBaseLayer` 1720-1760 and 1779-1870: how a sketch screen uses the viewport |
| `client/lib/viewport3d/sketch_geometry_3d.dart` | `SketchGeometry3D` 259-342: its fields |
| `client/lib/viewport3d/part_screen.dart` | `_openSketch` 31335-31415; `_openSketchWithAnimation` 19978-20000; `_refreshSketchGeometries` 15736-15850; the Add menu 18195-18206; `_startSpring` 18437-18475; tapping a row 19300-19312 and 19460-19480; 19178 |
| `client/lib/viewport3d/feature_picker_sheet.dart`, `feature_tree_helpers.dart` | 190-200; 75-90 and 165-175 |
| `client/lib/api/document_api_client.dart` | `FeatureDto` 857-960, and its `spring` at 1661 |
| `client/lib/viewport3d/keyboard_shortcuts.dart` | 325-380: how a letter key is added |

**Build**
1. `FeatureDto` gets the 3D sketch. The calls themselves are C's `sketch_3d_api.dart`. **Fix that file first:** it reads `warnings` as texts and the server sends objects, so any answer with a warning cannot be read. Its test must use the real shape; show the user each warning in plain words.
   **While the sketch is open, show the part as it was before it:** it may only follow that (`reference_not_upstream`). More about the server: the scope, section 5, "As built (brief B)".
2. `PartViewport`: one new mode, **space cursor**. It moves the cursor as today and hands out an `Aim` and the pixel scale; it does **not** know the drawing rules. Tap, swipe, two fingers, wheel and middle drag as today. A way to ask it to fit the view with animation.
3. `Sketch3DScreen` (`client/lib/sketch3d/`): the bodies behind, Draw / Select / Turn, axes and planes with their colours, Line / Walk / Done, the number pad that never moves (with a mouse: just type), the sentence and "Will keep", Snap (key S) and Infer, both remembered, Undo and Redo.
4. Drawing: lines in axis colours, sloping ones neutral; the plane as a faint sheet; rails; the live line with its length; a ring on the point it lines up with; construction dashed; freedom colours as the 2D sketcher (`free_point_ids`).
5. Each action is one `/edit`. Show the line at once; when the answer comes, take its positions; if it is refused, take the line back and say why in plain words. Taps made while waiting are queued, not lost.
6. Undo and Redo put a whole state back (`PUT state`). Cancel puts back the one from the start.
7. "3D Sketch" in the Add menu, only when the server lists `sketch_3d`; tapping its row or its lines opens it again; its own icon; hide and show, rename, delete and roll-back as other sketches.
8. 3D sketches drawn in the part view. **A Sweep along a 3D line must open for editing without failing:** `_pathRefWorldEndpoints` (9035), `_pathRefIsStandaloneOnly` (9053) and `_selectionEntityForPathRef` (9142) in `part_screen.dart` take any path that is not an edge or a curve for a 2D one (`ref.sketchId!`). `grep -n PathRefDto` there for others. Picking one is E's.
9. Pick any plane or flat face as the drawing plane, and catch the part's points and edges. **If the session grows too big, this step goes to E.**

**Tests:** widget tests with a fake server; a live test against a real backend (follow `client/test/live/`): a trestle end (two sloping legs and a stretcher, on a plane), an open box drawn as chains through existing points, and a rafter by Walk, all drawn by swipes **without Pull or Mirror,** saved, opened again and equal. Pictures at phone and desktop size in the PR.

**Done when:** the tests pass, the live test passes, and the PR lists what the owner should try, in a few plain lines.

**Say what you could not verify.** Never that it works on a phone.

## Brief S. Backend: no stray points

**Goal.** Deleting lines leaves no points behind that the user did not ask for. **Not yours:** the app.

**What is wrong.** Draw four lines round a rectangle as the app sends them (`same` relations `inferred`, a `length` on two) and delete the lines one at a time: in **every** order three points stay. Two loose points with a relation between them keep each other alive, and in the app a point cannot be selected, so the user cannot remove them.

**Where:** `backend/app/sketch3d/steps.py`, `_delete`, `delete` and `_holds_nothing` (339-385). The rule as it is: the scope, section 4, "As built (brief A)", "Deleting a line".

**Build**
1. **An end of a deleted line that no line uses any more goes,** with every relation and size on it, whoever added them (Pull, Mirror, Box frame and Split add relations that are not `inferred`). It stays only when it is `pinned` or follows the part, or when a size ties it to a point that a line still uses: a rafter measured from the foot of a walk keeps that point.
2. **What the point passed on is kept.** If a, which goes, was level with b and with c, then b and c stay level with each other (and with the origin): put a `same`, `inferred`, between those that stay. No position may change and no freedom may appear among what stays, other than by a size that went.
3. Points that `split` put on a line that goes: gone with it, unless a line uses them.
4. Deleting only a relation or a size keeps today's rule.
5. Change the "As built (brief A)" line in the scope and the `delete` row in "Agreed".

**Tests** (`test_sketch3d_steps.py`): the rectangle, every order, ends with no points; a box frame, a pulled frame and a mirrored one, all lines deleted, in several orders and all at once; the middle line of a chain deleted: the rest does not move, and changing a size afterwards moves what it did before; the rafter's measured point stays; random deletes on the investigation's four frames never leave a point without a line except by rule 1, and never move one. Through the API: delete, then `PUT state` brings it all back.

**Done when:** the tests and CI pass.

**Say what you could not verify.**

## Brief E1. Flutter: select and change

**Goal.** The user can tap anything in a 3D sketch and change it: sizes, relations, positions. And the screen looks like the rest of the app. **Not yours:** Pull, Mirror, Box frame, Split, bends, faces of the part, 3D lines in other tools (E2); the server (S runs beside you, in `backend/`).

**The owner on D** (25 Dec 2026): "Generally speaking I can draw the few examples I tried." So the drawing rules stay as they are. Their other remarks are steps 1 to 3.

**Read:** the scope, section 4 (all) and section 5, "As built (brief D)"; the investigation, 4.1, "Relations and sizes" only (lines 180-194).

**Where** (line numbers for `e0567fc`)

| File | Lines |
|---|---|
| `client/lib/sketch3d/sketch_3d_screen.dart` (6k tokens) | whole |
| `client/lib/sketch3d/sketch_3d_session.dart` | the modes 18, 109; `_select` to `_saysSelected` 167-200; `_do`, `_send` 243-251, 367 |
| `client/lib/sketch3d/drawing.dart` | `selection`; `change` 605; `accepted` to `_putUnder` 640-684 |
| `client/lib/sketch3d/sketch_3d_painter.dart` | `_sketch` 169-198; `_label` 275 |
| `client/lib/sketch3d/geometry.dart` | `planeNames` 14; the three planes 64-66 |
| `client/lib/viewport3d/part_screen.dart` | `_ribbonTabs`: the tab `sketch` 32459-32482, and the last lines of the method, which say what the phone shows |
| `client/lib/sketch/sketch_screen.dart` | the 2D sketcher's frame: 950-1060 (app bar), 1140-1320 (floating buttons), 842-945 (desktop ribbon) |
| `client/lib/sketch/sketch_dimension_bar.dart` | the bar that comes up for a tool |
| `client/lib/viewport3d/sketch_constraint_overlay.dart` | 40-200: how the 2D sketcher shows sizes and relations in the 3D view |
| `client/lib/api/dimension_label_placement.dart` | whole, for the way it places labels |

**Build**
1. **The drawing planes are XY, YZ and XZ** in every button and sentence, as in the rest of the app. The view cube keeps Front, Right, Top. In the file and the API they stay `front`, `right`, `top`. Change the words in `docs/3d-sketch-cases.json` with it: VR reads them.
2. **The Sketch tab goes from the phone's Start menu.** Each of its four commands is elsewhere (Features; Sketch on face is New Sketch on a selected flat face: check that it is offered). The desktop ribbon keeps it until the owner says otherwise.
3. **The screen's frame is that of the 2D sketcher:** its app bar (logo, name, undo, redo), its way out, floating round buttons with the app's icons for what is now text over the view (Snap, Infer, Fit), the tree and visibility buttons if they work here without much, the ribbon on a desktop. **The number pad, Line, Walk, Done and the row of axes or planes stay as they are:** they are what the owner tried and could draw with. Keep the word "Walk" in **one** constant: the owner is choosing another.
4. **Select:** tap a line **or a point**; tap more to add; a box on a desktop. The bar that comes up lists what is selected with its sizes and relations, each with its name in plain words. Delete works on points, relations and sizes too, with the Delete key.
5. **Sizes:** every kind in "Agreed", offered by what is selected, typed on the same pad; tap a size on the drawing to change it. `slope` in degrees or as 1 in n. Shown in the view, along the line, not over each other; hidden when too small. `already_implied` says what it is now (`measured`).
6. **Relations by hand:** only what fits what is selected is offered. A small mark on the drawing for each relation; tap the mark, then Delete. `use_relation` (a size of 0) offers the relation that means the same. Relations to the part (`in_plane`, `follow` and the like) are shown and can be deleted; making them is E2.
7. **`cannot_solve` with `blamed`** shows those sizes and relations on the drawing.
8. **Dragging a point** in Select: all that `shared` ties to it moves with it; the server solves on release (`move`). A finger on empty space still moves the cursor, or the view with two fingers.
9. **Construction:** a switch on the selected lines.
10. Everything by touch and by mouse and keys, on one state, as in D.

**If it gets too big for one PR, stop after 7, say so, and 8 and 9 go to E2.**

**Tests:** widget tests with the fake server for each step; the live test gets: draw the portal, change its span and its slope, add an angle, delete a relation, drag a foot, undo it all, equal to the start. `part_screen_test` for the Start menu. Pictures at phone and desktop size beside the same of the 2D sketcher in the PR.

**Done when:** the tests and the live test pass, and the PR lists what the owner should try, in a few plain lines.

**Say what you could not verify.** Never that it works on a phone.

## Brief E2. Flutter: copies

**Goal.** A frame takes few taps: draw one side, Pull or Mirror it; or place a box; split a line into bays; round a corner. **Not yours:** the part's faces and corners, `part_screen.dart` and other tools (E3, beside you); the server. Stay in `client/lib/sketch3d/` and its tests; keep changes to `_ways`, `_view` and the taps in `sketch_3d_screen.dart` small, E3 changes those too.

**Read:** the scope, section 4 and section 5, "As built" of D and E1; the investigation, lines 118-162.

**Where** (line numbers for `62e36e9`)

| File | Lines |
|---|---|
| `client/lib/sketch3d/drawing.dart` | `offersCopies` 88; `proposal` to `say` 200-235; `tap`, the cases for pull and mirror 380-405; `startPull` to `_copy` 544-605. The rules for Pull and Mirror are built and tested (C); only the screen lacks them |
| `client/lib/sketch3d/pointer.dart` | `startPull` 119 |
| `client/lib/sketch3d/sketch_3d_session.dart` | `mode`, `_runSelected` 120-140 |
| `client/lib/sketch3d/sketch_3d_screen.dart`, `selection_bar.dart` | whole: the bar, the pad, the ribbon |
| `client/lib/sketch3d/sketch_3d_steps.dart` | whole: a step the app cannot work out itself waits for the server (`isGuessed`) |
| `client/lib/sketch3d/sketch_3d_geometry.dart`, `sketch_3d_painter.dart` `_sketch` | a bend is drawn sharp today |

**Build**
1. **Pull and Mirror** for the selected lines, in Select and right after a finished run in Draw (the run is still selected there; going to Select clears it). Use `Drawing.selectedLines`. Pull: the way by cursor or lock, the distance on the pad, copies 1 to 20, join corners on or off. Mirror: tap the point or the middle of a line, X, Y or Z by lock. Turn `offersCopies` on. What will be made is shown dashed before the tap.
2. **Box frame:** from the start point (or the origin in an empty sketch): width, depth, height on the pad, bottom lines on or off, shown before it is made. Offered in Draw when no line is under way.
3. **Split** one selected line, by number of bays or by greatest spacing. The answer has new ids: take them from `made`.
4. **Bend radius** on a selected point where exactly two lines meet; change it, take it off. Drawn round in the sketch **and** in the part view. Show the server's warnings (`bend_corner`, `bend_too_short`, `bend_removed`) in plain words, on the drawing where there is a place.
5. All by touch, by mouse and keys, and in the desktop ribbon, on one state; undo and redo of each. New shortcuts go into the shortcut list, and none that is taken.

**Tests:** widget tests with the fake server for each, in both ways of pointing; the live test gets: a portal pulled three times 2,000 apart, one bay split in 4, a corner bent, then all undone, equal to the start; a box frame whose width is changed; a side mirrored. Count the taps for the portal frame and the table of the investigation (lines 146-156), and put them in the PR beside the numbers there.

**Done when:** the tests and the live test pass, and the PR says what to try, in a few plain lines.

**Say what you could not verify.** Never that it works on a phone.

## Brief E3. Flutter: the part and other tools

**Goal.** A 3D sketch can be drawn on and to the part, and its lines can be used: a tube swept along them, a plane or an axis taken from them. **Not yours:** Pull, Mirror, Box, Split, bends (E2, beside you): keep changes to `selection_bar.dart` and the number pad small. Nothing in the server: it takes all of this already (B). If something is missing there, tell the manager.

**Read:** the scope, section 5, "As built" of B, D and E1 ("What it follows is the part as it was before the sketch"); the relations to the part in "Agreed".

**Where** (line numbers for `62e36e9`)

| File | Lines |
|---|---|
| `client/lib/sketch3d/targets.dart` | whole: `PartPoint`, `PartEdge`, `PartFace`, `PartTargets`. C's rules use them, with tests (`frames_test.dart`, `cases_test.dart`); nothing fills them yet |
| `client/lib/sketch3d/drawing.dart` | `Drawing.part`; `setPlane`, `togglePlane`, `facing` |
| `client/lib/sketch3d/sketch_3d_screen.dart` | `source` (a `SketchReferenceSource`: the bodies shown), `_ways` (the row of planes), the taps |
| `client/lib/sketch3d/things.dart` | how relations to the part are named; what is offered |
| `client/lib/api/document_api_client.dart` | `MeshDto` 1746-1810: edges by `edgeIds`, corners by `topologyVertexIds`, `faceEdgeIds`, `faceIsPlanar`; `PathRefDto` 397 (has its 3D line form); `PointRefDto` 597 and `AxisRefDto` 769 (do not: the server's field is `sketch_3d_ref`, `backend/app/document/schemas.py` 778, 791) |
| `client/lib/viewport3d/part_viewport.dart` | `planarFaceNormal` 4760 |
| `client/lib/viewport3d/part_screen.dart` | `_tryHandleSketch3DTap` 18569, which turns 3D lines away from every tool today; `_isOf3DSketch` above it; `_togglePathPick` 9214 and `_pathRefWorldEndpoints` 9046; `_axisRefDtoForAxisEntity` 21442 and its inverse below it; `_pointRefDtoFor` 22721 |

**Build**
1. **Read the part** (a new file in `client/lib/sketch3d/`): corners, straight edges, edge middles, centres of round edges and flat faces from the bodies' meshes, each with its `SubShapeRef`. The mesh has no centres: get them from the points of a round edge only if that is exact enough to agree with the server (test it live); if not, leave centres out and say so. Only what is near the cursor goes to `Drawing.part` (`PartTargets` says so); a part with 5,000 edges must stay under 8 ms a move here.
2. **Draw from and to the part:** a corner, an edge, a face. What is kept (`follow`, `on_edge`, `in_plane`) comes from C's rules. What cannot be seen, because the body hides it, is not caught.
3. **Any plane or flat face as the drawing plane:** a button in the row of planes, then tap a face or a plane feature. The sheet is drawn on it; Tab steps past it as for the three planes.
4. **Relations and `to_plane` sizes to the part by hand,** in Select: select a point or a line, then a corner, edge or face of the part; only what fits is offered. Selecting something of the part never selects it for good: it is let go when the sketch's own selection is.
5. **When the part changes,** `lost_reference` shows as a red mark, and the user can delete or replace it.
6. **3D lines and points in other tools:** in the part view, wherever a path (Sweep, surface paths, loft guides), an axis or a point (Plane, Move, Pattern, Revolve, Mirror and the like) is picked, one of a 3D sketch can be too, and shows again when the feature is opened. The last lines of a chain are offered as in 2D. A tool the server does not take it for still says so, by its name: test each kind of pick against the server. A tap with no tool open opens the sketch, as now.
7. Both apps' filter `:sketches` keeps meaning 2D sketches.

**If it gets too big for one PR, stop after 5, say so, and 6 is a PR of its own.**

**Tests:** widget tests with the fake server; `part_screen_test` for each kind of pick; the live test gets: a box, a sketch line from its corner to a point 300 above its top face, the box made taller, and the line follows; a line on a sloping face; a tube swept along three 3D lines and opened again; a plane through a 3D point; a pattern along a 3D line.

**Done when:** the tests and the live test pass, and the PR says what to try, in a few plain lines.

**Say what you could not verify.** Never that it works on a phone.

## Brief E4. Flutter: draw as the 2D line tool does

**Goal.** Who knows the 2D line tool can draw here at once: tap, tap, tap, tick. The owner, 25 Dec 2026, on Walk: "This is a function that wasn't immediately clear. Some one entering the sketcher might not instinctively understand that." They then said yes to the following. **A PR of its own,** after E2's.

**Where:** `client/lib/sketch3d/sketch_3d_screen.dart`, the pad's last row (Done, Walk, Line) and `_boxes`; `walkWord` in `things.dart`; `client/lib/viewport3d/keyboard_shortcuts.dart` 386; for the look, the tick of the 2D line tool, `client/lib/sketch/sketch_construction_method_bar.dart` 25-85.

**Build**
1. **Done becomes the 2D tool's tick:** same picture, same hint. What it does stays.
2. **Walk leaves the main row.** While a line is under way and something has been typed, a small **plus** stands beside the number: 6000, plus, 1500, Line. Never typed, never seen. It must be big enough for a finger, and nothing else may move when it appears. Its hint: "Add another distance before drawing".
3. **"Start here" stays** as it is, after a plus.
4. **Shift+Enter stays,** typed or by eye. In the shortcut list: "Move without drawing (Enter draws)". Enter still draws here, though it ends the chain in 2D: a number is often typed first.
5. **The word "Walk" is nowhere on the screen,** in hints and messages either. In the code it may stay. Check `docs/3d-sketch-cases.json` for it: VR reads those.

**Tests:** widget tests by touch and by keys: tap, tap, tap, tick; the rafter with the plus (6000 along X, plus, 1500 along Y, Line: one line, both sizes kept); no plus before a digit and after the line; the plus on a drawing plane with two numbers. The live test uses the new buttons.

**Done when:** the tests pass, CI passes, and the PR has a phone picture with and without the plus.

## Brief F. AI plans

**Goal.** An AI plan can contain a 3D sketch and sweep along it. **Not yours:** fabrications.

**Read:** the investigation, section 5 (lines 235-247).

**Where** (a Sweep step is the pattern to follow)

| File | Lines |
|---|---|
| `backend/app/document/ai_plan_schemas.py` | 47-75, `SweepStep` 225-236 |
| `backend/app/document/ai_plan.py` | `_handle_sweep` 994-1030; the table of handlers 1840-1890 |
| `client/lib/ai/ai_plan.dart` | 610-630, `AiSweepStep` 1140-1185 |
| `client/lib/ai/ai_plan_translator.dart` | 225-240, 774-800 |
| `client/lib/ai/ai_scoping_prompt.dart` | the Sweep text 365-400; how groups are chosen 910-930 |
| `client/lib/ai/ai_tool_groups.dart`, `ai_plan_summary.dart` | 50-70; 125-140 |
| `client/lib/ai/ai_existing_part_summary.dart` | 40-70: what the AI is told about a sketch that exists |
| `tools/ai_eval/README.md` | `grep -n -i "fixture\|key"` first |

**Build**
1. A step `sketch_3d`: `local_id`, `points: {name: [x, y, z]}`, `lines: [[name, name]]`, `bends: {name: radius}`, `sizes` (`length` and `along`, by name). Names become ids. Lines along an axis get their `same` relation by themselves; nothing else is inferred.
2. A shorthand `box_frame`: `width`, `depth`, `height`, `feet`, with fixed names for its eight corners.
3. (On the server a path line is `sketch_3d_feature_id` and `sketch_3d_line_id`; a bend counts only when both its lines are in the path; a closed path that is not flat may be refused, `sweep_failed`.) Sweep's `path_refs` accepts `"<local_id>/<name>-<name>"`. In the app, C's new form of `PathRefDto` carries it: `document_api_client.dart` is D's, do not change it.
4. The dry run says which name is wrong, and lists loose ends.
5. The prompt says when to use it, with one example, only when the server lists `ai_plan.sketch_3d`. The "Weldments" add-on stays until Fabrications.

**Tests:** schema, dry run, translation, a bent handrail made and swept through a real backend. If `tools/ai_eval` can run without a key, add a fixture; else say so.

**Done when:** the tests pass.

**Say what you could not verify,** including whether a real model writes good plans.

## Brief G1. VR: the rules and the session

**Goal.** Everything a 3D sketch in VR needs that has no scene: what the next pull will do, what is kept, what is sent, undo. It gives the same answers as the app. **Not yours:** the table, the laser, the deck, anything drawn (G2, G3); the server.

**Repo:** DIDSA-VR, from `6b8808f` or later. Read its `CLAUDE.md`. DIDSA-CAD is public: clone it beside, to read and to run its backend (`tools/start_backend.sh` of DIDSA-VR). **From DIDSA-CAD take only what is in `client/` and `docs/`, never code from `backend/` or `tools/`:** the licences differ.

**Read:** the scope, section 4 and section 5 "As built" of D to E3; the investigation, 4.1 (lines 105-195); the app's code below. It is the reference: where words and code differ, the code and the cases count.

| In the app (`client/lib/sketch3d/`) | About | For VR |
|---|---|---|
| `geometry.dart`, `aim.dart`, `targets.dart` | 4k tokens | axes, planes, the aim as a ray with a reach, what can be caught |
| `proposal.dart`, `kept.dart`, `fixed_coordinates.dart` | 12k | the next line, and the relations and sizes that come with it |
| `drawing.dart` | 10k | the run: start, line, walk, start here, finish, planes, locks, digits; the tools for copies |
| `sketch_3d_state.dart`, `sketch_3d_steps.dart`, `preview.dart`, `bends.dart` | 6k | the sketch, the steps, what a step will make |
| `sketch_3d_session.dart` | 11k | only: the calls in order, a refusal, undo and redo, saving and cancelling. Not: selecting, the view |

**Build,** in `scripts/design_table/sketch3d/`, one file for each of the above where that makes sense, plain `RefCounted`, no nodes:
1. **The state and the steps,** read from and written as "Agreed" says. Unknown fields and kinds are kept, not dropped.
2. **The rules.** The aim is a ray with a reach that the caller gives: the laser far away, and a point with a reach in mm for a controller tip within the part. The app has only the ray; for a tip the same order holds, with distance in space instead of on the screen.
3. **The run,** with typed numbers, planes (the three, and any picked one), locks, Snap, Infer, walk and "start here".
4. **The copies:** Pull, Mirror, Box frame, Split, Bend with their previews.
5. **The session:** edits one after another through `cad_api.gd`, a guess shown until the answer, a refusal taken back with its words, Undo as `PUT state`, Redo, Cancel. After every answer the server's state counts: a `delete` can add relations, and take more or fewer points than guessed.
6. **The words.** What the next pull will do and what it keeps, as the app says it, with "pull the trigger" for "tap".

**The cases:** copy `docs/3d-sketch-cases.json` to `tests/fixtures/` with its source commit, as the other vector files are. **All 75 must pass,** with the tolerance the file names. A case that cannot be right for VR: tell the manager, do not change it.

**Tests:** the cases; the frames of the app's `frames_test.dart` (portal, table, trestle, handrail) drawn by the rules alone; the session against `tests/helpers/fake_cad.gd` with 3D routes added; and one `e2e_` test on a real backend: the portal drawn, pulled, a size changed, a line deleted, undone to the start. Add each to `tests/run_all.sh`, `tests/README.md` and `tests/e2e_ci_list.txt`.

**Done when:** the cases and tests pass, CI passes, and the PR lists what G2 calls, in one short table: function, what it takes, what it gives.

**Say what you could not verify.**

## Brief G2. VR: draw and change on the table

**Goal.** On the design table a user starts a 3D sketch, draws a frame with the right hand, changes it, leaves it and opens it again. **Not yours** (G3): Pull, Mirror, Box frame, Split, Bend; catching the part's corners, edges and faces; 3D lines in other tools; the server.

**Repo:** DIDSA-VR, from `6c9d167` or later. Read its `CLAUDE.md`. DIDSA-CAD is public: clone it beside, to run its backend (`tools/start_backend.sh`) and to read `client/` and `docs/`. **Never take code from its `backend/` or `tools/`.**

**Read:** the scope, section 5 "As built" of D, E1 and E4; the body of DIDSA-VR PR #140 (`gh api repos/DIDSA-UK/DIDSA-VR/pulls/140 -q .body`), which says what to call; `sketch3d/session.gd` (6k tokens) and `aim.gd`. In `scripts/design_table/` by `grep -n`, never whole (`table_editor.gd` is 48k tokens, `sketch_view.gd` 19k):

| File | Symbols | For |
|---|---|---|
| `table_editor.gd` | `set_state` 199, `server_has` 380, `_process` 392, `_claim` 434, `_on_right_pressed` 894, `reopen_sketch` 1795, `new_sketch` 1860, `finish_sketch` 1880, `_build_view` 1913, `intent_back` 2429, `dimension_stick` 2735, `sync_undo_redo` to `redo` 3911-3985 | the state beside `sketch` |
| `table_editor.gd`, `sketch_picks.gd` | `sync_rest_sketches` 1673 | a closed sketch on the part |
| `table_ui.gd` | `_build_shell` 128, `_refresh_sketch_state` 502, `set_sketching` 607, `set_options` 674 | the deck |
| `table_manip.gd` | from 170, `drive_input` | the grip, the stick, A and B |
| `build_tree.gd` 11, 49, 88; `table_build.gd` 75, 412, 435, 461, 468 | | the BUILD row |
| `design_table.gd` | 274, `editing_sketch` 841, `sketch_locked` 846, `pin_sketch_plane` 876 | |

**Build,** in files of its own under `sketch3d/` (what is drawn, the hand, the pad), with only hooks in the files above:

1. **Start.** "New 3D sketch" beside "New sketch", only where `server_has("sketch_3d")`. It needs a part on the table, and no plane. One sketch is open at a time, 2D or 3D. "Exit sketch" saves and closes; Cancel puts the sketch back as it was; both answer in words when the server does not do it, and the sketch stays open. Closing the table, "To arena" and opening another part go the way an open 2D sketch goes: nothing half open is left behind.
2. **The hand.** With the controller's tip inside the sketch's reach, the tip draws; otherwise the laser. **The change between them must not flicker:** two distances, one to go in and a larger one to go out, and none while a line's trigger is down. The reach is a size in the world, turned into sketch mm at the table's scale. The deck and any window come first (`_claim`). The part can be moved, turned and scaled with the grips at any time, also in the middle of a run, unlike a 2D sketch, which locks its tilt: then `part_moved`.
3. **Draw.** The lines, points, bends and joints; the line the next pull makes, before the pull; the plane as a faint glass sheet with its grid; where the line starts; a short text at the hand with what the pull does (`says`) and small marks for what is kept (`keeps`). Text faces the user and keeps its size when the part is scaled. A tip off the plane shows how far, and where the point would go.
4. **Pad on the deck,** as E4 made it in the app: digits, point, delete; X, Y, Z locks; the plane (XY, YZ, XZ, or none) and tilt; **a tick that ends the run,** grey when none is under way; **a plus beside a typed number** that moves on by that number without drawing. The word "Walk" is never shown. Snap and Infer are the deck's switches.
5. **Controller.** Trigger: draw, or select. B: ends the run; with no run, one step back; it never leaves the sketch. Right stick: the locks, one flick each way, only while a 3D sketch is open and the laser is not on a panel. Not the thumbstick clicks: they are taken (right: the keyboard; left: turning the part). Tell the manager if a button you need has another use.
6. **Change.** A Draw / Select switch on the deck. Select: a pull picks a line, a point, a relation or a size, more pulls add; the options panel shows what is picked, with its length to type, the relations that can be made, and Delete. Holding the trigger on a point drags it, as far as it is free; one drag is one Undo. A refusal says why in words, and what is to blame lights up.
7. **Undo and Redo** are the table's own buttons: while a 3D sketch is open they work inside it, and after it is closed on the feature, as with a 2D sketch.
8. **At rest.** A closed 3D sketch is drawn on the part when it is visible, follows the eye and the BUILD tree's hidden rows, has its own name and icon in the BUILD tree, and opens from there. A server without 3D sketches, or a sketch with a kind this app does not know: it still shows what it can, and says so.
9. **Speed.** 300 lines have to stay smooth on a Quest: one mesh for the lines rather than a node each, nothing rebuilt that did not change, no `look()` when neither the hand nor the sketch moved. Measure a frame's script time with 300 lines here, and say what it was.

**Follow the 2D sketcher on the table** in colours, sizes, buttons, sounds and words, so that it feels like one tool. Where this brief and that differ, and it is not a rule of drawing in 3D, the 2D sketcher is right: say so in the PR.

**Tests:** headless ones with `tests/helpers/table_rig.gd` and `fake_cad.gd` for each point above: tip to laser and back without flicker, the pad, B at each step, Undo across a drag, a refusal, exit and cancel with a failing server, another part opened in the middle; a 2D sketch before and after a 3D one works as before. One `e2e_` test on a real backend through the table: start, draw a portal, change a size, drag, undo, exit, reopen, exit. **Render pictures** (a `_render` test, Xvfb) of drawing, of Select with a size open, and of the closed sketch on a part: look at them yourself and put them in the PR. Run the whole headless suite and the render tests once at the end: you touch shared files.

**Done when:** all of that passes, CI passes, both reviews are done, and the PR has: the pictures, a short list for the owner of what to try on the headset, and what G3 needs to know.

**Say what you could not verify.** Nobody has tried any of this on a headset: reach, steadiness and text size are guesses, so keep them as named constants in one place.

## Brief G3. VR: copies, the part, and its lines in other tools

**Goal.** On the design table: the copy tools of a 3D sketch; a sketch that starts from and holds to the part; and 3D lines and points used by the table's other tools, so that a frame becomes a body. **Not yours:** the server; the drawing rules, except faults you find in them.

**Repo:** DIDSA-VR, from `d10439d` or later. Read its `CLAUDE.md`. DIDSA-CAD is public: clone it beside, to run its backend and to read `client/` and `docs/`. **Never take code from its `backend/` or `tools/`.**

**Read:** the scope, section 5 "As built" of E2, E3 and E3 step 6; the bodies of DIDSA-VR PRs #140 and #141 ("Good to know", "For G3"); in `scripts/design_table/sketch3d/`: `table_sketch.gd`, `pad.gd`, `choosing.gd`, `at_rest.gd`, `targets.gd`. By `grep -n` only: `table_editor.gd` (`_pick_origin` 765, `_hover_curves` 815, `_hover_vertices` 847, `_toggle_vertex` 863, `_toggle_curve` 3217, `axis_refs` 3748, `curve_refs` below it), `sketch_picks.gd` (`load_sketches`, `candidates`, `entity_ref`, `nearest`), `visibility.gd` 100-120, `design_table.gd` 950-1025, and the tools in `features/` named below.

**Build, in this order, a commit for each:**

1. **A part with only sketches is not lost by accident.** Today it is discarded as soon as it leaves the table. When it has a sketch with something in it, 2D or 3D, the first "To arena", close, or letting go beyond the slab keeps it on the table and says: "This part has only sketches. Do it again to discard it." The second, with nothing done in between, discards it. A new part with nothing drawn goes as before. Where the table can not refuse (another model is opened, the session ends), it is as before. Making the arena hold a part without a body is not yours.
2. **The part in the sketch.** Fill `session.drawing.part` and the one in `table_sketch._thing_at` with the part's corners, straight edges, centres and flat faces, from VR's own topology (`mesh_identity.gd`, `topology_pick.gd`: an edge's number there is already the server's). Hidden bodies are not caught. New when the bodies change, not each frame. A face can be picked as the drawing plane. A line that starts or ends on a corner, or on a face, keeps to it, and moves when the part changes. **Try it on a real server,** on a box with one corner rounded too: no session has done that from VR.
3. **The copies.** Pull, Mirror, Box frame, Split and Bend in the pad and in the options, on when `can_start` says so, with their previews. The same order of steps and words as the app (E2's "As built"). B goes back one step in the tool, then leaves it.
4. **3D lines and points in other tools.** What the app takes, no more: a line as the path of Sweep, a guide of Loft, the axis of Revolve, of a circular Pattern and of Move Body, the direction of Extrude, Pattern and Move Face; a point as one of Create Plane's three, and as the origin of a 2D sketch where the table lets you pick one. Only for tools the table has. Refs: `{sketch_3d_feature_id, sketch_3d_line_id}` in `path_refs` and `guide_curves`; `sketch_3d_ref {feature_id, entity_type, entity_id}` in axis, direction and point refs. A chain of joined lines and bends can be picked for a Sweep the way a 2D path is.
   **Editing** a feature that has such a ref, also one made in the app, shows it picked and keeps it when it is applied. Readers that know only 2D refs (`visibility.gd`, `build_tree.gd`, the tools' `load` and summary) must not trip on one. A sketch used by a feature hides like a 2D one.
   **Not taken, because the server refuses:** a line as the X axis of a 2D sketch, a plane across a line, a loft's profile, Split's tool. A Revolve's axis must lie in its sketch's plane. The table says so in words before it sends.
5. **Deleting or changing** a sketch that a feature uses says what the app says.

**Tests:** headless ones for each step with the fake server; an `e2e_` test through the table on a real backend: a frame on a part's corners, one Pull, one Mirror, a Sweep of a round profile along two joined lines that gives a body, the Sweep edited, undone to the start. Render pictures of a Pull's preview, of a sketch on a part's corners, and of the finished sweep: look at them yourself and put them in the PR. Run the whole headless suite and the render tests once at the end, in parts beside each other.

**Done when:** all of that passes, CI passes, both reviews are done, and the PR has the pictures, a short list for the owner of what to try on the headset, and what is still not possible in VR that the app can do.

**Too much for one session?** Open a PR after step 3 and tell the manager; go on with 4 and 5 in a second one.

**Say what you could not verify.**

## Brief G4. Parts with only sketches in the VR world

**What the owner asked for,** 26 Dec 2026: "VR should accept sketch only parts in the world and the sketch lines should show and be grabable. Sketch visibility should be controlled, if all sketches are visible it will be too busy."

**Goal.** A part without a body, but with something drawn in it, stands in the world like any other part: its lines show, it can be gripped, moved, hidden, put on the table and back, saved and opened again. The user chooses which sketches show. **Not yours:** the table's zoom (G5), the flat app.

**Repos:** DIDSA-CAD for the server (its own PR first), then DIDSA-VR, from `3ec95c4` or later. Read both `CLAUDE.md`s. **No code from DIDSA-CAD's `backend/` or `tools/` goes into DIDSA-VR.**

**How it is today:** `assembly-mesh.glb` has no node for a part without a body, so such a part is not in the world at all after a file is opened. A new one is a placeholder box (`main.gd` `add_blank_part` 2963, `_blank_out` 3339) and the table discards it (`design_table.gd` `is_blank`, `_discard_blank`, `_keeps_sketches`). The world finds parts by the group `grabbable_parts` and takes it that they have a mesh.

**Build:**

1. **The server sends the lines.** `GET .../assembly-mesh.glb?include_sketches=true`: a node for every placed part, also one without a body when it has a sketch with something in it, and once per part the lines of its sketches in the part's own frame: for each sketch its feature id, whether it is 3D, whether it is hidden (saved hidden, or used up by a feature), and its polylines, with circles, arcs, splines and bends already as points; no construction lines. Per part, not per placement. Without the parameter the answer is byte for byte what it was. Announce it in `/health`'s features. Mind the size: a part with no sketch adds nothing. The view token's cache key has the query in it already: check that observers get it too.
   Read `router.py` 10316-10800 by `grep -n` (`_walk_assembly_glb_instances`, `_assembly_glb_part_mesh_data`), `mesh_export.py`, `sketch_3d` in the scope, section 5. Say in the PR what a sketch that no longer solves gives.
2. **The part in the world.** A part with only sketches is a node of its own, with no box. Its size, place, frame and thumbnail come from its lines; one flat or straight sketch gives a box with no thickness, so nothing may divide by it. Go through **every** reader of `grabbable_parts` and of a part's mesh (about 30 places) and list in the PR what each does with such a part: grip, laser, nudge, turn, two hands, undo, hide and show, isolate, frame, save pose, rooms and their walls, section, view modes, scenes, live sessions, the assembly tree. Mates, Measure, Section and Appearance may say in words that it has no body.
3. **Gripping lines.** A line is thin: laser and grip take the nearest line within a reach that is a size in the world, named constants, and a real body in front wins. The whole part lights up as it does for a body, and moves by its lines.
4. **Which sketches show.** A switch **Sketches** beside the other view choices on the wrist tablet, remembered in Settings:
   - **Where there is no body** (the start value): only parts with only sketches show theirs;
   - **All:** also the sketches of parts with bodies, except those saved hidden or used up by a feature;
   - **None.**
   And for one part, "Show sketches" / "Hide sketches" in its row menu in the assembly tree, which counts before the switch. A sketch hidden with the eye on the table is hidden in the world. A part that shows nothing can still be found in the tree. Thinner and quieter than on the table; one mesh for each part's lines, not a node for each line.
5. **The table.** A part with something drawn goes back to the world like any part, so the question from G3 ("Do it again to discard it") goes. Only a part with nothing drawn is discarded, as before. When its last body is deleted but a sketch is left, the lines stand in for it; when the first body comes, the body does. A server without `include_sketches`: as before this brief, question included.

**Tests:** the server's (a 2D and a 3D sketch, on a face, hidden, used by an extrude, an empty one, a part placed twice, a nested one, old answer unchanged); headless ones in VR for each point; an `e2e_` test: draw a frame on a new part, To arena, grip and move it, save, open the file again, it is there with its lines, put it on the table, sweep it, it has a body. Render pictures of the three choices with several parts: look at them and put them in the PR. Whole suites once at the end, in parts beside each other.

**Done when:** all of that passes, CI passes in both repos, both reviews are done for each PR, and the PR has the pictures, the list of readers, and what to try on the headset. **Say what you could not verify.**

## Brief G5. VR: zoom to any size on the design table

**What the owner asked for,** 26 Dec 2026: "On the design table [...] the zoom level is restricted to keep the part on the table but this means small sketches become impossible to zoom to a usable size. It should be able to zoom to any level and the design table clips it similar to design rooms, check center of rotation when the centre of the part ends up being way off the table e.g. zooming in on the end of a long beam because the sketch is at one end."

**Goal.** On the table a part can be made as large or as small as the user wants, with or without a sketch open. What does not fit is cut off at the table's edges. Turning, moving and letting go all go by what is in view, not by the middle of a part that may be metres away. **Not yours:** the world's own scale; rooms; which sketches show (G4).

**Repo:** DIDSA-VR, from `3ec95c4` or later. Read its `CLAUDE.md`.

**How it is today** (`scripts/design_table/`): with no sketch open the scale stops at 3 times the fitted size (`table_pose.gd` `MAX_SCALE`, Settings `table_max_scale`, `design_table.gd` `max_user_scale` 863); with a sketch open it goes from 0.02 to 200. A 2D sketch is cut off at its window (`sketch_clip.gd`); **a 3D sketch is not cut off at all,** so at a large scale the part fills the room. Everything else goes by the pivot, the middle of the part's box:
- `table_manip.gd` `_finish`: with a sketch open, letting go pulls the **middle** back over the slab, so a beam zoomed in at its end jumps; with none open, a middle beyond the slab sends the part to the arena;
- `drive_input`: the stick turns about the middle, and A and B push along the line to it and hold it over the slab;
- `laser_on_part` and `part_radius`: a ball round the middle, which grows with the scale;
- `_animate_pose` moves the middle and the scale separately, so the view swings when both are large.

**Read:** `table_pose.gd`, `table_manip.gd`, `sketch_clip.gd`, `scripts/room/room_clip.gd` and `clip_common.gdshaderinc`, whole; `design_table.gd` 725-945 and 1340-1440 and `sketch3d/view.gd`, `hand.gd` by `grep -n`; `docs/design-table.md` "Handling the part".

**Build:**

1. **Any size.** The limits are only there to keep the numbers sound, and are sizes in the world, not multiples of the fitted size: from the whole part a few centimetres long to about 1 mm of the part shown as 25 cm. Measure where single precision starts to shake on a part of 10 m, and say so. The setting for the largest scale goes. Reset brings the fitted size back. With a 3D sketch open **Fit** fits the sketch; with none open and something selected, the selection.
2. **The table cuts it off.** A box over the slab, its footprint and up to a height that suits a standing user, as a room does with its walls: the part, its edge lines, highlights, planes, axes, sketches at rest, and an open 3D sketch with its marks and texts. The same mechanism as the sketch window and the rooms, not a third one. An open 2D sketch keeps its own window. A part that fits is not cut and looks exactly as today. Show softly where it is cut, so that it does not look like the part's end. **What is cut off can not be pointed at, picked or snapped to,** by laser or tip, and does not stop the laser on its way to what is in view.
3. **The middle of what is in view** takes the pivot's place wherever a hand or stick needs one: the part's own middle as long as that is over the slab, otherwise the point of the part nearest the middle of the box over the slab, on the open sketch if there is one. It stays the same during one turn of the stick, and changing it never moves the part. Two hands go on turning and zooming about the point between them, and a wrist turn about the hand.
4. **Letting go** never makes the part jump. While it is larger than the table, sliding only slides, and it leaves by **To arena**; when it fits, it is carried off as today. If nothing of it would be left in view it comes back just far enough. The laser counts as on the part when it meets what is in view.
5. **Sizes that must not grow with the scale:** the sketch planes' squares, axes, labels, reach, snap and line widths, checked at the smallest and the largest scale; and the time a frame takes when a large part is cut (say what it is).

**Tests:** pure ones for the maths; headless with `table_rig.gd` for a beam of 6000 mm with a sketch at its end: zoom to 50 times there, let go, turn with the stick, slide, let go: the end stays in view and nothing jumps; the same with a 2D and a 3D sketch open; picking beyond the cut takes nothing; To arena and Reset from a large scale; a part that fits, as before. Render pictures of the beam's end at the fitted size, large, and with a 3D sketch open: look at them and put them in the PR. Whole headless suite and render tests once at the end, in parts beside each other.

**Done when:** all of that passes, CI passes, both reviews are done, and the PR has the pictures and what to try on the headset. **Say what you could not verify.**

## Not yet briefed

- **An idea of the owner's, not yet decided (25 Dec 2026): points from a file.** "A path to place points via CSV or importing ply [...] this would assist AI and allow imports from other software." What is known: CSV fits a 3D sketch well (`name, x, y, z`, and which points are joined); it has to ask for the unit and which way is up, because this app is Y up and much other software is Z up. A PLY is a mesh or a scan, often with very many points; a sketch holds 1,000 lines. The app reads PLY as a mesh today and refuses one without faces (`client/lib/mesh_viewer/mesh_data.dart:122-170`). AI plans can already place named points (F).

## Hand-over

**26 Dec 2026, manager.** Every session is merged, G4 and G5 (which the owner asked for on 26 Dec: their words are in the briefs) included, and the lost second Undo (#578). Before each merge the manager ran the PR's tests against a real server where it had any. **In flight:** nothing. The whole-plan review is done and its fixes are merged (29 Dec: DIDSA-CAD PR #586, DIDSA-VR PR #146).
**The owner decided on 26 Dec:** guests in a live session may see sketch lines (`docs/live-sessions-scope.md`, section 7).
**The owner owes,** and nothing waits for it: a tube's profile square to a sloping line (no plane for it, and the server refuses "across a 3D line"). Without an answer it waits for Fabrications. Points from a CSV file: yes (29 Dec), built in the app. What they say after trying the app and the headset goes to a small PR. **Next:** the owner tries it ("What the owner is asked to check", below). Fabrications waits for the owner to say that the 3D sketch works.
**The owner on merging,** 25 Dec, to the manager: "You are authorised to merge that and all other PRs in the 3d sketch plan". And later that day, about the edge numbers below: "You are authorised to merge fixes to existing bugs like the one found here."

**To settle later:**
- There is no plane "square to a 3D line at its end" to draw a tube's profile on. A line that starts along an axis can use Front, Right or Top; a sloping one cannot. Ask the owner after D: in E, or left to Fabrications?

## Whole-plan review

Two sessions beside each other, each with a fresh view: **R1** for DIDSA-CAD, **R2** for DIDSA-VR. Each reviews its repo from the plan's base commit to `main` as one change (section 7 of `docs/how-we-build.md`), then fixes the important findings in one PR, with `/code-review medium` on that.

**Between sessions, look at:** one rule written in two places (the app, VR, the server; the shared cases); ids of lines and points after an edit, Undo and Redo, a delete, a save and load; what one screen or tool sends and what the server takes; hidden, used up and lost sketches in every reader; the flags in `/health` with an old server and with an old app; files saved by the new version and opened by the old one, and the other way round.

- **R1 also does part B** (the check against the scope and the briefs, with VR's PRs #140 to #145 read by their bodies), and from "To settle later" the numpy threads and the slow check of an AI plan. It writes both results here, under "R1" and "R2".
- **R2 also** makes `tests/table_zoom.gd` stand on its own settings, checks the joins the PRs name as not reviewed again (#143 `a457fc1`, `6113675`; #144 `620b60f`; #145 `f96f53e`, `9a794d2`, and the join in `laser_pick.gd`), and sends R1's part of this document its result by the manager.

### R1. DIDSA-CAD

29 Dec 2026, on `a154633`. Everything between `75c3859` and that belongs to the plan. The review's own second look did not finish; its first gave five findings, and the joins between sessions were then read and tried by hand (deleting what others use, OCCT errors, old and new files, mates, both apps' rules). Each finding was run before it was fixed.

**Found and fixed**
1. **A bend that no longer fits locked the sketch** (A, B, E2). When the part got smaller under it, every edit was refused, also one that had nothing to do with it, and with two such bends neither could be taken off. Now only a bend that the edit itself sets or breaks is refused. The review of these fixes found a gap in this one (a bend that came back could push out a third, and the edit was refused); that is fixed too, with a test and 7,079 random edits.
2. **The app drew half an arc where a line meets a construction line** (E2 against B and G4). The server makes that corner sharp in a Sweep and in what it sends to VR. Now the app does too.
3. **The list of features failed (500) when OCCT threw in another feature** and the part had a 3D sketch (B). The sketch now opens, and says what it lost.
4. **A dry run counted as a change** (A against live sessions): each guest fetched the whole model again. No app sends one today.
5. **numpy's threads:** `OPENBLAS_NUM_THREADS=1` in the Docker image. Here, four processes at once, each moving a point in a sketch of 300 lines: not done after 60 s without it, 0.08 s an edit with it. Alone 0.08 s both ways. The largest matrices tried, 800 by 600, take about 10% longer; smaller ones are as fast or faster.
6. **AI plans with every member sized:** sizes that say nothing new now go all at once. 286 lines: 26 s before, 0.3 s now. 639 random plans gave the same sketch or the same refusal both ways.

**Found and left**
- **An app from before this plan** can not list the features of a part whose Loft is guided by a 3D line. It can not be mended from the server: update the apps with the server. It is in the scope.
- **VR has fault 2 as well** (`sketch3d/bends.gd`, `round_corners`; read, not run). For R2.
- Small: the bar still says "Bend, radius 100 mm" at a corner that stays sharp for a construction line, and does not say why.
- Small, from the PRs: two sizes in an AI plan that disagree by less than 0.05 mm (#562); a 2D sketch that projects an edge shows its old lines in the glb until the features are read again (#582); a guest sees the sketch of a part whose bodies the presenter hid, and a sub-assembly gripped by its own line can not be let go on the table (VR #145).

**Against the scope and the briefs**
- **The owner's decisions:** D1 to D6 are built in both apps, and so are the five assumptions. Also what the owner asked for on the way: XY, YZ and XZ as names, no Sketch tab on the phone, the tick and the plus, no stray points, parts with only sketches in the VR world, zoom to any size, guests see the lines.
- **In and out:** everything in the left column of the scope's section 3 is there. All 14 relations and 6 sizes are in the server and both apps.
- **"Done when":** met for A to F and G1 to G5, as far as a computer can show it. The 75 cases are the same in both repos.
- **Built differently:** in the scope under "As built". VR's part was only in its PRs; a short version is there now.
- **Open, for the owner:** a plane square to a sloping 3D line; points from a file.

**Never tested, or only on a computer**
- **Never:** a real phone, finger or mouse; a headset; the Pi, and speed on any of them; two headsets in a live session; whether a real AI model writes good plans; Windows, macOS and Android builds.
- **Only on a computer:** how lines, highlights and labels look (tests and a software renderer); VR's script time.
- **Not in CI:** the app's live tests. Run here on a real local server with these fixes: 48 of 48.
- **The last fixes of #562, #567, #568, #571, #574 and #575, and all of #578,** had tests but no review of their own. This review saw them only as part of the whole.

### R2. DIDSA-VR

(Copied from DIDSA-VR PR #146, which is merged.)

**Looked at:** `6b8808f` to `8ba6d9a` (PRs 140 to 145) as one change, with `/code-review high` and by hand. The tool's second look did not finish, so its two findings are from its first pass. By hand: the joins between the PRs, the seam with the server, and the joins named as not reviewed again (#143 `a457fc1`, `6113675`; #144 `620b60f`; #145 `f96f53e`, `9a794d2`, and `laser_pick.gd`). No fault found in those joins. Not read by hand line by line: the 3D sketch's own drawing rules (`drawing`, `proposal`, `steps`, `targets`, `view`, `pad` and the like) and most shaders.

**Found and fixed** (each shown by a failing check first):
- Left the table with a sketch open, or before the part was made again: the bodies in the world stayed old. Shown on a real server too.
- A new shape on its way went onto the next part on the table.
- A part with only points or construction lines was discarded if it left before its features were read.
- Redo of a feature on one of several bodies was refused. Shown on a real server too.
- A script error when an axis was asked for too early.
- `tests/table_zoom.gd` failed after a test that left a smaller table.
- A changed 2D sketch that was left open when the part went did not count as something to save, so another file could be opened over it without a question.
- From R1: a bend between a line and a construction line was drawn round. The server keeps that corner sharp (compared on a real server). Now VR does too.

**Found right:** the shared cases are the same file in both repos; the flags in `/health` have the same names on both sides; where three rounded edges meet, VR and the server mean the same edges and corners by their numbers (new check on a real server).

**Left, small:**
- Paint that the assembly puts on a part goes from it after any real change of its shape, until the paint tool or a load puts it back. Older than this plan. (Read, not run.)
- Leaving right after Apply, before the server has answered, still leaves the old shape in the world. Older than this plan. (Read, not run.)
- Joining a session while calls of a 3D sketch still wait could send the last ones to the presenter's address. (Read, not run.)
- A used sketch that is shown with the eye on the table stays hidden in the world.
- The Bend tool still shows an arc before you confirm it at such a corner, and does not say that it stays sharp.
- The two that #145 named: a guest sees the sketch of a part whose bodies are all hidden; a sub-assembly held by its own line can not be let go on the table.

`/code-review medium` ran twice on this PR; what it found important is fixed. The fixes for its second run, and the bend from R1 (the last two commits), were tested but not reviewed again.

**Never tested, or only on a computer:** everything here ran without a headset. How the late change of a part in the world looks, and the time it takes on a Quest, are not known. Not tried: an old server or an old app with files from the new one, and the other way round; the flags for that were only read.

### What the owner is asked to check

The owner drew a few examples during the plan (25 Dec). Nothing since then was tried by a person, and nothing on a headset. Update the server, the app and VR together first.

**Phone or computer**
1. New 3D Sketch, draw a portal: tap, tap, tap, tick. Swipe along an axis, type a length.
2. Select: tap a line, type its length; tap a second line, set an angle; drag a white point. Are lines and labels easy to hit with a finger, and does the bar leave enough room?
3. Pull the portal into three copies, Split the beam, Bend a corner. Undo all, Redo all.
4. On a box: draw from a corner, make the box taller. Does the line follow?
5. Sweep a small circle along the lines.
6. A sketch of a real size, on the server the owner uses: is it quick enough?

**Headset**
1. Draw the same portal by hand and with the laser. Does the change between the two come where one expects it? Is the text readable?
2. Draw on the corners of a part; Sweep along the lines.
3. Table: zoom in on the end of a long part, turn it, Fit, Reset.
4. To arena with only a sketch: see it, grip it near a line (3 cm), point at it from 1 m and 4 m. Sketches: All, in a real assembly.
5. Leave the table with a sketch open: the part in the arena is up to date.
6. If there are two headsets: a guest sees the lines, and not the hidden sketches.

