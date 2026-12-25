# Fabrications: worker briefs

Written 25 Dec 2026. **Method:** `docs/how-we-build.md`. **Scope:** `docs/fabrications-scope.md`. Evidence: `docs/fabrications-investigation.md`, sections 1.2, 3.3, 4.2 to 4.4, 5 and 6.

**Gate for the whole plan: the 3D sketch is merged, its whole-plan review is done, and the owner has said it works on their devices.** The manager writes that here, with the date, before session A starts.

## Progress

Base commits for the whole-plan review: to be recorded by the manager when session A starts.

| Session | Work | Model, effort | Why | Repos | Starts when | State |
|---|---|---|---|---|---|---|
| **A** | Backend: members and joints as shapes; the speed gate | Strongest, high | The one real risk of the plan | DIDSA-CAD | The gate above | |
| **B** | Sections and materials: tables, formulas, API | Mid-tier, high | The answer is settled; care with numbers | DIDSA-CAD | The gate above; beside A | |
| **C** | Backend: the feature, defaults, choices, files, cut list | Strongest, high | A saved format | DIDSA-CAD | A and B merged | Outline |
| **D** | Flutter: section sheet, picking lines, the members | Strongest, high | New picking in `part_screen.dart` | DIDSA-CAD | C merged | Outline |
| **Owner** | **Tries D on devices** | | | | D merged | |
| **E** | Flutter: joints by tapping, member changes, cut list, CSV, bars to buy | Strongest, high | A new interaction | DIDSA-CAD | The owner has tried D | Outline |
| **F** | The user's own sections, with AI in front | Mid-tier, high | | DIDSA-CAD | E merged | Outline |
| **G** | AI plans with fabrications | Mid-tier, high | | DIDSA-CAD | C merged | Outline |
| **H** | VR | Strongest, high | | DIDSA-VR | E merged | Outline |
| **I** | End caps, gussets, base plates; American and aluminium sections | To be planned | | Both | The owner has used the first release | Not planned |

## Reading as little as possible

The rules are in `docs/how-we-build.md`, section 8. For this plan:
- **Do not read this document whole.** The start line in `docs/how-we-build.md`, section 10, prints your part.
- **Line numbers are for `75c3859`. The manager brings them up to date before session A starts,** because the 3D sketch will have moved them.
- **Files too big to read whole:** those in `CLAUDE.md`, and the list in `docs/3d-sketch-worker-briefs.md` under this same heading.
- **Tests:** only your own while working. A and B add new files: leave the whole suite to CI, and wait for it before saying "done".

## Facts every worker needs

- Trials: `docs/fabrications-trials/fab.py` (section faces, members, cuts, copes) and `member_cuts.py` (mitres, three-way corner, bent tube, times). Run with `/opt/sdks/micromamba run -n didsa-backend python <script>.py`. Results: investigation, 3.3.
- A cut with two half spaces takes 33 to 47 ms on a square tube here; a cope 140 to 560 ms.
- Outside corner radius of cold formed tube: 2.0 t up to 6 mm thick, 2.5 t up to 10 mm, 3.0 t above. Inside radius = outside less t.
- The app is Y up. Millimetres.
- `_register_solids` (`backend/app/document/extrude.py`) names pieces `#0`, `#1` in order. **Not for members.**
- Materials: a material on a body is `MaterialAssignment` (id, name, density) in `Part.body_material_assignments`; the library itself is in the app (`client/lib/materials/`).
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
| `beam` | `h, b, tw, tf, r` |
| `tee` | `h, b, tw, tf, r` |
| `bar_round`; `bar_rect` | `d`; `h, b` (flat and square) |
| `own` | none; `outline` holds its loops of lines and arcs |

Section axes: `x` right along `b`, `y` up along `h`, 0,0 in the middle of the bounding box. **Where the line runs** (`anchor`): `1` to `9` as a phone keypad laid over the bounding box (1 top left, 5 the middle, the default), or `centroid`.

**Catalogue API:** `GET /document/sections` gives `{families: [{id, name, region, standard, source, shape, sizes: [{name, dims, kg_m, common}]}]}`. `POST /document/sections/outline {shape, dims}` gives `{loops, area_mm2, centroid, kg_m_steel, anchors}`, or 422 `invalid_section` with `reason`.

**Joints:** `mitre`, `through` (with `order`: who runs through first), `cope`, `flat`, `bend` (`radius`), `open`; each with `gap`.

## Brief A. Backend: members and joints as shapes, and the speed gate

**Goal.** A module that turns lines, sections and joint choices into clean solids, fast enough. **Not yours:** the feature, the API, files (C); section tables (B: use the shapes above with your own few sizes).

**Read:** the scope, sections 4 and 5; the investigation, 3.3 (lines 89-102) and 4.2 (lines 195-218); `fab.py` (62 lines) and `member_cuts.py` (51 lines).

**Gate, first,** in a trial script beside the others, results into the investigation, 3.3:
1. Speed: 200 square members, two mitres each, all the same and all different; then change one joint. **Aim: 200 with 10 different pieces under 1 s here, one joint changed under 0.2 s.** Report the all-different time as it is.
2. Four, six and eight members at one point, skew. A joint in the middle of a run with two braces.
3. Copes on an angle, a channel and a beam, and onto them. A gap at a cope.
4. A beam with tapered flanges.

