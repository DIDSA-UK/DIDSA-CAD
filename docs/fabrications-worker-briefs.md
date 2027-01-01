# Fabrications: worker briefs

Written 25 Dec 2026, finished 30 Dec 2026. **Method:** `docs/how-we-build.md`. **Scope:** `docs/fabrications-scope.md`. Evidence: `docs/fabrications-investigation.md`, sections 1.2, 3.3, 4.2 to 4.4, 5 and 6.

**The gate is met.** It was: the 3D sketch merged, reviewed as a whole, and the owner content with it. The owner, 30 Dec 2026: "Sketcher is in, csv import should [be] in too. Some bug fixes are just being reviewed so let's finish the fabrications plan."

## Progress

Base commits: written for DIDSA-CAD `5d2d668`, DIDSA-VR `2ed0675`. **For the whole-plan review:** DIDSA-CAD `b81ab19` (recorded 30 Dec 2026, when P, A and B started; only documents had changed since `5d2d668`). DIDSA-VR `2ed0675`.

| Session | Work | Model, effort | Why | Repos | Starts when | State, PR |
|---|---|---|---|---|---|---|
| **P** | A plane square to a line, through any point or anywhere along it | Mid-tier, high | Follows a pattern that is there | DIDSA-CAD | At once | Merged 30 Dec, #606 |
| **A** | Backend: members and joints as shapes | Strongest, high | The heart of the plan | DIDSA-CAD | At once | Merged 30 Dec, #609 |
| **B** | Sections and materials: tables, formulas, API | Mid-tier, high | The answer is settled; care with numbers | DIDSA-CAD | At once | Merged 31 Dec, #610 |
| **M** | Only bodies that changed are meshed and sent | Strongest, high | Every part goes through it; a wrong "unchanged" shows an old shape | DIDSA-CAD | P merged (same files) | Merged 31 Dec, #612 |
| **C** | Backend: the feature, its choices, files | Strongest, high | A saved format | DIDSA-CAD | A, B and M merged | Merged 31 Dec, #616 |
| **L** | Backend: the cut list and bars to buy | Mid-tier, high | The answer is settled and can be checked by hand | DIDSA-CAD | C merged; beside D | Merged 31 Dec, #618 |
| **D** | Flutter: section sheet, picking lines, the members | Strongest, high | New picking in `part_screen.dart` | DIDSA-CAD | C merged | Merged 31 Dec, #619 |
| **G** | AI plans with fabrications | Mid-tier, high | Follows the `sketch_3d` step | DIDSA-CAD | L merged; beside D | Merged 31 Dec, #620 |
| **Stage review** | P to G as one change: `docs/how-we-build.md`, section 7 | Strongest, high | Eleven sessions: one is due at the end of a stage | DIDSA-CAD | D and G merged | Merged 31 Dec, #622 |
| **Owner** | **Tries D on devices** | | | | The stage review's fixes merged | Tried D 31 Dec; the rest waits (Hand-over) |
| **D2** | Flutter: the menu's groups; tapping a 3D sketch selects it | Strongest, high | `part_screen.dart` | DIDSA-CAD | | Merged 31 Dec, #626 |
| **E** | Flutter: joints by tapping, member changes, cut list, CSV, bars to buy, a search in Add | Strongest, high | A new interaction | DIDSA-CAD | | Merged 31 Dec, #628 |
| **F** | The user's own sections, with AI in front | Mid-tier, high | | DIDSA-CAD | | Merged 31 Dec, #630 |
| **H1** | VR: the design table | Strongest, high | | DIDSA-VR | | Merged 31 Dec, DIDSA-VR #150 |
| **H2** | VR: at true size in the room, and guests | Strongest, high | | DIDSA-VR | | Merged 1 Jan, DIDSA-VR #151 |
| **Whole-plan review** | `docs/how-we-build.md`, section 7 | Strongest, high | | Both | | 1 Jan: DIDSA-VR #152, and the DIDSA-CAD PR with this row |
| **I** | End caps, gussets, base plates; American and aluminium sections | To be planned | | Both | The owner has used the first release | Not planned |

**P, A and B run side by side.** P is useful on its own, so it does not wait for the rest. **M waits for P** because both change `router.py` and `document_api_client.dart`; **G waits for L** because a plan's dry run gives the cut list. D may run beside L and G, whose files are others.

**A second full review by the manager:** C, because it is a saved format and an API that every later session builds on (`docs/how-we-build.md`, section 5).

**What the manager may do.** On 30 Dec 2026 the planner asked: "Shall I start the Fabrications manager session, allowed to start workers, merge their PRs once tests and both reviews pass, and run the stage and final reviews, stopping for you to try it on your devices?" The owner answered: "Yes, start the manager session". The manager may also merge its own changes to this plan's documents. It stops after the stage review's fixes until the owner has tried D; E does not start before they answer. Session I is not planned or started. A new manager is passed these words as they stand.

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

`slope` is rise over run, and a sloped flange's `tf` is measured half way along it (b/2 from the toe), as in `frame_trial.py`.

Section axes: `x` right along `b`, `y` up along `h`, 0,0 in the middle of the bounding box. **Where the line runs** (`anchor`): `1` to `9` as a phone keypad laid over the bounding box (1 top left, 5 the middle, the default), `centroid`, or for an `own` section `origin`: where the origin of its sketch was (`outline: {loops, origin}`).

**Catalogue API:** `GET /document/sections` gives `{families: [{id, name, region, standard, source, shape, materials: [<material id>], sizes: [{name, dims, kg_m, common}]}], materials: [{id, name, density_g_cm3}]}`. The material ids and names are those of the app's built-in ones (`seed-...`, `client/lib/materials/material_seed_data.dart`); the strengths stay in the app. `POST /document/sections/outline {shape, dims}` gives `{loops, area_mm2, centroid, kg_m_steel, anchors}`, or 422 `invalid_section` with `reason`.

