# Fabrications: worker briefs

Written 25 Dec 2026, finished 30 Dec 2026. **Method:** `docs/how-we-build.md`. **Scope:** `docs/fabrications-scope.md`. Evidence: `docs/fabrications-investigation.md`, sections 1.2, 3.3, 4.2 to 4.4, 5 and 6.

**The gate is met.** It was: the 3D sketch merged, reviewed as a whole, and the owner content with it. The owner, 30 Dec 2026: "Sketcher is in, csv import should [be] in too. Some bug fixes are just being reviewed so let's finish the fabrications plan."

## Progress

Base commits: written for DIDSA-CAD `5d2d668`, DIDSA-VR `2ed0675`. For the whole-plan review: the manager records them when the first session starts.

| Session | Work | Model, effort | Why | Repos | Starts when | State, PR |
|---|---|---|---|---|---|---|
| **P** | A plane square to a line, through any point or anywhere along it | Mid-tier, high | Follows a pattern that is there | DIDSA-CAD | At once | |
| **A** | Backend: members and joints as shapes | Strongest, high | The heart of the plan | DIDSA-CAD | At once | |
| **B** | Sections and materials: tables, formulas, API | Mid-tier, high | The answer is settled; care with numbers | DIDSA-CAD | At once | |
| **M** | Only bodies that changed are meshed and sent | Strongest, high | Every part goes through it; a wrong "unchanged" shows an old shape | DIDSA-CAD | P merged (same files) | |
| **C** | Backend: the feature, its choices, files | Strongest, high | A saved format | DIDSA-CAD | A, B and M merged | |
| **L** | Backend: the cut list and bars to buy | Mid-tier, high | The answer is settled and can be checked by hand | DIDSA-CAD | C merged; beside D | |
| **D** | Flutter: section sheet, picking lines, the members | Strongest, high | New picking in `part_screen.dart` | DIDSA-CAD | C merged | |
| **G** | AI plans with fabrications | Mid-tier, high | Follows the `sketch_3d` step | DIDSA-CAD | L merged; beside D | |
| **Stage review** | P to G as one change: `docs/how-we-build.md`, section 7 | Strongest, high | Eleven sessions: one is due at the end of a stage | DIDSA-CAD | D and G merged | |
| **Owner** | **Tries D on devices** | | | | The stage review's fixes merged | |
| **E** | Flutter: joints by tapping, member changes, cut list, CSV, bars to buy | Strongest, high | A new interaction | DIDSA-CAD | The owner has tried D | |
| **F** | The user's own sections, with AI in front | Mid-tier, high | | DIDSA-CAD | E merged | Check the brief against E |
| **H** | VR | Strongest, high | | DIDSA-VR | E merged | Check the brief against E |
| **I** | End caps, gussets, base plates; American and aluminium sections | To be planned | | Both | The owner has used the first release | Not planned |

**P, A and B run side by side.** P is useful on its own, so it does not wait for the rest. **M waits for P** because both change `router.py` and `document_api_client.dart`; **G waits for L** because a plan's dry run gives the cut list. D may run beside L and G, whose files are others.

**A second full review by the manager:** C, because it is a saved format and an API that every later session builds on (`docs/how-we-build.md`, section 5).

**What the manager may do** (start workers, merge) is what the owner says when they start the manager, with the date, written here. The leave given for the 3D sketch was for that plan only.

## Reading as little as possible

The rules are in `docs/how-we-build.md`, section 8. For this plan:
- **Do not read this document whole.** Your start line prints the part you need.
- **Read only the line ranges your brief gives.** They are for `5d2d668`. If a line has moved, `grep -n` the symbol and read as many lines from there. Where a brief gives one line number, read about 60 lines from it.
- **Files too big to read whole,** besides those in `CLAUDE.md` (tokens): `backend/app/document/`: `extrude.py` (55k), `schemas.py` (55k), `models.py` (50k), `native_format.py` (36k), `ai_plan.py` (25k), `graph.py` (17k), `create_plane.py`, `wrap.py` (15k), `ai_plan_schemas.py` (10k). `client/lib/ai/`: `ai_modelling_screen.dart` (53k), `ai_scoping_prompt.dart` (27k), `ai_plan.dart` (19k), `ai_plan_translator.dart` (15k). DIDSA-VR: `table_editor.gd` (53k). `docs/3d-sketch-worker-briefs.md`, `docs/3d-sketch-scope.md`.
- DIDSA-VR: also `docs/status.md` (55k) and `docs/design-table.md` (19k).
- **Tests:** only your own while working. A, B, C, L, G leave the whole suite to CI and wait for it before saying "done". P, M, D, E, F run the app's whole suite once at the end, because they touch shared screens; M the backend's core suite too.

## Facts every worker needs

