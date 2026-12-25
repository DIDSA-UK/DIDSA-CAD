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
| **E** | Flutter: select, sizes, relations, drag, Pull, Mirror, the rest | Strongest, high | | DIDSA-CAD | The owner has tried D | Brief in outline |
| **F** | AI plans can make a 3D sketch | Mid-tier, high | The server's steps are settled | DIDSA-CAD | B and C merged | Merged, PR #562 |
| **G** | VR: draw and change one on the table | Strongest, high | A new interaction | DIDSA-VR (DIDSA-CAD to run the backend) | E merged | Not yet briefed |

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
- **Tests:** while working, only your own. A, C and F add files or touch little: leave the whole suite to CI, and wait for it before saying "done". B, D and E run it once at the end, because they touch shared code. `2>&1 | tail -30`.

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
| `delete` | `ids`: any mix. Relations and sizes on a deleted thing go too; a point that no line, relation or size uses any more goes too |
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

## Brief E. Flutter: change it, and use it (outline)

The manager completes this from what the owner says about D. Known now:
1. Select: tap a line, box select, a list of its sizes and relations. A small mark for each relation; tap the mark, then Delete.
2. Sizes: every kind in "Agreed", tapped and typed; shown on the drawing. Label placement as in the 2D sketcher, but in the view, not on a plane.
3. Relations by hand: pick, and only what fits is offered. `already_implied` says what it is now and offers to replace nothing.
4. Dragging a point: move all that `shared` ties to it, solve on release.
5. Pull, Mirror, Box frame, Split, bend radius, construction.
6. Pick a 3D line wherever a path, an axis or a point is picked: `_togglePathPick` (`part_screen.dart:9190-9225`), `PathRefDto` (C added its 3D line form), `PointRefDto` (`document_api_client.dart:575`), `AxisRefDto` (747), `SelectionEntityKind` (`selection_hit_test.dart:62`).
7. **From D, its step 9:** any plane or flat face as the drawing plane, and catching the part's corners and edges. C's rules can do it: give `Drawing.part` a `PartTargets`, and `setPlane` a picked `SketchPlane`. What is missing is reading them from the part's mesh, and a way to pick a face in `Sketch3DScreen`.
8. **D left ready:** `Sketch3DMode.select` with `pointedLine`, `Drawing.change(steps)` for any edit that is not the cursor's, `Drawing.offersCopies`, and test helpers (`client/test/sketch3d/screen_hand.dart`, `part_hand.dart`, `fake_sketch_http.dart`). `_tryHandleSketch3DTap` in `part_screen.dart` is what turns 3D lines away from the tools.

**The owner's first words on D (25 Dec 2026, questions; not yet a verdict on drawing with it):**
- "Front, right, top names may not make sense." **The drawing planes become XY, YZ and XZ** in every button and sentence, as everywhere else in the app (New Sketch, the tree, gears). The view cube keeps Front, Right and Top: those are views. The names in the file and the API (`front`, `right`, `top`) stay. Change the words in `docs/3d-sketch-cases.json` too, before G copies them.
- "The sketch tab in the part lens start menu doesn't seem to serve a purpose." Right: on the phone New Sketch, 3D Sketch and Plane are also under Features, and Sketch on face is offered when a flat face is selected. **Take the tab out of the Start menu** (`_ribbonTabs`, `part_screen.dart`). The desktop ribbon shares the list: the owner is asked whether it goes there too.
- "Does the 3d sketcher UI match the rest of the tools in the app." Not fully: it has its own top bar and a fixed number pad, where the 2D sketcher has the app bar, round floating buttons and a bar that comes up for each tool. The owner is asked how far to bring it in line.

**If this is more than one PR can hold, split it: 1 to 4, then 5 and 6.**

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

## Not yet briefed

- **G, VR.** Waits for E, because VR follows what the owner settles on the phone. Known: the rules of C in GDScript against the same cases file; the controller tip within reach, the laser beyond; the plane as a glass sheet; new files beside `sketch_session.gd` and `sketch_view.gd`, with small hooks in `table_editor.gd` and `table_tools.gd`.

## Hand-over

**25 Dec 2026, manager.** A, B, C and D are merged. The manager ran D's live test (7 cases) on a real server before merging. F (#562) is merged too. **In flight:** nothing.
**The owner owes:** what they think of D on a phone and with a mouse. **Next:** complete E's brief from their answer, start E (split in two if it is too big), then write G's.
**The owner on merging,** 25 Dec, to the manager: "You are authorised to merge that and all other PRs in the 3d sketch plan".

**To settle later:**
- There is no plane "square to a 3D line at its end" to draw a tube's profile on. A line that starts along an axis can use Front, Right or Top; a sloping one cannot. Ask the owner after D: in E, or left to Fabrications?
- When server processes overlap, numpy's threads get in each other's way: a 300-member edit took 2.7 s instead of 50 ms, and `OPENBLAS_NUM_THREADS=1` cured it (75 ms). For the whole-plan fixes: set it in the Docker image, and check that nothing else slows down.
- An AI plan with a very large frame and every member sized is slow to check (F's review: 298 sized lines 58 s, 118 lines 2.8 s): sizes that say nothing new are dropped one solve at a time. For the whole-plan fixes.

## Whole-plan review

(After the last session.)