**Joints.** A meeting is a set of member ends: `"<member>:a"`, `"<member>:b"` (the line's start, its end) and `"<member>:on"` (somewhere along it).

| Kind | What it does | Possible at | Extra |
|---|---|---|---|
| `mitre` | Cut on the plane between each two of the ends it names. Naming two of three or four ends leaves no open end: the others run into those two, and `joint-options` offers it (1 Jan 2027) | Ends only, two or more | |
| `through` | The first runs on to the far side of the widest of the others and is cut square there; the next is cut back against it (as `flat` or `cope`, whichever would be the default there), and so on | Ends, two or more; a crossing | `order`: member ids |
| `flat` | Cut by the plane of the face it lands on, straight across however wide the end is | An end on a member | |
| `cope` | Cut to the shape it lands on | An end on a member | |
| `bend` | One bent piece | Two ends, same section, alike at the corner | `radius` of the middle line; null = the sketch's |
| `open` | Left as they are, square at the point | Everywhere | |

Each has `gap` (mm, null = the frame's).

**Words used below.** *Upright*: within 1 degree of Y. *Bigger*: the larger bounding box of the section, by area, then the heavier per metre. *The usual order*: upright, bigger, longer, then the place in the list of sources, then in its sketch, then the member id; so two members never tie. *Alike at the corner*: the outlines of the two members, carried along their lines to the plane that halves the corner, fall on each other within 0.1 mm. It is worked out from the outlines, never by comparing `up` or `turn`: two round tubes always are, two square ones at a right angle are.

**Which way up** (`up`: where the section's height points), when nothing is stored: up (Y) for every member that is not upright. For an upright one, along the first line of its own sketch that is not upright and meets its top end, taken level, **pointing away from that line;** if none does, one that meets its bottom end, pointing towards it. A post then stands to its beam as if the two were one bent piece (the top of a tee stays outside), whichever was tapped first. With no such line (or a body edge), Z.
- What is stored stays. **If a line later comes to run within 1 degree of its stored `up`,** the default is used for that rebuild, with the warning `turned_over`; the stored one is kept.
- A bent piece has one `up`, that of its first line, carried round each bend.

**Defaults,** when nothing was chosen:
- Two ends: `bend` if the 3D sketch has a bend there and they are alike at the corner; else `mitre` if they are alike; else `through`, the bigger first, then the usual order. In one line with each other: a square cut at the point.
- Three or more ends: `through`, in the usual order.
- An end on a member: `flat` when its line meets a flat face there, **however wide the end is** (the flat of a square tube is narrower than the tube, so equal tubes never land wholly on it); `cope` when it meets a round, a corner, or an open section into which the end, cut flat, would run (a beam between another beam's flanges). Several ends at one place are also cut back against each other, in the usual order.
- A crossing: `through`, bigger first, then the usual order; the other becomes two pieces.

**A choice stays with its ends.** It is for the ends it names and no others.
- At each rebuild a meeting takes the choice that has the most of its ends there (two at least); if two have as many, the one with the larger share of its own ends, then the one earlier in the list.
- A choice whose ends have come apart counts at each place that still has two of them.
- **A member that only passes through** (`:on`) and is not named stays whole, and the named ends are cut to it too.
- **Ends there that it does not name** (`:a`, `:b`) are cut back against those it names, in the usual order. So a third member at a mitred corner leaves the mitre as it is; choosing `mitre` again then names all three.
- If the kind is no longer possible for its own ends, the default is used, with `joint_fell_back`. The choice is kept.

**Member ids.** A sketch line: `m` and the first 12 hex digits of SHA-1 over `"<sketch feature id>/<line id>"`. A body edge: the same over the `id` of its source. (So it is known before the server has answered, and is the same after Undo.) A copy made by a pattern or mirror inside a 2D sketch is a line like any other, under the id it has once the sketch is expanded; for the member id a pattern copy's number is written as its row and column (`<pattern>#<i>,<j>#<line>`), because the plain number moves when the second count changes (`backend/app/sketch/models.py` 4336). The second piece of a member cut in two at a crossing is `<id>_2`, and so on from the line's start; choices are stored under the id without `_2`. **A bent piece** is one body with the id of its first line; the answer lists all its lines in `line_ids`, and choices made for the others still count at their ends. One line is one member of a fabrication; taken twice, the later source wins.

**A fabrication's state** (stored in the feature, and what the API takes and gives):

```
{sections: [{key: "s1", section: <a section, above>, material: MaterialAssignment | null}],
 sources:  [{id, section: "s1", line: <SketchOrEdgeRef>} |                              # id: a UUID, made by whoever adds it; a body edge also has `way: [x, y, z]` in answers, kept by the server
            {id, section: "s1", sketch_feature_id, except: [<line id>, ...]}],      # a whole sketch, 2D or 3D
 members:  {"m...": {section: null | "s2", up: [x, y, z], turn: 0, mirror: false, anchor: 5 | "centroid" | "origin", shift: [0, 0]}},
 joints:   [{ends: ["m...:a", "m...:b"], kind, order, radius, gap}],
 gap: 0}
```

In every answer `members` has an entry with `up` for each member. **Only `up` is filled in when a sent state leaves it out** (`way` is always the server's own)**:** from the stored one, else the default. Everything else is as sent: a joint, a turn or a section that is not there any more goes back to its default, which is how Undo takes a choice away. `unsaved_up: true` in the answer says that some `up` is a default not stored yet (a line added to a sketch that is taken whole); the app then sends the state back once, so that leaning such a line over later does not turn it. Construction lines and reference lines are never members. `turn` in degrees, `shift` in mm along the section's own axes.

**The API** (`/document/parts/{part_id}/...`)

| Call | |
|---|---|
| `POST fabrication-features {state}` | 201 and an answer. Takes `insert_before`, as others do |
| `GET fabrication-features/{id}` | An answer. Changes nothing |
| `PUT fabrication-features/{id}/state {state, dry_run: false, numbered: true}` | An answer. The whole state every time: that is also how Undo works. `numbered: false` (E): no `item`, for a quick answer while members are changed |
| `POST fabrication-features/{id}/joint-options {ends}` | `[{kind, order, radius, chosen, warnings, bodies: [{member_id, mesh}]}]`, that corner only |
| `POST cut-list {stock_mm: 6000, by_section: {"<name>": [6100, 7500]}, kerf_mm: 3, trim_mm: 0}` | `{items, bars, totals: {mass_kg, length_mm, bars, least_bars}, not_counted}`, over every fabrication of the part |
| `POST cut-list.csv` | The same, as a file |

**An answer:** `{id, state, unsaved_up, members: [{id, line_ids, body_id, source_id, section, start, end, up, length_mm, mass_kg, item, ends: [{angle_deg, plane_deg, cut: "square" | "mitre" | "cope" | "compound"}, ...]}], joints: [{ends, at, kind, order, radius, gap, chosen, possible: [kinds]}], warnings: [{code, message, member_ids, ends}]}`. `length_mm` is tip to tip, for a bent member along its middle line. `angle_deg` is how far the cut is from square, `plane_deg` which way it leans round the member; an end with several cuts is `compound`, with the angle of the steepest. `item` is its number in the cut list.

**A cut list item:** `{item, quantity, section, standard, material, length_mm, ends, mass_each_kg, mass_total_kg, body_ids, handed}`. **Pieces are the same when section, material and A's `shape_key` are** (the finished piece's shape to 0.1 mm, whichever way round), never by comparing `ends`, which is only what is shown: copes onto two different posts can have the same angles. Nor by A's build key, which tells apart two rails cut flat on different posts. **A bar:** `{section, material, stock_mm, quantity, pieces: [{item, length_mm}], offcut_mm}`.

**Refusals (422 `type`):** in `POST` and `PUT`: `invalid_section` and `invalid_joint` (with `reason`; only what makes no sense at all, such as an unknown kind), `not_a_straight_line`, `depends_on_this_feature`. In `POST` only: `no_lines` and `line_missing`. **A `PUT` never fails for something that has gone:** a lost line, or a joint that is no longer possible, gives its warning, so a frame with a lost line can always be edited and Undo always works. It may also leave no lines; the feature then has no bodies. **Warnings:** `line_lost` (its member is left out, the frame stays), `shorter_than_section`, `joint_fell_back`, `turned_over`, `walls_do_not_meet` (a mitre of unequal tubes), `sharp_corner` (under 20 degrees, a very long point), `member_touches_nothing`, `bend_too_tight`.

**`api_features`:** `plane.square_to_line` (P), `sections` (B), `mesh.changed` (M), `fabrications` (C), `cut_list` (L), `ai_plan.fabrication` (G).

**A mesh by its key** (M): every body in a mesh answer has `mesh_key`. `POST /document/parts/{part_id}/mesh {the options GET takes, known: [mesh_key, ...]}` answers like `GET`, but a body whose key is in `known` comes with `mesh: null`. **The key is for `mesh` only:** `name`, `hidden` and the rest are always sent, and always taken from the newest answer.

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
1. Server: plane type `square_to_line`, with `along: SketchOrEdgeRef` (a line, arc or spline of a 2D sketch, a line of a 3D sketch, a body edge, a curve feature) and exactly one of `through: PointRef`, `at_fraction` (0 to 1, by length) or `at_distance` (mm); `from_end: bool` counts from the other end. **In a `PATCH`, naming one of the three lets go of the other two** (today a field left out or null keeps its value: `router.py` 8240-8285; the 2D and 3D line references there already do this). The older types stay as they are for saved files.
2. The plane's origin is on the line: at the place asked for, or where the square through the point meets the line (for a straight line, also beyond its ends; for a curve, the nearest place, refused with `point_not_square_to_curve` if that is one of its ends). **A round profile drawn on the origin is then round the line.**
3. `at_distance` beyond the line: 422 `outside_line` with the line's length. The answer always has the line's length, and the fraction and distance in use. If the line gets shorter later than a stored distance, the plane stays at its end, with a warning.
4. Stored, in the file, in the graph (`along` and `through`), refused in a ring (`refuse_loop`), lost references shown as for other planes. `api_features`: `plane.square_to_line`.
5. App: **a line or an edge picked alone offers Create Plane**; with a point as well, it goes through the point. All of these make the new type when the server lists it, and what they made before when it does not. "Three points" and the others stay.
6. The panel, "Square to a line": Start, Middle, End; a slider; a number with a `%` / `mm` switch; "From the other end". The plane moves as you change it. With a point: "Through the point", and a way to let go of it.
7. **Opening it again** shows where it is and changes it. The same for a plane on a Helix or Intersection curve, which cannot be opened today (`part_screen.dart` 23547).
8. `docs/3d-sketch-scope.md`: one line where planes are named.

**Tests:** `backend/tests/test_create_plane_square_to_line.py`: each kind of line; 0, 25, 50, 100% and in mm, from both ends; a point on, beside and beyond the line; an arc by length; percent changed to mm, then to a point, then let go of; the sketch edited, then the line deleted; a file saved and read; a tube swept along a sloping 3D line from a profile drawn at 50% is round (its volume, by hand). App: `create_plane_panel_test.dart`, `selection_actions_test.dart`, and a few in `part_screen_test.dart`.

**Done when:** the tests and CI pass, and the PR has pictures of the panel at 390 x 844 and on a desktop window.

**Say what you could not verify.**

## Brief A. Backend: members and joints as shapes

**Goal.** A module that turns lines, sections and joint choices into clean solids, fast enough. **Not yours:** the feature, the API, files (C); section tables (B: use the shapes above with your own few sizes).

**Read:** the scope, sections 4 and 5; the investigation, 3.3 and 4.2 (print each by its heading: `awk '/^### /{p=/^### (3.3|4.2)/} p' docs/fabrications-investigation.md`); `docs/fabrications-trials/frame_trial.py` (149 lines).

**The gate is met** for building (Facts; investigation, 3.3). **Yours to keep to:** 200 members of 10 different pieces in under 1 s here; one joint changed in under 0.2 s; 8 members at a corner in an order in under 1 s (the trial's way takes 1.5 to 6 s: cut one at a time, nearest first, and leave out those that do not reach). If one is missed by more than three times, stop and ask.

**Where to look** (`backend/app/document/`): `boolean.py` (98 lines); `sweep.py` `_sweep_wire` 222 (80 lines), for bent members; `sketch_3d.py` `path_segments` 273 to `_bent` 345, how a bend's arc is made; `offset_process.py` (124 lines), only if something crashes the kernel.

**Build** (`backend/app/fabrication/`)
1. `section_shape.py`: an outline and a face for every shape in "Agreed", as corners with a radius each (`frame_trial.py` `wire`, `face`, `grown`); area and centroid by formula **and** by the kernel, which must agree.
2. `placement.py`: a member's frame from its line, `up`, turn, mirror and `anchor`. `up` as in Agreed, given back to be stored.
3. `meetings.py`: which ends meet, which end lands on the middle of a member, which members cross. Pure geometry with one tolerance (0.01 mm), no kernel.
4. `joints.py`: from a meeting and a choice to cuts, with the defaults and rules under "Joints" in Agreed.
   - A mitre is one plane between each two members, cut **one at a time, nearest neighbour first**.
   - `flat`: a block bounded by the plane of the face it lands on, moved by the gap. Never the outline: its rounded corners would leave lips, and a wide end a fork.
   - Cutting one end back against another is `flat` or `cope` by the same rule as at a T. `cope`: by the other member's outline (a tube's filled, an open section's as it is) grown by the gap. Keep the piece nearest the far end, so that nothing stays inside the other tube.
   - A half space is a block of a sensible size, never an endless one.
5. `build.py`: identical pieces are found **before** building, from section, length and cuts in the member's own frame, with the outline and place of what each cut is made by. This **build key** is for building only. Build once, place many times with `Moved`, so that the copies share one shape (M relies on it). A cache by that key, with a limit.
6. Bent members: a run of lines with a radius becomes one piece, with its true length along the centre line.
7. **`shape_key`** of a finished piece, for the cut list: its corner points, the middles of its edges and its volume in the member's own frame, to 0.1 mm, the least of all the ways the section can lie on itself and of the two ways round. Mirror images differ; the key of a piece's mirror image can be asked for (L needs it).
8. For each piece: length, the angle at each end, volume and mass, and whether both ends are plain cuts.
9. Checks: valid, one solid, touches a neighbour at each joint. A joint that fails falls back to a flat cut with a warning. (Overlap is for the tests: it costs seconds.)
10. `options.py`: for one meeting, every kind that is possible there, each with the shapes of that corner only (members cut off beyond the furthest cut by twice the largest side of any section there), for C's `joint-options`.

**Tests:** `backend/tests/test_fabrication_shapes.py`, `test_fabrication_joints.py`: volumes by hand for every shape and joint; no two members overlap, joined ones touch, and **each has the length worked out by hand** (a cut on the wrong diagonal passes the overlap test: it happened in the trials); unequal tubes mitred warn when their walls do not meet; each frame of the investigation's 4.1 built in square and in round tube; **equal square tubes at a T are cut flat, and a 100x50 onto a 50 post;** a post and beam of IPE mitre whichever comes first; a line turned to run along its stored `up`; a third member at a chosen mitre; two choices moved onto one point; flats, whose height is less than their width, at a corner; a member turned, mirrored and on each anchor; the pieces of a table are found to be alike; two rails cut flat on posts of different size have one `shape_key`, coped onto two sizes of round post two; a portal frame of tees mitres with its flange outside, and so does a frame with a bottom rail.

**Done when:** the three speeds are met and written into the investigation, 3.3, and the tests and CI pass.

**Say what you could not verify,** the Pi above all: give the owner one command to time it there.

## Brief B. Sections and materials

**Goal.** The catalogue, its API, and the materials. **Not yours:** 3D shapes (A), any sheet in the app (D).

**Read:** the investigation, section 6 (print it by its heading).

**Changed by the owner, 30 Dec 2026** (scope, D8): the tables come from PDFs the owner attaches to the session; this overrides items 1 and 2 where they differ. One publisher will do where there is no second, if the kg/m check passes. Aluminium and stainless sizes are in, as their own families. Tees only with a proper table; no American sections. Never commit a PDF or its text: the repo is public. UPN over 300 high gives `tf` at (b − tw)/2 from the toe: convert to the half-way value.

**Where:** `backend/app/main.py` 80 (`API_FEATURES`); `backend/app/document/wrap_routes.py` (98 lines: how a separate routes file is laid out, and how `router.py` includes it at 11568); `client/lib/materials/`: `material_seed_data.dart` (83 lines), `material.dart` (121), `material_store.dart` (103).

**Build**
1. `backend/app/sections/`: one data file for each family, with standard, edition and the sources used. The first group of section 6: square, rectangular and round tube (cold formed; hot finished kept apart), angles, PFC, UPE, UPN, IPE, HEA, HEB, UB, UC, flat, round, square, tee.
2. **Take the dimensions from the standards' or stockists' tables. Do not copy another program's data file, and do not write a number from memory.** Two sources for each family. If a source cannot be reached from the session, say which and leave the family out: no guessed table. **Find this out first.** If more than two families have no source, stop and tell the owner, who can attach a stockist's table.
3. A test that works out area and kg/m from the dimensions and compares them with the published kg/m: within 1%, or listed with the reason.
4. `common: true` on the sizes stockists really keep, so that the app can show those first.
5. The two calls in "Agreed". Typed sizes are checked: a wall that fits, radii that fit. **The outline comes from A's `section_shape.py`:** if A has not merged, leave the second call for a small PR after it, and tell the manager.
6. Materials (`MaterialAssignment` is only an id, a name and a density: strengths stay in the app's library): the list in section 6, with density, and strengths from a named source. **An installed app gets the missing built-in ones once,** and never changes one the user edited or brings back one they deleted.
7. The materials in the server's answer, and which each family is sold in. The app's list keeps its own copy: a test on each side checks ids, names and densities against one recorded answer.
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
4. The app's `getPartMesh` keeps the last mesh of each key and asks by `POST` when the server lists `mesh.changed`. **Its callers see no difference,** except that the mesh inside an unchanged body (`BodyMeshDto.mesh`) is the very same object: use that so the viewport does not rebuild it. The rest of `BodyMeshDto` is new each time.
5. The app keeps only the keys in its last answers; a new server, part or document starts empty.
6. `server_trial.py` again, and with one body of 200 changed. **Aim here: under 0.3 s and under 200 KB.** Also a part with one large imported body, which must not get slower.

**Tests:** `backend/tests/test_mesh_cache.py`: for a mix of parts from the existing tests, the cached answer equals the fresh one, field by field; the same shape in two places, turned and mirrored; two qualities; a body changed, hidden, deleted, then undone; two requests at once. App: `client/test/` for the client's side, with a server that lists the feature and one that does not; a body hidden or renamed with its mesh unchanged.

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
2. `backend/app/document/fabrication.py`: sources to lines (2D sketch, 3D sketch, straight body edge, whole sketches), member ids, `up`, then A's build. Lines of one sketch are read once, not once each. **A 2D sketch is read expanded** (`expand_pattern_and_mirror_instances`, as `_convert_wanted_2d` does, `router.py` 7061), or its patterned and mirrored lines are missing.
3. Hook the feature in everywhere Wrap is (Facts). It makes bodies `<feature>#<member id>`; it may be cut, mirrored, patterned, and its bodies merged, hidden and given a material. **A member lost with its line leaves the others alone,** with a warning.
4. `up` is written into the stored state when the feature is made or changed, never during a rebuild (`unsaved_up` in Agreed).
5. The calls in "Agreed", with the refusals and warnings there. `dry_run` changes nothing. A state put back (Undo) gives the same answer, body ids included.
6. `resolve_material`: the body's own, then its section's material, then the part's. It has two callers: `measure.py` 678 and `step_export.py` 213.
7. Names: each `BodyMeshResponse` gets `name` (null for other features), "SHS 50x50x3" (L puts the item number in front); the STEP export uses it.
8. `api_features`: `fabrications`.

**From A (#609):** the scope, section 4, "As built by session A", is part of what you read. `build_frame(lines, choices, gap)` is the way in. **The order of `lines` is the last tie-break of "the usual order"**, so pass them by the place in the list of sources, then in the sketch, then the member id. In `joint-options`, `Option.in_force` is the API's `chosen` and `Option.ends` the ends it names. A bend refused because another member meets the curve comes as `bend_too_tight`.

**From M (#612):** place members with `shape.Moved(...)`, as A does, so that equal pieces are meshed once. `_unify_same_domain` (`extrude.py`) runs on every body a feature makes: about 2 s for 200 members, before any mesh is asked for. **Skip it for members, or do it once for each shared shape,** or the aim of 1 s is missed. `POST .../mesh` is exempt from the session's writer lock and revision (`session_hooks.py`).

**From B (#610):** the catalogue is `backend/app/sections/` (`catalogue.py`; `check.py` checks typed dimensions: use it for `invalid_section`).

**Tests:** `backend/tests/test_fabrication_feature.py`:
- A table, a portal frame and a support frame made through the API from a 3D sketch; the same from 2D sketches, one with a pattern and a mirror in it; mixed with a body edge.
- Add, move, split and delete lines in the sketch: ids, choices and `up` stay. A leg leaned over by 1 and by 40 degrees does not turn.
- A fourth member joins a corner with a choice, and one leaves it.
- A state sent before the last answer came (no `up`) changes no id and no `up`. With a lost line, the gap can still be changed.
- Undo to every earlier state is exact; a file saved and read gives the same bodies and lengths.
- A hole through a member, a fillet on it, a mirror of the frame; deleting the sketch; a ring refused.
- 200 members: a change of one joint, end to end, with M in place. **Aim: under 1 s here.**

**Done when:** the tests and CI pass, and `docs/fabrications-scope.md` has a section "As built (C)" with what differs from "Agreed".

**Say what you could not verify.**

## Brief L. The cut list and bars to buy

**Goal.** What to saw and what to buy, from the fabrications of a part. **Not yours:** the feature's state or its bodies (C), any screen (E).

**Read:** the scope, "As built (C)".

**Where:** `backend/app/fabrication/build.py` (A's: how alike pieces are found, and the length and angles of each); `backend/app/document/fabrication.py` (C's: its answer, and where `name` is given to a body); `backend/app/document/measure.py` 670-700.

**Build**
1. `backend/app/fabrication/cut_list.py`: items as in "Agreed", numbered by section, then the longest first, and the same every time for the same frame. Alike whichever way round they lie; a left and a right hand are two items, marked `handed`.
2. `item` in C's answer, and in front of a body's name: "1 SHS 50x50x3".
3. Bars by best fit, longest first, over all the stock lengths given for that section, with saw width and end trim. A piece longer than any bar is listed as such, not dropped. `least_bars` is how few it could be at the very least.
4. **Copies made by Mirror and Pattern:** `PartBodies` (`part_bodies.py`) remembers which body each copy was made from, kept through its copy constructor as `sketches_3d` is; filled where they are made (`extrude.py`: Mirror 2830-2853, Pattern 3060-3100, Move Body with `make_copy` 2936; a single copy has the feature's bare id). A copy of a member then has its material (mass, STEP) and is counted, a mirrored one under the key of its mirror image. **Count one for each member and copy, not for each body:** a member that a later cut has split has several bodies, and so has its copy. `not_counted`: copies that were joined with something else, by feature, with how many.
5. The two calls. CSV: commas, quotes where needed, UTF-8 with a mark so that Excel reads it; angles and lengths to 0.1. A name that starts with `=`, `+`, `-` or `@` is written so that a spreadsheet does not run it.
6. `api_features`: `cut_list`.
7. **316L density** (B's follow-up, put here to save a PR): stainless 316L / 1.4404 from 7.96 to 8.0, which B derived from Aalco's masses. Find a named source (EN 10088-1, from memory only so far); if none says 8.0 for 316L, change nothing and say so. Change it in `backend/app/sections/materials.py`, `backend/tests/data/section_materials.json`, `client/lib/materials/material_seed_data.dart`, `MASS_DENSITIES` in `backend/tests/test_sections.py`, `backend/app/sections/data/README.md` and `tools/section_tables.py` (`grep -n 7.96`; do not run the script, which needs PDFs). No migration for installs that already have 7.96.

**From A (#609):** use `shape_key` and `mirror_key` as `build.py` gives them. They come from where the fibres of a piece begin and end, not from the solid's corners.

**Tests:** `backend/tests/test_fabrication_cut_list.py`: a table by hand (items, lengths, masses); pieces turned end for end; angles of both hands; a bent piece; two fabrications in one part; bars worked out by hand, a piece too long, two stock lengths; no fabrication at all; a rail copied by Move Body; a rail split by a cut, then mirrored; a frame mirrored and patterned: masses, materials, and both hands of an angle; **two rails coped onto posts of different size are two items.**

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
3. **"Fabrication" in Add, Features,** under Sketch-based, only when the server lists `fabrications`. Also in the long-press menu of a 2D or 3D sketch: takes the whole sketch.
4. **Opening:** the section sheet first (last used is chosen, one tap goes on); then the panel, small, at the bottom: the section, how many members, Whole sketch, Undo, Redo, Done, Cancel.
5. **Tap a line to add a member, tap it again to take it out.** Lines of 3D and 2D sketches and straight body edges. Box select adds. What the cursor would take lights up, as in the other pickers. Tapping a member's line works through the member. An arc says why not.
6. The feature is made with the first line and changed with each tap; taps while the server works are gathered into the next change; the newest state always wins. Members appear at once.
7. **Another section in the same frame:** change the section in the panel and go on tapping: the lines tapped next get it.
8. Taking out the last member leaves an empty frame; Done with an empty frame deletes the feature. Cancel puts everything back; closing the app half way leaves a frame that opens. **Open again** from the tree to go on. A lost line shows in the panel with "Take out". When a sketch is closed that a frame takes whole, send the state back if `unsaved_up`.
9. **Names:** members by the server's `name`, in the tree, the pickers, measure and the materials. In the tree a fabrication's bodies are one group that opens, with their number.
10. A frame of 200 members stays smooth to orbit: measure the time of a frame, and what a tap costs.

**From C (#616):** read the scope's "As built (C)". A body-edge source has `way` in answers: send it back or leave it out. Deleting one sketch of a frame that uses several keeps the frame (`line_lost`), but the list shown before a delete does not say the frame will lose members: **make it say so.**

**From B (#610):** IPE, HEA, HEB, UPE and UPN have no `common` size, so "the common ones first" must cope with none. Materials are named per family, not per size. Stainless UPE is a family of its own (`ss_upe`).

**Tests:** `client/test/fabrication/`: state round trip against answers recorded from the real server; the sheet; add and take out, fast taps with a slow server, the only member taken out and back by Undo, Undo and Redo, Cancel, open again; an old server; names. A few in `part_screen_test.dart`. Then once against a real server: a table drawn in a 3D sketch and turned into a frame.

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
1. The step: `{local_id, kind: "fabrication", sketch: "<sketch_3d id>" , members: [{lines: "all" | ["<name>-<name>", ...], section: "SHS 50x50x3", material: "S275J2H", turn: 0}], joints: [{at: "<point name>", type: "mitre" | "through" | ..., order: [lines], radius}], gap: 0}`. Later members win, so "all" and then exceptions reads well.
2. **A size that does not exist is not made up:** the step fails with `unknown_section` and the five nearest real names; the existing retry uses that. The same for a material (the catalogue's list) and a point name. A grade without its ending ("S275") is taken as the one that family is sold in, and the answer says which.
3. The dry run reports: members, total mass, loose ends, C's warnings, and the cut list in short (L).
4. A member can be used later as a body: `<local_id>/<name>-<name>` where a body is asked for. The bare id where one body is wanted is refused with that hint.
5. The route that makes the feature from the step, as for `sketch_3d`, and the app's side: read, summary, translate, `requiredApiFeatures`.
6. The prompt: the step, one short example (a table), and the families with their common sizes, taken from `GET /document/sections`, **only when the Fabrications context or tool group is on.** Tell it to give sections their proper use and to ask when loads matter: it does not check strength.
7. The "Weldments" context becomes "Fabrications", keeping its key; it no longer says there is no such feature. With an older server the old text stays.
8. An existing part's summary names a fabrication's sections, members and total mass.

**From B (#610):** IPE, HEA, HEB, UPE and UPN have no `common` size; the prompt still has to offer some of each.

**Tests:** `backend/tests/test_ai_plan_fabrication.py`, `client/test/ai_plan_fabrication_test.dart`, following the `sketch_3d` ones; an external zip with a frame; an old server.

**Done when:** the tests and CI pass, and a plan for a table and one for a portal frame build on a real server with no warnings.

**Say what you could not verify:** above all how well a model writes these steps, unless a key was at hand (`tools/ai_eval`).

## Brief D2. The menu's groups, and tapping a 3D sketch

**Goal.** Two things the owner asked for after trying D (Hand-over, comments 1 and 2). **Not yours:** anything about sections or joints (E), and a search box (E).

**Read:** nothing else.

**Where** (`client/lib/viewport3d/`): `feature_picker_sheet.dart` (whole, 3k tokens): `kFeatureGroups`, `kFeaturePickerLeftColumnGroups`. `part_screen.dart`: `_ribbonTabs`, `_tryHandleSketch3DTap`, `_selects3D`, `_openFeatureForEdit`, the call of `showFeatureContextMenu`. `feature_context_menu.dart`. `client/test/start_menu_test.dart`.

**Build**
1. **Groups**, in this order, the same in the phone's Start menu and the picker sheet. The owner approved them, 31 Dec 2026:

| Group | Entries |
|---|---|
| Start | New Sketch, 3D Sketch, Plane |
| Create | Extrude, Revolve, Sweep, Loft, Wrap, Fabrication, Spring |
| Modify | Fillet, Chamfer, Shell, Scale Body, Move Face, Delete Face |
| Copy and combine | Mirror, Pattern, Move/Copy Body, Merge, Subtract, Common, Split, Delete Body |
| Curves | Helix, Intersection Curve |
| Surfaces | all of today's "Surfacing", Thicken, Solid from Surfaces |

The desktop ribbon's Features tab keeps its short list, grouped and ordered the same way. New Sketch must be reachable from the picker sheet as it now is, or be added to it.
2. **Recently used:** the last four features chosen, in a row above the groups in both places, kept in the app's preferences; none shown before the first.
3. **A tap on a line or point of a 3D sketch**, with no tool open, no longer edits it. It selects the sketch (lit in the view and the tree) and offers its actions, as a tree row's menu does: Edit, Hide/Show, Delete, Fabrication (when the server lists it), Plane square to the line (where offered today), and the rest of that menu. Where a tool is open or the taps gather entities (`_gathering`), nothing changes. Editing is from those actions, the tree, or a double tap.

**Tests:** `start_menu_test.dart`; the picker sheet's; in `part_screen` tests of 3D sketches, the new tap. Run the app's whole suite once at the end.

**Done when:** tests and CI pass, and the PR has pictures of the menu at 390 x 844 and on a desktop window.

**Say what you could not verify.**

## Brief E. Flutter: joints, members, lists

**Goal.** Every joint and every member can be changed by tapping it; the cut list and the bars to buy. **Not yours:** own sections (F).

**Read:** the investigation, 4.2; D's "As built" in the scope.

**The owner, after trying D, 31 Dec 2026:** "I can't see a method of rotating a section profile or changing the point at which it intersects the section sketch (SOLIDWORKS \"locate profile\" I think)". Step 4 answers this; make turning and placing easy to find.

**Where** (line numbers have moved; `grep -n` the symbol): `client/lib/fabrication/` (D's; read what you change). `client/lib/viewport3d/part_viewport.dart`: `worldToScreen` and the overlay 8700-8730, `_OriginMarkerPainter` 9134. `client/lib/viewport3d/loft_seam_overlay.dart` (whole): markers over the part that can be tapped. `client/lib/materials/materials_manager_screen.dart` 85-125: saving a CSV file.

**Build**
1. **Dots at the joints** while the fabrication is open, a size a finger can hit, thinned out when the frame is small on the screen; a warning's dot has its own shape as well as colour.
2. **Tap a dot:** a sheet with a picture of that very corner for each kind that is possible (`joint-options`), the present one marked. A tap applies it at once and the sheet stays. The pictures are drawn by the app's own renderer, all from the side the user is looking from.
3. Below them, only what the kind needs: the order as a short list to drag, the radius, the gap. **"Same for the others like this"** with how many: same sections, same number of ends, same angles to a degree.
4. **Tap a member:** its size with `<` and `>` (the next one down or up in its family), another section, turn by 90 or by typing, mirror for angles and channels, the nine-point grid and "centroid", **a tap on any corner of the section's drawing to put the line there** (the state's `shift` with `anchor` 5 says it, no new field), take out. Several at once with box select.
5. Both also from the tree and with the mouse and keyboard: arrows go through the choices, Esc closes. The same words as the 3D sketch.
6. **Cut list:** a page from the panel and from the part's menu, always up to date; tapping a row lights up its members and the other way round; totals; members not counted are said. CSV through the usual save dialog.
7. **Bars to buy:** stock lengths for each section, saw width, end trim, all remembered in the app; each bar drawn to scale with its pieces and the offcut.
8. Undo and Redo cover all of it.
9. **A search in Add, Features** (decision D5): there is none today. One field that filters all groups, in both places that show them: the picker (`client/lib/viewport3d/feature_picker_sheet.dart`; desktop) and the phone's Start menu, Features tab (`start_menu_sheet.dart`; `part_screen.dart`, `kFeatureGroups`; `client/test/start_menu_test.dart`). Since D2 both, and the ribbon's short list, come from `kFeatureGroups`. `FeatureEntrySpec` gets other words to be found by. "weldment", "frame", "tube" and "profile" find Fabrication; add the common words of other programs for the rest ("boss", "pad", "pipe", "round").

**From the stage review:**
- `FabricationState.withChanges` (`fabrication_state.dart`) carries over changes of `sources` only. Once members, joints or the gap change, a refused change would lose what was tapped meanwhile: extend it.
- Each answer about a frame works out the `item` numbers, which builds the whole part: with slow features after the frame each tap waits for them. The app does not use `item` in that answer yet.

**From L (#618):** read the scope's "As built (L)". The cut list answer also has `too_long`, and items and bars have `standard`.

**Tests:** `client/test/fabrication/`: each of the above with recorded answers; "like this" on a table (4 corners, then 8); a slow server; phone and desktop sizes. Then once against a real server.

**Done when:** the tests and CI pass, the PR has pictures of each sheet at 390 x 844 and on a desktop window, light and dark, and the scope says what differs.

**Say what you could not verify.**

## Brief F. The user's own sections

**Goal.** Any closed 2D sketch can be a section, kept for other parts; AI can draw it from words or a picture. **Checked against D and E, 31 Dec 2026. Not yours:** sections drawn in VR, a shared library on the server.

**Read:** the investigation, 4.4.

**After E:** an own section must work wherever a catalogue one does in the app: the section sheet (`client/lib/fabrication/section_sheet.dart`), also when it is opened from the member card, and the card's drawing where a tap on a point or corner puts the line there (`section_places.dart`, 200 lines; `member_card.dart`). Scope, "As built (E)", says how the cards behave.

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

**Goal.** The same feature on the design table and at true size in the room. **Checked against E, 31 Dec 2026, and split:** **H1** is build steps 1 to 5 and 7 (the table); **H2** is steps 6 and 8 (the room, guests), after H1. **Not yours:** own sections (they are shown and can be used, not made here); any change to DIDSA-CAD.

**From H1** (DIDSA-VR #150, merged): the tool is in `scripts/design_table/fabrication/` (`table_frame.gd`, `frame_run.gd`, `frame_state.gd`, `members_view.gd`). While it is open, members come from `POST /mesh` with `known` keys and the whole glb is fetched at Done. With 200 members in the world, a picture took 471 ms on a software renderer against 69 ms without: look at that in step 6. H2 reads DIDSA-VR `main` as it is then.

**After E** (scope, "As built (E)"), do as the app does: a tap on a line that is a member opens the member's panel, and taking it out is in there; a tap on a corner of the section puts the line there (`anchor` 5 with a `shift`); "same for the others like this"; `PUT .../state` takes `"numbered": false` while a panel is open. A search is not needed. H1 also says in its report which DIDSA-VR commit it started from.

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
- **B follow-up** (316L's density is in brief L): 13 stainless SHS/RHS (100x100x6, 120x120x6, 150x150x5/8/10, 200x200x5/6/8/10, 150x100x8, 200x100x5/10, 250x150x8) are drawn sharp but their masses fit rounded corners: take the Blue Book cold formed rule in `tools/section_tables.py`, say it is an assumption, drop them from `section_mass_exceptions.json` and correct that group's reason. It needs the publishers' PDFs attached again by the owner.

## Hand-over

**1 Jan 2027.** Every session up to H2 is merged, and the whole plan is reviewed (below). The owner has tried D only. **Next:** the owner tries the list below; their answers decide what session I starts with. I is neither planned nor started.

**Also open, not blocking:** the owner was asked whether the AI's Fabrications group should be off by default, and has not answered. 13 stainless tubes drawn sharp (needs their PDFs). Two tests fail now and then, not this plan's: the bevel pair cancel test, and the slicer test leastPlastic-bracket on arm64 (0.02 g; noted on #630).

**The owner tried D, 31 Dec 2026,** in their words:
1. "Reorganise features in the part lens start menu. 3d sketch should go with normal sketch. Fabrications seems badly located. Rethink the whole set of features and offer ideas." (Groups: `kFeatureGroups`, `feature_picker_sheet.dart`; the desktop ribbon: `_ribbonTabs`, `part_screen.dart`. A layout has been proposed to them; waiting for their choice.)
2. "Selecting a 3d sketch line immediately starts edit. It should select feature and offer contextual options (delete, edit, hide/show, others etc.)" (`_tryHandleSketch3DTap`, `part_screen.dart`, calls `_onFeatureTap` when no tool is open. The row menu to reuse: `showFeatureContextMenu`.)
3. "I can't see a method of rotating a section profile or changing the point at which it intersects the section sketch (SOLIDWORKS \"locate profile\" I think)" Turning and the nine points are E's step 4. **Add to E:** tap any corner of the section's drawing to put the line there; the state's `shift` with `anchor` 5 can say it, with no new field.

1 and 2 are brief D2, before E (they share `part_screen.dart`). The owner to the proposed layout: "Put structures and springs in create. Rename sketches group to Start. Otherwise, good ahead". Two ideas were in the same message: a recently used row (in D2) and a search (already E's step 9).

**The owner said** to the fourth manager, 31 Dec: "You are authorised to merge all PRs relating to the plan".

**The owner said,** in order: on 30 Dec, to the planner's question under "What the manager may do", "Yes, start the manager session"; when auto mode blocked the first merge, "You are authorised to merge PRs from the fabrications plan"; on 31 Dec, "I'm happy with this. Continue. The last manager started you because of bloat. If you get bloated and a handover makes sense, do the same. I'll authorise it to merge." **So the owner gives a new manager the leave to merge in its own session.** If a merge is blocked, say so and ask; do not go round it.

**The owner owes:** trying the list below, and the leave to merge in a new manager's session. Later, not blocking: a tee table (EN 10055), stainless and aluminium material datasheets, and timing the Pi (commands in #609 and #612).

**For the owner to try.** Apart from making members (D), nothing below was ever tried on a real device. Say what you looked for and did not find.

**Phone**
1. Draw a table in a 3D sketch. Start, Features: type "weldment". Pick "50x50x3" and tap the lines. Can you hit the lines and the dots with a finger?
2. Tap a dot: are the pictures of the corner clear? Choose another, and drag who runs through first. Tick "Same for the others like this".
3. Tap a member: one size up, turn it, tap a corner of its drawing. Then Undo a few times.
4. Cut list: tap a row, then "Bars to buy". Save the CSV and open it in your spreadsheet. Are the columns right?
5. Draw a closed shape in a 2D sketch. Long press it in the tree, "Use as a section", and make a frame of it.
6. "Describe or show a section": a photo or a data sheet. Is what the AI draws right, and are its sizes?
7. Tap a line of a 3D sketch with no tool open: is the list of actions what you want?

**Desktop**
1. The same table. Drag a box round several members and change their size together.
2. Open a part from an assembly, and use one of its sketches as a section.
3. Open the cut list, then Measure: does a tap measure?
4. Your biggest frame: is it smooth to turn, and quick to change?
5. Export your sections to a file and import it on the phone.
6. Start, Plane, a line: "Square to a line": drag it along the line, then type a percentage.

**Headset**
1. Fabrication on the table: choose a section and pull on lines. Can you read the window and hit the lines?
2. Pull on a dot. Can you tell the small models apart? Are they too large or too small?
3. Look up from the table: the frame stands in the room. Pull on a joint a few metres away.
4. "Show in the world" off and on. Does the picture stay smooth with your biggest frame?
5. Zoom a corner up, change something, let go: it should stay where it is.
6. Take a large part with a frame off the table and put it back, several times. (The app could freeze here. Fixed.)
7. Live session: does a guest on a phone, in a browser and in a second headset see the open frame follow?

**Pi**
1. Run the command under "The Pi" in DIDSA-CAD #612, and send us the last line.
2. Change a frame of about 200 members from the app: how long until you see it?
3. The same with a guest watching: does anything get slow?

## Whole-plan review

### The whole plan, 1 Jan 2027

`/code-review high` on DIDSA-VR `2ed0675..2e95ddb` (H1, H2) and on DIDSA-CAD `61f9804..d6d1cc4` (D2, E, F; the stage review below covered P to G). Every merge in between is this plan's. All findings were important, real, and are fixed with a test each (one without, as said).

**DIDSA-VR** (#152): eight by the review, two by testing the fixes and by comparing with the app.

| Found | Now |
|---|---|
| **The app could freeze** when a part larger than the table left it or was fitted again after a frame on it was closed. In `main` since H1 | It does not |
| Delete in the Build tree while a frame is open: the frame drawn twice, a cancelled one or members of a deleted sketch staying (three findings) | Refused: "Press Done first" |
| Letting go of a part looked at from near, with a frame open, moved it away | It stays |
| Edit, then Done or Cancel at once: the frame could be missing from the table | It is there |
| Lifting the part off with a change on its way: a script error | None |
| A plane at mm along an edge became a percentage when edited | Stays mm |
| A frame deleted in the other app could be neither finished nor cancelled | It stays deleted: that is said, and Done and Cancel close it |
| A shift typed for several members gave all of them the placing of the first | Only the shift typed changes |

**DIDSA-CAD:** four by the review, one by comparing with VR.

| Found | Now |
|---|---|
| "Use as a section" in a part opened from an assembly asked for the wrong part (no test of its own; as its neighbours do it) | The right one |
| A shift typed for several members: as in VR | As in VR |
| Going on with another AI lost what had been said before | It is in the request |
| With the cut list open, taps went to it and not to the tool opened after it | They go to the tool |
| A frame deleted on another device: as in VR | As in VR |

`/code-review medium` on the fixes: several rounds, until what they found was small. What mattered: in VR the open frame's edges were appended to without end while the laser was on the part, and a picture overtaken by a newer one was reported as shown. The first answer to a deleted frame was to make it again; that brought five new faults (asked for for ever, put in the wrong place in the tree, Undo stuck), so now it stays deleted. All are fixed with a test each. The last round's four (a 404 that is not about the frame, a delete without an answer, Cancel pressed twice, nothing said when the part is lifted) are fixed and tested, and were not reviewed again.

**The owner's decisions.** All of the first release is built: D1 joints changed by tapping (E, H1, H2); D2 Europe and UK, own sections and AI in front (B, F; VR shows and uses them); D3; D4 bends, cut list, CSV, bars to buy (L, E); D5 the menu and the search (E); D6 server, app, VR; D7 (P, and VR); D8. Both planner's choices too. **Not built, as decided:** end caps, gussets, base plates, American and aluminium sections (I), tees (no table).

**"Done when":** met for D2, E, F and H: CI passed on the last commit of #626, #628, #630, DIDSA-VR #150 and #151, D2 and E have their pictures, and the scope says what differs. F did not have to show pictures, and has none. P to G: the stage review.

**Saved files:** files written by the code of C, of D and G, and of F (three frames with choices, a mirrored one, two own sections) open in `main` with the same bodies, volumes and choices, and are written out again the same.
**Undo:** 24 random runs of 14 mixed changes, own sections among them, saved and opened on the way, undone to the start and redone: every answer and every mesh key was the same. This is the server's side; the app's Undo has its own tests.

**Never tested:** a phone, a real graphics card, a headset, the Pi (200 members, and sending to guests), guests on other devices or a slow line, a spreadsheet program opening the CSV, an AI model. They are in the owner's list.

**Left:** other loops in DIDSA-VR go through lists that have nodes as their keys, as the one that froze did (`drive_tool.gd`, `scenes_tool.gd`, `session_own_view.gd`, `face_highlight.gd`, `mates_tool.gd`). They are older than this plan, and whether a node can go while it is in one was not looked into. Worth a small session.

### Stage review, 31 Dec 2026 (P, A, B, M, C, L, D, G)

`/code-review high` on DIDSA-CAD from `b81ab19` to `61f9804`: every merge in between is this plan's. Five findings, all real, all fixed in the stage review's PR with a test each:

| Found | Fixed |
|---|---|
| Two posts that cross a rail within 0.01 mm of each other leave a middle piece of nothing. That error was not one that callers catch: the whole part answered 500 | It is caught: the frame says "could not be built", the rest of the part opens |
| While an earlier feature is edited, each mesh also built the **whole** part again, only for the numbers in the members' names | Rolled back, members have the section's name without a number |
| The panel said "0.0 kg", or too little, when a member has no material | "mass not known" |
| The app took a pattern's copy to lie on another line within 0.0001 mm, the server within 0.01 mm: such a line could light up and not be a member | 0.01 mm in both |
| In the section sheet, a refused typed size kept "Use" off for any section chosen after it, and a failed drawing for any catalogue size | Only a typed size needs its drawing |

`/code-review medium` on the fixes (PR #622): one finding, fixed with a test. While the part is rolled back, copies of a member (Mirror, Pattern, Move Body) had lost their name altogether.

**What sessions left for this review:**

| Note | Now | Why |
|---|---|---|
| G: refusals that name the wrong grades | **Fixed** | "Aluminium alloy", "aluminium 5083" and "stainless 2205" now name the grades of that metal. "Steel" for a stainless-only size was right: it offers steel sizes |
| G: about 10,000 characters more in every AI conversation | Leave | The prompt was about 27,000 tokens before; the tool group switches it off. The owner may want it off by default |
| G: how well a model writes the steps | Leave | Needs a key |
| D: last commit without a review | Read in full | No fault. **For E:** `FabricationState.withChanges` carries over changes of `sources` only. Once E changes members, joints or the gap, a refused change would lose what was tapped meanwhile |
| B: `0b62033` without a review | Read in full | No fault |
| B: UPN radii in whole millimetres | Leave | The script does not round: they are the publisher's |
| B: 113 sizes off their published kg/m | Leave | Listed, with reasons; the stainless ones need the owner's datasheets |
| L: a Boss on several targets that do not all touch | Leave | Rare, and the copy is reported in `not_counted` |
| L: source of the 316L density | Leave | Needs a datasheet (the owner owes one) |
| C: a sketch on a plane of a lost member stops the part's mesh | Leave | So does any lost sketch plane. One for the roadmap, for all features |
| C: a rare mirror case shows another section's name | Leave | Only the label and mass of one copy |
| A: round coped onto round, up to 40% over the speed goal | Leave | Once per different piece, then from the cache |
| M: assembly and VR meshes are not sent by changes; a very large body is sometimes sent again | Leave | No slower than before the plan; H looks at VR |

**Also seen, left for E:** each answer about a frame works out the `item` numbers, which builds the whole part: with slow features after the frame each tap waits for them. The app does not use `item` in the answer yet.

**Saved files:** files written by the code as merged with P, C and L open with the same bodies and volumes, and are written out again the same. (No mirror of a frame was in them.)
**Undo:** 50 random runs of 14 mixed changes (gap, joints, turn, mirror, section, anchor, shift, lines out and in, an edge, choices dropped), saved and opened again on the way, then undone to the start and redone: every answer and every mesh key was the same.

**The owner's decisions.** Built: D1 (default joints), D2 (Europe and UK; own sections in the file format and the server), D3, D4 on the server, D5 the menu, D6, D7, D8, and both planner's choices. **Waiting, as planned:** changing a joint by tapping, the app's cut list, CSV, bars to buy and bends, and the search for "weldment" (E); own sections in the app (F); tees (a table); VR (H).

**"Done when":** met for P, B, M, C, L and D. A: met but for round tube coped onto round (1.2 to 1.4 s and 1.15 s for a goal of 1 s). G: a table and a portal frame were built on a real server with no warnings from the frame (the 3D sketch step still names the loose feet); no model wrote the plan.

**Never tested:** a phone, the Pi (200 members), a real graphics card, a headset, a spreadsheet program opening the CSV, an AI model writing the steps.