- Trials: `docs/fabrications-trials/frame_trial.py` (all sections, all joints, corners of 3 to 8) and `server_trial.py` (200 bodies through the server). `fab.py` and `member_cuts.py` are the older ones. Run with `/opt/sdks/micromamba run -n didsa-backend python <script>.py`. Results: investigation, 3.3.
- **Building is quick, the picture is not:** 200 members of 10 pieces build in 0.1 to 0.5 s here; `GET /mesh` then takes about 4 s and 22 MB, every time.
- Outside corner radius of cold formed tube: 2.0 t up to 6 mm thick, 2.5 t up to 10 mm, 3.0 t above. Inside radius = outside less t.
- The app is Y up. Millimetres.
- `_register_solids` (`backend/app/document/extrude.py` 1583) names pieces `#0`, `#1` in order. **Not for members.** A later cut that splits a member does use it: `<feature>#<member>#0`.
- `base_feature_id` (`graph.py` 156) cuts a body id at the first `#`. Some code takes what follows the last `#` for a number (`graph.py` 945; `client/lib/viewport3d/body_naming.dart` 76), so a member id is never only digits.
- **3D sketch lines** (`backend/app/document/sketch_3d.py`): the reference is `SketchOrEdgeRef.sketch_3d_ref` (`models.py` 449 and 538). `line_ends` (231) gives a line corner to corner; `resolved_sketch_3d` (197) the whole solved sketch, bends and construction lines included; `lost_entities` (245) which are gone. A point on a line does not cut it: a chord stays one line. A line id is `[A-Za-z0-9_-]`, up to 64 characters, made by the app, used once in its sketch.
- A feature follows the part **as it was before it**. An edit that would close a ring is refused: `refuse_loop` (`extrude.py` 1518).
- **Where a feature that makes bodies is hooked in on the server:** follow `WrapFeature` with `grep -n "WrapFeature\|wrap_router\|sketch.wrap"` over `backend/app`: `models.py`, `graph.py`, `extrude.py`, `native_format.py`, `router.py` (the response, and the two lists: `_validate_target_body_ids` 2138, `_PATTERN_MIRROR_SOURCE_FEATURE_TYPES` 2533), `schemas.py` (the class and the union at 3468), `main.py`. In the app: the files of commit `9881f98` (`git show --stat 9881f98`).
- Materials: a material on a body is `MaterialAssignment` (id, name, density) in `Part.body_material_assignments`; `Part.resolve_material` (`models.py` 3587) is the one rule. The library itself is in the app (`client/lib/materials/`).
- The kernel can crash the server in some operations: `offset_process.py` runs those in a process of their own.

## Agreed between sessions

**A section** (what the catalogue answers, and what a feature stores):

```
{key, family, name: "SHS 50x50x3", standard, shape, dims: {...}, source: "catalogue" | "typed" | "own", outline: null}
```

| `shape` | `dims` (mm) |
|---|---|
| `tube_rect` | `h, b, t, ro, ri` |
| `tube_round` | `d, t` |
| `angle` | `h, b, t, r1, r2` |
| `channel` | `h, b, tw, tf, r1, r2, slope` (slope 0 for parallel flanges) |
| `beam` | `h, b, tw, tf, r, slope` (slope 0 for parallel flanges) |
| `tee` | `h, b, tw, tf, r` |
| `bar_round`; `bar_rect` | `d`; `h, b` (flat and square) |
| `own` | none; `outline` holds its loops of lines and arcs |

Section axes: `x` right along `b`, `y` up along `h`, 0,0 in the middle of the bounding box. **Where the line runs** (`anchor`): `1` to `9` as a phone keypad laid over the bounding box (1 top left, 5 the middle, the default), `centroid`, or for an `own` section `origin`: where the origin of its sketch was (`outline: {loops, origin}`).

**Catalogue API:** `GET /document/sections` gives `{families: [{id, name, region, standard, source, shape, sizes: [{name, dims, kg_m, common}]}]}`. `POST /document/sections/outline {shape, dims}` gives `{loops, area_mm2, centroid, kg_m_steel, anchors}`, or 422 `invalid_section` with `reason`.