What fails is refused for that joint, listed in the scope, and told to the owner. **If the speed aim is missed by more than three times, stop and ask.**

**Where to look** (`backend/app/document/`): `sweep.py` `_sweep_wire` 217-300; `boolean.py` (98 lines); `offset_process.py` (124 lines), only if something crashes the kernel.

**Build** (`backend/app/fabrication/`)
1. `section_shape.py`: an outline and a face for every shape in "Agreed", with radii; area and centroid by formula **and** by the kernel, which must agree.
2. `placement.py`: a member's frame from its line, `up`, turn, mirror and `anchor`. `up` is chosen once (scope, section 4) and given back to be stored.
3. `meetings.py`: which ends meet, which end lands on the middle of a member, which members cross. Pure geometry with one tolerance, no kernel.
4. `joints.py`: from a meeting and a choice to cuts: planes where planes will do, a real cope only where the shapes need it. Defaults as in the investigation, 4.2. A mitre with a gap; three or more in an order.
5. `build.py`: identical pieces are found **before** building, from section, length and cuts in the member's own frame, mirror images kept apart. Build once, place many times. A cache by that key.
6. Bent members: a run of lines with a radius becomes one piece, with its true length along the centre line.
7. For each piece: length, the angle at each end, volume and mass, and whether both ends are plain cuts.
8. Checks: valid, one solid, no overlap with its neighbours. A joint that fails falls back to a flat cut with a warning.

**Tests:** `backend/tests/test_fabrication_shapes.py`, `test_fabrication_joints.py`: volumes by hand for every shape and joint; no two members overlap, joined ones touch, and **each has the length worked out by hand** (a cut on the wrong diagonal passes the overlap test: it happened in the trials); unequal tubes mitred warn when their walls do not meet; each frame of the investigation's 4.1 built in square and in round tube; a member turned, mirrored and on each anchor; the pieces of a table are found to be alike.

**Done when:** the gate's numbers are written down, and the tests and CI pass.

**Say what you could not verify,** the Pi above all: give the owner one command to time it there.

## Brief B. Sections and materials

**Goal.** The catalogue, its API, and the materials. **Not yours:** 3D shapes (A), any sheet in the app (D).

**Read:** the investigation, section 6 (lines 248-277).

**Where:** `backend/app/main.py` 77-100 (`API_FEATURES`); `backend/app/document/gears_routes.py` 1-70 only (how a separate routes file is laid out); `client/lib/materials/`: `material_seed_data.dart` (83 lines), `material.dart` (121), `material_store.dart` (103).

**Build**
1. `backend/app/sections/`: one data file for each family, with standard, edition and the sources used. The first group of section 6: square, rectangular and round tube (cold formed; hot finished kept apart), angles, PFC, UPE, UPN, IPE, HEA, HEB, UB, UC, flat, round, square, tee.
2. **Take the dimensions from the standards' or stockists' tables. Do not copy another program's data file, and do not write a number from memory.** Two sources for each family. If a source cannot be reached from the session, say which and leave the family out: no guessed table.
3. A test that works out area and kg/m from the dimensions and compares them with the published kg/m: within 1%, or listed with the reason.
4. `common: true` on the sizes stockists really keep, so that the app can show those first.
5. The two calls in "Agreed". Typed sizes are checked: a wall that fits, radii that fit.
6. Materials: the list in section 6, with density, and strengths from a named source. **An installed app gets the missing built-in ones once,** and never changes one the user edited or brings back one they deleted.
7. Which materials each family is sold in.
8. `api_features`: `sections`.

**Tests:** `backend/tests/test_sections.py`; `client/test/` for the materials: a new install, an old install with edits, an old install with a deleted one.

**Done when:** the tests pass, and the PR has a table of families, sizes and sources.

**Say what you could not verify.**

## In outline

- **C, the feature.** `FabricationFeature` (members, sections, joint choices, defaults), its calls, body names, materials by default, following the sketch, lost lines, saved file, cut list and bars-to-buy answers. Lines come through `SketchOrEdgeRef` with `sketch_3d_ref`. A whole sketch can be picked: new lines in it become members by themselves.
- **D, section sheet and picking.** Recent and favourites, family, size, a drawing to scale, kg/m, material, typed size; tap lines, a sketch, or box select; members shown at once.
- **E, joints and lists.** Dots, pictures of that very corner, "same for the others like this"; `<` `>` for the size, turn, anchor grid; cut list, CSV, bars to buy.
- **F, own sections.** A closed 2D sketch used as a section; AI draws that sketch from words or a picture, through the provider or the hand-off that exist, and the user checks it.
- **G, AI plans.** A `fabrication` step: lines, section by name, material, joints by point name; unknown sizes answered with the nearest real ones; replaces the "Weldments" text (`client/lib/ai/ai_prompt_addons.dart`).
- **H, VR.** On the table, and at true size in the room.

## Hand-over

**25 Dec 2026, planner to manager.** Waiting for the 3D sketch and the owner's word. When it starts: check A and B against what the 3D sketch plan really built, above all the shape of `sketch_3d_ref`.

## Whole-plan review

(After the last session.)