**Joints.** A meeting is a set of member ends: `"<member>:a"`, `"<member>:b"` (the line's start, its end) and `"<member>:on"` (somewhere along it).

| Kind | What it does | Possible at | Extra |
|---|---|---|---|
| `mitre` | Cut on the plane between each two | Ends only, two or more | |
| `through` | The first runs on to the far side of the widest of the others and is cut square there; the next is cut back against it, and so on | Ends, two or more; a crossing | `order`: member ids |
| `flat` | Cut to the face it lands on | An end on a member | |
| `cope` | Cut to the shape it lands on | An end on a member | |
| `bend` | One bent piece | Two ends, same section, turned alike | `radius` of the middle line; null = the sketch's |
| `open` | Left as they are, square at the point | Everywhere | |

Each has `gap` (mm, null = the frame's).

**Defaults,** when nothing was chosen:
- Two ends: `bend` if the 3D sketch has a bend there; else `mitre` if the sections are the same and turned alike; else `through`, the bigger first. In one line with each other: a square cut at the point.
- Three or more ends: `through`; the order is upright, then bigger, then longer, then the one added first.
- An end on a member: `flat` when the whole end lands on one flat face, else `cope`. Several ends at one place are also cut back against each other, in the same order.
- A crossing: `through`, bigger first; the other becomes two pieces.

**A choice stays with its ends.** At each rebuild a meeting takes the choice that shares the most ends with it (two at least). Ends it does not name go last. A kind that is no longer possible gives way to the default, with a warning.

**Member ids.** A sketch line: `m` and the first 12 hex digits of SHA-1 over `"<sketch feature id>/<line id>"`. A body edge: `m` and 12 random hex digits, given once by the server and stored in its source. The second piece of a member cut in two at a crossing is `<id>_2`, and so on from the line's start; choices are stored under the id without `_2`. **A bent piece** is one body with the id of its first line; the answer lists all its lines in `line_ids`, and choices made for the others still count at their ends. One line is one member of a fabrication; taken twice, the later source wins.

**A fabrication's state** (stored in the feature, and what the API takes and gives):

```
{sections: [{key: "s1", section: <a section, above>, material: MaterialAssignment | null}],
 sources:  [{id, section: "s1", line: <SketchOrEdgeRef>, member_id: null | "m..." (body edges)} |
            {id, section: "s1", sketch_feature_id, except: [<line id>, ...]}],      # a whole sketch, 2D or 3D
 members:  {"m...": {section: null | "s2", up: [x, y, z], turn: 0, mirror: false, anchor: 5 | "centroid" | "origin", shift: [0, 0]}},
 joints:   [{ends: ["m...:a", "m...:b"], kind, order, radius, gap}],
 gap: 0}
```

`members` always has an entry with its `up` for every member the server has built, and else only what was changed. Construction lines are never members. `turn` in degrees, `shift` in mm along the section's own axes.

**The API** (`/document/parts/{part_id}/...`)

| Call | |
|---|---|
| `POST fabrication-features {state}` | 201 and an answer. Takes `insert_before`, as others do |
| `GET fabrication-features/{id}` | An answer |
| `PUT fabrication-features/{id}/state {state, dry_run: false}` | An answer. The whole state every time: that is also how Undo works |
| `POST fabrication-features/{id}/joint-options {ends}` | `[{kind, order, radius, chosen, warnings, bodies: [{member_id, mesh}]}]`, that corner only |
| `POST cut-list {stock_mm: 6000, by_section: {"<name>": [6100, 7500]}, kerf_mm: 3, trim_mm: 0}` | `{items, bars, totals: {mass_kg, length_mm, bars, least_bars}, not_counted}`, over every fabrication of the part |
| `POST cut-list.csv` | The same, as a file |

**An answer:** `{id, state, members: [{id, line_ids, body_id, source_id, section, start, end, up, length_mm, mass_kg, item, ends: [{angle_deg, plane_deg, cut: "square" | "mitre" | "cope"}, ...]}], joints: [{ends, at, kind, order, radius, gap, chosen, possible: [kinds]}], warnings: [{code, message, member_ids, ends}]}`. `length_mm` is tip to tip, for a bent member along its middle line. `angle_deg` is how far the cut is from square, `plane_deg` which way it leans round the member. `item` is its number in the cut list.

**A cut list item:** `{item, quantity, section, standard, material, length_mm, ends, mass_each_kg, mass_total_kg, body_ids, handed}`. Pieces are the same when section, material, length (to 0.1 mm) and both cuts are, whichever way round. **A bar:** `{section, material, stock_mm, quantity, pieces: [{item, length_mm}], offcut_mm}`.

**Refusals (422 `type`):** `no_lines`, `not_a_straight_line`, `line_missing`, `invalid_section` (with `reason`), `invalid_joint` (with `reason`), `depends_on_this_feature`. **Warnings:** `line_lost` (its member is left out, the frame stays), `shorter_than_section`, `joint_fell_back`, `walls_do_not_meet` (a mitre of unequal tubes), `sharp_corner` (under 20 degrees, a very long point), `member_touches_nothing`, `bend_too_tight`.

**`api_features`:** `plane.square_to_line` (P), `sections` (B), `mesh.changed` (M), `fabrications` (C), `cut_list` (L), `ai_plan.fabrication` (G).

**A mesh by its key** (M): every body in a mesh answer has `mesh_key`. `POST /document/parts/{part_id}/mesh {the options GET takes, known: [mesh_key, ...]}` answers like `GET`, but a body whose key is in `known` comes with `mesh: null`.

## Brief P. A plane square to a line, anywhere along it

**Goal.** One tool: a plane square to a line, through a point or at a place along the line, that follows the line and can be opened again. Decision D7. **Not yours:** anything about sections or members; VR's tool (H).

**Read:** nothing else.

**Where**

| File | Lines |
|---|---|
| `backend/app/document/create_plane.py` | `resolve_normal_to_curve_feature_at_parameter_from_bodies` 1160 to `resolve_create_plane` 1290 |
| `models.py` | `PlaneType` 362, `CreatePlaneFeature` 623 (fields from 690) |
| `router.py` | `_create_plane_feature_response` 998, `_validate_create_plane_payload` 3583, create and update 8118-8335 |
| `schemas.py`, `native_format.py`, `graph.py` | `CreatePlaneFeatureCreate` 949; 1609 and 2053; `_create_plane_dependencies` 1139 |
| `curve.py`, `plane_geometry.py`, `sweep.py` | `point_and_tangent_at_fraction` 118; `plane_square_to` 473; `_resolve_path_segment` 367 |
| `client/lib/viewport3d/create_plane_panel.dart` | whole (2k tokens) |
| `client/lib/viewport3d/selection_actions.dart` | 111-260 |
| `client/lib/viewport3d/part_screen.dart` | `_onCreatePlaneTapped` 23194; `_openCreatePlanePanel` 23410; for edit 23540-23690 |
| `client/lib/api/document_api_client.dart` | `createCreatePlaneFeature` 6099, `updateCreatePlaneFeature` 6144 |

**Build**
1. Server: plane type `square_to_line`, with `along: SketchOrEdgeRef` (a line, arc or spline of a 2D sketch, a line of a 3D sketch, a body edge, a curve feature) and exactly one of `through: PointRef`, `at_fraction` (0 to 1, by length) or `at_distance` (mm); `from_end: bool` counts from the other end. The older types stay as they are for saved files.
2. The plane's origin is on the line: at the place asked for, or where the square through the point meets the line (for a straight line, also beyond its ends; for a curve, the nearest place, refused with `point_not_square_to_curve` if that is one of its ends). **A round profile drawn on the origin is then round the line.**
3. `at_distance` beyond the line: 422 `outside_line` with the line's length. The answer always has the line's length, and the fraction and distance in use. If the line gets shorter later than a stored distance, the plane stays at its end, with a warning.
4. Stored, in the file, in the graph (`along` and `through`), refused in a ring (`refuse_loop`), lost references shown as for other planes. `api_features`: `plane.square_to_line`.
5. App: **a line or an edge picked alone offers Create Plane**; with a point as well, it goes through the point. All of these make the new type when the server lists it, and what they made before when it does not. "Three points" and the others stay.
6. The panel, "Square to a line": Start, Middle, End; a slider; a number with a `%` / `mm` switch; "From the other end". The plane moves as you change it. With a point: "Through the point", and a way to let go of it.
7. **Opening it again** shows where it is and changes it. The same for a plane on a Helix or Intersection curve, which cannot be opened today (`part_screen.dart` 23547).
8. `docs/3d-sketch-scope.md`: one line where planes are named.

**Tests:** `backend/tests/test_create_plane_square_to_line.py`: each kind of line; 0, 25, 50, 100% and in mm, from both ends; a point on, beside and beyond the line; an arc by length; the sketch edited, then the line deleted; a file saved and read; a tube swept along a sloping 3D line from a profile drawn at 50% is round (its volume, by hand). App: `create_plane_panel_test.dart`, `selection_actions_test.dart`, and a few in `part_screen_test.dart`.

**Done when:** the tests and CI pass, and the PR has pictures of the panel at 390 x 844 and on a desktop window.

**Say what you could not verify.**

## Brief A. Backend: members and joints as shapes

**Goal.** A module that turns lines, sections and joint choices into clean solids, fast enough. **Not yours:** the feature, the API, files (C); section tables (B: use the shapes above with your own few sizes).

**Read:** the scope, sections 4 and 5; the investigation, 3.3 and 4.2 (print each by its heading: `awk '/^### /{p=/^### (3.3|4.2)/} p' docs/fabrications-investigation.md`); `docs/fabrications-trials/frame_trial.py` (149 lines).

**The gate is met** for building (Facts; investigation, 3.3). **Yours to keep to:** 200 members of 10 different pieces in under 1 s here; one joint changed in under 0.2 s; 8 members at a corner in an order in under 1 s (the trial's way takes 1.5 to 6 s: cut one at a time, nearest first, and leave out those that do not reach). If one is missed by more than three times, stop and ask.

**Where to look** (`backend/app/document/`): `boolean.py` (98 lines); `sweep.py` `_sweep_wire` 222 (80 lines), for bent members; `sketch_3d.py` `path_segments` 273 to `_bent` 345, how a bend's arc is made; `offset_process.py` (124 lines), only if something crashes the kernel.

**Build** (`backend/app/fabrication/`)
1. `section_shape.py`: an outline and a face for every shape in "Agreed", as corners with a radius each (`frame_trial.py` `wire`, `face`, `grown`); area and centroid by formula **and** by the kernel, which must agree.
2. `placement.py`: a member's frame from its line, `up`, turn, mirror and `anchor`. `up` is chosen once (scope, section 4) and given back to be stored.
3. `meetings.py`: which ends meet, which end lands on the middle of a member, which members cross. Pure geometry with one tolerance (0.01 mm), no kernel.
4. `joints.py`: from a meeting and a choice to cuts, with the defaults and rules under "Joints" in Agreed.
   - A mitre is one plane between each two members, cut **one at a time, nearest neighbour first**.
   - `through`, `flat` and `cope`: cut by the other member's outline (a tube's filled, an open section's as it is) grown by the gap. Keep the piece nearest the far end, so that nothing stays inside the other tube.
   - A half space is a block of a sensible size, never an endless one.
5. `build.py`: identical pieces are found **before** building, from section, length and cuts in the member's own frame, mirror images kept apart. Build once, place many times with `Moved`, so that the copies share one shape (M relies on it). A cache by that key, with a limit.
6. Bent members: a run of lines with a radius becomes one piece, with its true length along the centre line.
7. For each piece: length, the angle at each end, volume and mass, and whether both ends are plain cuts.
8. Checks: valid, one solid, touches a neighbour at each joint. A joint that fails falls back to a flat cut with a warning. (Overlap is for the tests: it costs seconds.)
9. `options.py`: for one meeting, every kind that is possible there, each with the shapes of that corner only (members cut off 3 section heights away), for C's `joint-options`.

**Tests:** `backend/tests/test_fabrication_shapes.py`, `test_fabrication_joints.py`: volumes by hand for every shape and joint; no two members overlap, joined ones touch, and **each has the length worked out by hand** (a cut on the wrong diagonal passes the overlap test: it happened in the trials); unequal tubes mitred warn when their walls do not meet; each frame of the investigation's 4.1 built in square and in round tube; a member turned, mirrored and on each anchor; the pieces of a table are found to be alike.

**Done when:** the three speeds are met and written into the investigation, 3.3, and the tests and CI pass.

**Say what you could not verify,** the Pi above all: give the owner one command to time it there.

## Brief B. Sections and materials

**Goal.** The catalogue, its API, and the materials. **Not yours:** 3D shapes (A), any sheet in the app (D).

**Read:** the investigation, section 6 (print it by its heading).

**Where:** `backend/app/main.py` 80 (`API_FEATURES`); `backend/app/document/wrap_routes.py` (98 lines: how a separate routes file is laid out, and how `router.py` includes it at 11568); `client/lib/materials/`: `material_seed_data.dart` (83 lines), `material.dart` (121), `material_store.dart` (103).

**Build**
1. `backend/app/sections/`: one data file for each family, with standard, edition and the sources used. The first group of section 6: square, rectangular and round tube (cold formed; hot finished kept apart), angles, PFC, UPE, UPN, IPE, HEA, HEB, UB, UC, flat, round, square, tee.
2. **Take the dimensions from the standards' or stockists' tables. Do not copy another program's data file, and do not write a number from memory.** Two sources for each family. If a source cannot be reached from the session, say which and leave the family out: no guessed table. **Find this out first.** If more than two families have no source, stop and tell the owner, who can attach a stockist's table.
3. A test that works out area and kg/m from the dimensions and compares them with the published kg/m: within 1%, or listed with the reason.
4. `common: true` on the sizes stockists really keep, so that the app can show those first.
5. The two calls in "Agreed". Typed sizes are checked: a wall that fits, radii that fit. **The outline comes from A's `section_shape.py`:** if A has not merged, leave the second call for a small PR after it, and tell the manager.
6. Materials (`MaterialAssignment` is only an id, a name and a density: strengths stay in the app's library): the list in section 6, with density, and strengths from a named source. **An installed app gets the missing built-in ones once,** and never changes one the user edited or brings back one they deleted.
7. Which materials each family is sold in.
8. `api_features`: `sections`.

**Tests:** `backend/tests/test_sections.py`; `client/test/` for the materials: a new install, an old install with edits, an old install with a deleted one.

**Done when:** the tests pass, and the PR has a table of families, sizes and sources.

**Say what you could not verify.**

## Brief M. Only bodies that changed are meshed and sent

**Goal.** After a change, the server meshes and sends only the bodies whose shape changed. It helps every part with many bodies. **Not yours:** fabrications; the assembly mesh and VR's glb (say what you see there).

**Read:** the investigation, 3.3, "Tried on 30 Dec 2026"; `docs/fabrications-trials/server_trial.py`.

**Where**

| File | Lines |
|---|---|
| `backend/app/document/router.py` | `get_part_mesh` 10285 (its code from 10385), `_mesh_vertex_data` 2078 |
| `backend/app/document/mesh.py` | `tessellate_shape` 61-300 |
| `backend/app/document/body_cache.py` | 100-250: which snapshots keep a shape alive |
| `backend/app/document/schemas.py` | `BodyMeshResponse` 3560 |
| `client/lib/api/document_api_client.dart` | `BodyMeshDto` 1937, `getPartMesh` 6454 |
| `client/lib/viewport3d/part_screen.dart` | `_refreshMesh` 15537; the other eight calls of `getPartMesh` need no change |

**Build**
1. `backend/app/document/mesh_cache.py`: mesh data kept by shape, quality and place. Two bodies that are one shape in two places (`IsPartner`) are meshed once; the numbers are then moved. **An entry holds its shape,** so that a freed one's address is never taken for it. A limit by size, oldest out first; safe with two requests at once.
2. `mesh_key` for each body: an opaque text, different whenever anything in `mesh` would differ, and never used again after a restart of the server.
3. `POST .../mesh` as in "Agreed". `GET` gives the same as today, with `mesh_key` added, and uses the cache too.
4. The app's `getPartMesh` keeps the last mesh of each key and asks by `POST` when the server lists `mesh.changed`. **Its callers see no difference,** except that an unchanged body is the very same object: use that so the viewport does not rebuild it.
5. The app keeps only the keys in its last answers; a new server, part or document starts empty.
6. `server_trial.py` again, and with one body of 200 changed. **Aim here: under 0.3 s and under 200 KB.** Also a part with one large imported body, which must not get slower.

**Tests:** `backend/tests/test_mesh_cache.py`: for a mix of parts from the existing tests, the cached answer equals the fresh one, field by field; the same shape in two places, turned and mirrored; two qualities; a body changed, hidden, deleted, then undone; two requests at once. App: `client/test/` for the client's side, with a server that lists the feature and one that does not.

**Done when:** the aim is met, the numbers are in the investigation, 3.3, and the tests and CI pass.

**Say what you could not verify,** the Pi above all: give the owner one command to time it there.

## Brief C. The feature and files

**Goal.** `FabricationFeature` with everything under "Agreed" but the lists: made, changed, followed and saved. **Not yours:** shapes (A), tables (B), the cut list and `item` numbers (L; `item` is null until then), any screen.

**Read:** the scope, section 4; A's modules' docstrings (`backend/app/fabrication/`); `docs/3d-sketch-scope.md`, only lines 107-116 ("As built (brief B)").

**Where** (`backend/app/document/`)

| File | Lines |
|---|---|
| `wrap_routes.py` | whole (98 lines): the shape of a routes file |
| `sketch_3d_routes.py` | 130-260 and 315-400: "the part as it was before", `insert_before`, dry run, putting a state back |
| `sketch_3d.py` | 188-345 |
| `extrude.py` | `_apply_feature_to_bodies_impl` 2337 (its Wrap branch 3209-3230), `_record_feature_warnings` 2298, `refuse_loop` 1518 |
| `graph.py` | `_sketch_or_edge_ref_dependency` 440, the Wrap branch 780 |
| `native_format.py` | `_sketch_3d_to_dict` 1423-1476, `_sketch_or_edge_ref_to_dict` 1137; Wrap 1870 and 2311 |
| `subshape_identity.py`, `reference_history.py` | `find_refs` 152 to `put_back_ref_identity` 195; nothing in the second unless a body edge as a source needs it |
| `models.py` | `resolve_material` 3587 |
| `step_export.py` | 161-235: the name of each body |

**Build**
1. `backend/app/fabrication/state.py`: the state as dataclasses, its checks, and the file form. Sections and sizes are copied in. A file without the feature is written as before.
2. `backend/app/document/fabrication.py`: sources to lines (2D sketch through its basis, 3D sketch, straight body edge, whole sketches), member ids, `up` chosen once, then A's build. Lines of one sketch are read once, not once each.
3. Hook the feature in everywhere Wrap is (Facts). It makes bodies `<feature>#<member id>`; it may be cut, mirrored, patterned, and its bodies merged, hidden and given a material. **A member lost with its line leaves the others alone,** with a warning.
4. `up` and body-edge ids are written into the stored state when a feature is made or changed, never during a rebuild. A new line in a whole sketch gets its default `up` in the rebuild, the same every time, and it is stored at the next change.
5. The calls in "Agreed", with the refusals and warnings there. `dry_run` changes nothing. A state put back (Undo) gives the same answer, body ids included.
6. `resolve_material`: the body's own, then its section's material, then the part's. Masses, STEP and the slicer already go through it: check.
7. Names: each `BodyMeshResponse` gets `name` (null for other features), "SHS 50x50x3" (L puts the item number in front); the STEP export uses it.
8. `api_features`: `fabrications`.

**Tests:** `backend/tests/test_fabrication_feature.py`:
- A table, a portal frame and a support frame made through the API from a 3D sketch; the same from 2D sketches; mixed with a body edge.
- Add, move, split and delete lines in the sketch: ids, choices and `up` stay. A leg leaned over by 1 and by 40 degrees does not turn.
- A fourth member joins a corner with a choice, and one leaves it.
- Undo to every earlier state is exact; a file saved and read gives the same bodies and lengths.
- A hole through a member, a fillet on it, a mirror of the frame; deleting the sketch; a ring refused.
- 200 members: a change of one joint, end to end, with M in place. **Aim: under 1 s here.**

**Done when:** the tests and CI pass, and `docs/fabrications-scope.md` has a section "As built (C)" with what differs from "Agreed".

**Say what you could not verify.**

## Brief L. The cut list and bars to buy

**Goal.** What to saw and what to buy, from the fabrications of a part. **Not yours:** the feature's state or its bodies (C), any screen (E).

**Read:** the scope, "As built (C)".

**Where:** `backend/app/fabrication/build.py` (A's: how alike pieces are found, and the length and angles of each); `backend/app/document/fabrication.py` (C's: its answer, and where `name` is given to a body); `backend/app/document/measure.py` `mass_properties` 684.

**Build**
1. `backend/app/fabrication/cut_list.py`: items as in "Agreed", numbered by section, then the longest first, and the same every time for the same frame. Alike whichever way round they lie; a left and a right hand are two items, marked `handed`.
2. `item` in C's answer, and in front of a body's name: "1 SHS 50x50x3".
3. Bars by best fit, longest first, over all the stock lengths given for that section, with saw width and end trim. A piece longer than any bar is listed as such, not dropped. `least_bars` is how few it could be at the very least.
4. `not_counted`: bodies made from members by Mirror or Pattern, by feature, with how many.
5. The two calls. CSV: commas, quotes where needed, UTF-8 with a mark so that Excel reads it; angles and lengths to 0.1. A name that starts with `=`, `+`, `-` or `@` is written so that a spreadsheet does not run it.
6. `api_features`: `cut_list`.

**Tests:** `backend/tests/test_fabrication_cut_list.py`: a table by hand (items, lengths, masses); pieces turned end for end; angles of both hands; a bent piece; two fabrications in one part; bars worked out by hand, a piece too long, two stock lengths; no fabrication at all; a mirrored frame.

**Done when:** the tests and CI pass.

**Say what you could not verify.**

## Brief D. Flutter: sections, lines, members

**Goal.** From a sketch to a frame on a phone and on a desktop: pick a section, tap lines, see members with their joints. **Not yours:** changing joints and members, lists (E); own sections (F).

**Read:** the scope, section 2; the investigation, 4.2; `docs/flutter-widget-test-lessons.md` before writing tests; C's "As built" in the scope.

**Where** (`client/lib/`)

| File | Lines |
|---|---|
| `viewport3d/wrap_tool.dart`, `wrap_panel.dart` | whole (200 and 214 lines): a tool whose state is outside `part_screen.dart`. **Do the same** |
| `viewport3d/part_screen.dart` | Wrap's run 22165-22410; how 2D lines, 3D lines and edges are picked for a path 8968-9000, 9150-9225, 9309-9400; `_anyToolOpen` 18822, `_toolTakes3D` 18830; `_startSketch3D` 18713; `_onBodyLongPress` 20314; `_bodyNames` 1487; the panel slot 36505; the Start menu 33030-33140 |
| `viewport3d/feature_picker_sheet.dart` | 195-215 (`needs:`) |
| `viewport3d/feature_tree_helpers.dart` | 20-110 and 222 |
| `viewport3d/body_naming.dart` | whole (80 lines) |
| `api/sketch_3d_api.dart` | whole (238 lines): the pattern for an API client in its own file |
| `materials/material_picker_sheet.dart` | 1-60 |

**Build** (new code in `client/lib/fabrication/` and `client/lib/api/fabrication_api.dart`)
1. The API client and the state's classes, read and written exactly; unknown fields are kept.
2. **The section sheet:** recent and favourites (kept in the app's preferences) first; then family, then size, the common ones first, a search ("50x50x3" finds it); a drawing to scale with its sizes; kg/m and material; "Type a size" with the same drawing. The materials offered are those the family is sold in, then the library.
3. **"Fabrication" in Add, Features,** under Sketch-based, only when the server lists `fabrications`. Searching "weldment" or "frame" finds it. Also in the long-press menu of a 2D or 3D sketch: takes the whole sketch.
4. **Opening:** the section sheet first (last used is chosen, one tap goes on); then the panel, small, at the bottom: the section, how many members, Whole sketch, Undo, Redo, Done, Cancel.
5. **Tap a line to add a member, tap it again to take it out.** Lines of 3D and 2D sketches and straight body edges. Box select adds. What the cursor would take lights up, as in the other pickers. Tapping a member's line works through the member. An arc says why not.
6. The feature is made with the first line and changed with each tap; taps while the server works are gathered into the next change; the newest state always wins. Members appear at once.
7. **Another section in the same frame:** change the section in the panel and go on tapping: the lines tapped next get it.
8. Cancel puts everything back; closing the app half way leaves a frame that opens. **Open again** from the tree to go on. A lost line shows in the panel with "Take out".
9. **Names:** members by the server's `name`, in the tree, the pickers, measure and the materials. In the tree a fabrication's bodies are one group that opens, with their number.
10. A frame of 200 members stays smooth to orbit: measure the time of a frame, and what a tap costs.

**Tests:** `client/test/fabrication/`: state round trip against answers recorded from the real server; the sheet; add and take out, fast taps with a slow server, Undo and Redo, Cancel, open again; an old server; names. A few in `part_screen_test.dart`. Then once against a real server: a table drawn in a 3D sketch and turned into a frame.

**Done when:** the tests and CI pass; the PR has pictures of each step at 390 x 844 and on a desktop window, light and dark; the scope has "As built (D)"; and the hand-over has a short list for the owner's try-out.

**Say what you could not verify.**

## Brief G. AI plans with fabrications

**Goal.** The assistant plans a frame with real sections: a `sketch_3d` step, then a `fabrication` step. **Not yours:** the AI drawing a section (F).

**Read:** the investigation, section 5.

**Where**

| File | Lines |
|---|---|
| `backend/app/document/ai_plan.py` | `_Resolved` 270-296, `_path_ref` 1011, `_handle_sketch_3d` 1044, `_HANDLERS` 1927, `_BODY_PRODUCING_KINDS` 197 and its uses to 525 |
| `backend/app/document/ai_plan_schemas.py` | 225-275, the union 826 |
| `backend/app/document/ai_plan_sketch_3d.py` | whole (4k tokens) |
| `backend/app/document/sketch_3d_routes.py` | 264-277: a feature made straight from a plan's step |
| `client/lib/ai/ai_plan.dart` | 610-640, 1187-1270 |
| `client/lib/ai/ai_plan_translator.dart` | 225-245, 335-350, 790-800, 1250-1265 |
| `client/lib/ai/ai_scoping_prompt.dart` | 365-440, 970-1005 |
| `client/lib/ai/ai_tool_groups.dart`, `ai_plan_features.dart`, `ai_prompt_addons.dart` | 40-75; whole (80 lines); 55-75 |
| `client/lib/ai/ai_existing_part_summary.dart` | 50-160 |

**Build**
1. The step: `{local_id, kind: "fabrication", sketch: "<sketch_3d id>" , members: [{lines: "all" | ["<name>-<name>", ...], section: "SHS 50x50x3", material: "S275", turn: 0}], joints: [{at: "<point name>", type: "mitre" | "through" | ..., order: [lines], radius}], gap: 0}`. Later members win, so "all" and then exceptions reads well.
2. **A size that does not exist is not made up:** the step fails with `unknown_section` and the five nearest real names; the existing retry uses that. The same for a material and a point name.
3. The dry run reports: members, total mass, loose ends, C's warnings, and the cut list in short (L).
4. A member can be used later as a body: `<local_id>/<name>-<name>` where a body is asked for. The bare id where one body is wanted is refused with that hint.
5. The route that makes the feature from the step, as for `sketch_3d`, and the app's side: read, summary, translate, `requiredApiFeatures`.
6. The prompt: the step, one short example (a table), and the families with their common sizes, taken from `GET /document/sections`, **only when the Fabrications context or tool group is on.** Tell it to give sections their proper use and to ask when loads matter: it does not check strength.
7. The "Weldments" context becomes "Fabrications", keeping its key; it no longer says there is no such feature. With an older server the old text stays.
8. An existing part's summary names a fabrication's sections, members and total mass.

**Tests:** `backend/tests/test_ai_plan_fabrication.py`, `client/test/ai_plan_fabrication_test.dart`, following the `sketch_3d` ones; an external zip with a frame; an old server.

**Done when:** the tests and CI pass, and a plan for a table and one for a portal frame build on a real server with no warnings.

**Say what you could not verify:** above all how well a model writes these steps, unless a key was at hand (`tools/ai_eval`).

## Brief E. Flutter: joints, members, lists

**Goal.** Every joint and every member can be changed by tapping it; the cut list and the bars to buy. **Not yours:** own sections (F).

**Read:** the investigation, 4.2; what the owner said after trying D (Hand-over); D's "As built" in the scope.

**Where:** `client/lib/fabrication/` (D's; read what you change). `client/lib/viewport3d/part_viewport.dart`: `worldToScreen` and the overlay 8700-8730, `_OriginMarkerPainter` 9134. `client/lib/viewport3d/loft_seam_overlay.dart` (whole): markers over the part that can be tapped. `client/lib/materials/materials_manager_screen.dart` 85-125: saving a CSV file.

**Build**
1. **Dots at the joints** while the fabrication is open, a size a finger can hit, thinned out when the frame is small on the screen; a warning's dot has its own shape as well as colour.
2. **Tap a dot:** a sheet with a picture of that very corner for each kind that is possible (`joint-options`), the present one marked. A tap applies it at once and the sheet stays. The pictures are drawn by the app's own renderer, all from the side the user is looking from.
3. Below them, only what the kind needs: the order as a short list to drag, the radius, the gap. **"Same for the others like this"** with how many: same sections, same number of ends, same angles to a degree.
4. **Tap a member:** its size with `<` and `>` (the next one down or up in its family), another section, turn by 90 or by typing, mirror for angles and channels, the nine-point grid and "centroid", take out. Several at once with box select.
5. Both also from the tree and with the mouse and keyboard: arrows go through the choices, Esc closes. The same words as the 3D sketch.
6. **Cut list:** a page from the panel and from the part's menu, always up to date; tapping a row lights up its members and the other way round; totals; members not counted are said. CSV through the usual save dialog.
7. **Bars to buy:** stock lengths for each section, saw width, end trim, all remembered in the app; each bar drawn to scale with its pieces and the offcut.
8. Undo and Redo cover all of it.

**Tests:** `client/test/fabrication/`: each of the above with recorded answers; "like this" on a table (4 corners, then 8); a slow server; phone and desktop sizes. Then once against a real server.

**Done when:** the tests and CI pass, the PR has pictures of each sheet at 390 x 844 and on a desktop window, light and dark, and the scope says what differs.

**Say what you could not verify.**

## Brief F. The user's own sections

**Goal.** Any closed 2D sketch can be a section, kept for other parts; AI can draw it from words or a picture. **The manager checks this brief against D and E before it starts. Not yours:** sections drawn in VR, a shared library on the server.

**Read:** the investigation, 4.4.

**Where:** D's section sheet; `backend/app/fabrication/section_shape.py` (`own`); `backend/app/document/wrap_routes.py` 20-40 for how a sketch's closed shapes are asked for; `client/lib/materials/material_store.dart` (whole, 103 lines) as the pattern for a library kept in the app; how the AI screen hands a job to an outside assistant: `grep -n "external" client/lib/ai/ai_modelling_screen.dart`.

**Build**
1. Server: `POST /document/sections/from-sketch {part_id, sketch_feature_id}` gives a section of shape `own` (loops of lines and arcs, moved so that 0,0 is the middle of the bounding box, and where the sketch's origin then is), its area, centroid and kg/m. One outside loop, holes inside; a spline is turned into arcs within 0.01 mm. Refusals with reasons.
2. App: "Use as a section" on a closed sketch: name, family "My sections", material. Kept in the app, exported and imported as a file, and copied into each fabrication as every section is: deleting it from the library changes no part.
3. A mitre, a cope and the cut list of an own section work as for the others: tests with a T-slot shape and a lopsided one.
4. **AI:** "Describe or show a section" in the sheet: words, a picture or a data sheet go to the provider, or out by the hand-off, whichever the user has set up; back comes a plan with one 2D sketch. **The user sees it with its sizes and says yes** before it is kept. It is marked as drawn by AI until they have checked it.
5. If there is no provider set up, say so and offer the hand-off.

**Tests:** backend and app, for each step; the AI step with a recorded answer.

**Done when:** the tests and CI pass. **Say what you could not verify.**

## Brief H. VR

**Goal.** The same feature on the design table and at true size in the room. **The manager checks this brief against E before it starts, and splits it in two (table; room and lists) if it is more than one PR. Not yours:** own sections (they are shown and can be used, not made here); any change to DIDSA-CAD.

**Read:** DIDSA-VR `CLAUDE.md`; `docs/design-table.md`, only 369-398 ("The 3D sketch") and 504-513 (the tools of Phase 6); the investigation, 4.2; C's and E's "As built" in the scope.

**Where** (DIDSA-VR `2ed0675`, `scripts/design_table/`): `features/sweep_tool.gd` and `features/feature_tool.gd` (1k tokens each: a tool that takes lines); `sketch3d/as_picks.gd` (3D sketch lines as picks); `features/feature_tools.gd` (30 lines); `table_tools.gd` 23-83 (groups and tools); `feature_preview.gd`; `cad_api.gd` (2k). In `table_editor.gd` only what these lead to.

**Build**
1. **First, a measurement:** 200 members on the table and in the world: how the shape arrives (glb), how long a change takes, and the frame rate in the render tests. Tell the owner the numbers.
2. The API and the state in `scripts/design_table/fabrication/`, checked against the same recorded answers as the app's tests (copy the file, as `sketch3d_cases` does).
3. The tool on the deck: section window (recent, family, size, drawing), lasering lines in and out, whole sketch, Done.
4. Dots at the joints; a joint's kinds as small models of that corner on the table, picked by laser; member changes from the panel.
5. The cut list as a window.
6. **At true size:** the frame in the room follows each change; tapping a joint there opens the same choices.
7. The plane square to a line (P): the table's Create Plane shows planes made that way, and makes them with a slider.
8. Guests in a live session see the frame and change nothing.

**Tests:** headless as the 3D sketch's, live-backend tests in `tests/e2e_ci_list.txt`, a render test with pictures of the table and the room.

**Done when:** the tests and CI pass. **Say what you could not verify:** nothing here was seen in a headset.

## Not yet briefed

- **I, end caps, gussets, base plates; American and aluminium sections:** waits for the owner to have used the first release. Caps, gussets and plates are bodies of the same feature with ids of their own, so the state gets a list `extras`; nothing before it needs to change.

## Hand-over

**30 Dec 2026, planner to manager.** Every session but I has a brief. Checked against `5d2d668`: every file, symbol and line named. The joints and the speed were tried (investigation, 3.3). **In flight:** nothing.
P, A and B can start at once (CAD PR #603, which P waited for, is merged).
**The owner owes:** what the manager may do by itself (Progress); the devices after D. The planner's own choices were accepted (30 Dec).
**Ask the owner to try after D:** a table drawn from nothing in a 3D sketch; a portal frame of beams; a handrail with bends; on the phone and with a mouse.

## Whole-plan review

(After the last session.) Review what is new in both repos since the base commits, then check against the scope, and above all: a file saved by each session's version still opens; Undo over a long run of mixed changes; a frame of 200 members on the Pi.
