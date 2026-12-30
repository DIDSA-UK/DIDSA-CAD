# Wrap: a sketch laid on a curved face

Method: `docs/how-we-build.md`. Base commit, which the line ranges are for: DIDSA-CAD `85d3cfb` (D also DIDSA-VR `5b7708d`).

## Progress

| Session | Work | Model, effort | Why | Repos | Starts when | State, PR |
|---|---|---|---|---|---|---|
| **A** | The Wrap feature on the server | Strongest, high | New geometry with quiet ways to go wrong; the construction is proven (below) | DIDSA-CAD | The text tool's A merged | Built, PR #600 |
| **B** | The app's Wrap tool | Mid-tier, high | Follows Revolve's pattern in a very large file | DIDSA-CAD | A merged, and the text tool's B | Built, PR #602 |
| **C** | Drawing on the unrolled face | Strongest, medium | A new way of working; needs the owner's view after B | DIDSA-CAD | B used by the owner | No brief yet |
| **D** | Wrapped curves (cam grooves), and VR | Mid-tier, high | | both | B merged | No brief yet |

The order of both plans together, and why, is under Progress in `docs/text-tool-worker-briefs.md`.

Reviews: each session does `/code-review high` on its PR and `/code-review medium` on the fix commit.

## Scope

![Trial results: text on a cylinder, a pattern round a cone, a three-turn groove, text on a sphere](wrap-trial.png)

### What others have

From search results of the help pages (Dec 2026; the pages themselves could not be opened from the cloud session, so details may be missing).

| | Faces | What it makes | Placing it | Limits |
|---|---|---|---|---|
| **SOLIDWORKS** Wrap | Cylinder, cone, extruded (Analytical). Any face, by projecting (Spline Surface) | Emboss, deboss, scribe (the outline split into the face) | Where the sketch is; older help asks for a plane tangent to the face. Optional pull direction | Closed shapes only; must not overlap itself |
| **Onshape** Wrap | Cylinder, cone | Solid (new, add, remove, intersect), surface, split face | From the sketch, or by matching one point to another | "Trim to target" keeps it on the face |
| **Fusion** Emboss | Faces that unroll flat; several at once (Tangent Chain) | Emboss, deboss | Handles: across, along, turn | Often fails on tangent chains |
| **Inventor** Emboss | One cylinder or cone (Wrap to Face) | Emboss, engrave | From the sketch | One face; stops at a face square to it |
| **Creo** Wrap | Faces that unroll flat | Curves only | Sketch centre, or a coordinate system in it | Can trim at the edge |
| **NX, Solid Edge** | Cylinder, cone (Solid Edge also a ring, with stretching) | Curves only; then extrude or offset | Tangent plane | Several steps |
| **CATIA** Develop | Surfaces of revolution | Curves | Choice of how distances are measured | |
| **Rhino** FlowAlongSrf | Any | Bends finished shapes | A flat base matched to the target | Stretches |
| **FreeCAD** (Curves add-on) | Any one face | Faces, extrusion with offset and thickness | Stretched to the face's own limits | Sizes are not kept |

**What is expected:** sizes kept true on the face, raise and cut in one step, text accepted, trimmed at the edge. **Where they annoy:** needing a tangent plane, guessing where it will land, and drawing without seeing the face.

### Ours

One feature, **Wrap**: a sketch, a curved face, and what to make of it.

- **Makes:** Raise, Engrave, New body, or a Surface (for Thicken, Split and the other surface tools).
- **Faces:** cylinder (outside, or inside a hole), cone, sphere, ring (torus, so also most fillets). One face at a time.
- **Sketch:** any closed shapes, with holes, and text. All of them, or picked ones.
- **Placing: pressed straight down.** The sketch lands on the part of the face under it, sizes true on the face. No tangent plane: any plane that roughly runs along the axis will do, XZ through the middle included. Then: Other side, Turn (degrees round), Mirrored.
- **Follows** the sketch and the face when they change, as any feature.
- **Trimmed** at the edge of the face. May go round more than once if it does not run into itself (a screw groove).

### Decisions (2, one face at a time and the way through the app in brief B: agreed by the owner, 30 Dec 2026; the others are the planner's)

1. **One tool**, not a "wrap" that then needs an extrude. The Surface output keeps the two-step way open.
2. **On cones, spheres and rings a level line stays level.** Unrolling a cone truly would bend a line of text into a curve. The price: shapes are slightly wider or narrower away from the sketch's own height (on a 10° cone of 20 mm radius, 0.9% for each mm along it).
3. **Heights are square to the face,** so letters stand up all round. A single pull direction for moulds is later.

### Later, not in this plan

- Freeform faces, and several faces at once (a rounded box). There a shape must be projected or stretched. For raising up to a freeform face, Extrude "up to face" exists.
- Splitting only the face (for colour); a pull direction; draft on the sides; true unrolling of a cone.

### What was tried

A trial outside the app, on the kernel we ship:

- **It works, exactly.** "Rab8 QS&g" in all 20 fonts, raised and engraved 0.8 mm on a 40 mm cylinder: volumes right to 0.001%, results valid, and a later feature fuses onto them. Also right: inside a hole, cones of 10° and -35°, a sphere, a ring, 80 squares all round, a band exactly once round, a groove and a rib of three turns, a face with a hole in it and a slanted end. One wrapped letter as a Surface went through today's Thicken. 1 to 5 s each.
- **Three faults it showed**, all in brief A:
  1. **Our fuse helper marks solids as broken.** `_prepare_for_boolean` (`extrude.py` 1768) turns freeform faces into patches and leaves edge flags unset. This is so today for every swept body.
  2. **Shapes that touch or overlap must be joined before they are used.** Otherwise walls with no thickness are left inside, while the volume is right **and the kernel calls the solid valid**. Only asking whether points are inside shows it.
  3. **Overlapping letters**: Marcellus "&g". Wrong on flat plates today too (0.08%, invalid result); the text tool's brief A fixes that side.

### As built (session A)

- The edges a fuse's conversion makes get their flags set; `breplib.SameParameter` is used only on the few whose curves really disagree, so the sweep test stands as it was.
- Within 2 mm of the face's edge a tool starts on the face itself, not 0.2 mm past it: below a slanted end or beside a cross hole a raised shape would stick out, and an engraving would nick a shoulder that leans over. Everywhere else it goes 0.2 mm past, as planned.
- A ball is measured round the sketch's y, not round the kernel's axis. When they differ, the face's edges are followed in space and laid flat within 1e-7 mm; every other face is unrolled exactly.
- The conversion before a fuse leaves planes alone, so flat faces stay flat when something is added after a wrap.
- `height` may be left out (1 mm). The unrolled route also takes `rollback_excluded_feature_ids`, for the app while an earlier Feature is edited.
- Pattern and Mirror take a Wrap (raise, engrave), as they do a Revolve. Thicken takes a surface in several pieces, one piece at a time; Offset Surface still refuses it.
- Engraving: a part of the sketch off the face is left out whole when there is material over any of it.

## Reading as little as possible

The rules are in `docs/how-we-build.md`, section 8. For this plan:
- Do not read this document whole. Your start line prints the part you need.
- Read only the line ranges your brief gives. They are for DIDSA-CAD `85d3cfb`. If a line has moved, `grep -n` the symbol and read as many lines from there. The text tool's sessions merge before yours, so expect that.
- Files too big to read whole, besides those in `CLAUDE.md` (tokens): `backend/app/document/` `schemas.py` (55k), `extrude.py` (53k), `models.py` (50k), `native_format.py` (36k), `graph.py` (17k).
- Tests: only your own while working. Once at the end, because they touch shared code: A the backend core suite, B the client suite. Leave the gear tests, the Docker image and everything else to CI.
- The trial under "What was tried" need not be repeated.

## Facts every worker needs

- No support for older files or older servers is wanted (owner, 30 Dec 2026).
- Face references heal themselves: `subshape_identity.py` walks a Feature's fields, so a `SubShapeRef` in a new Feature is followed without more code.
- A profile carries `islands`: the pieces of a Text that stand in its holes (the middle of an "o" cut in a plate, the "c" in "©"). Whatever fills a profile goes through `with_islands(profiles)` (`backend/app/sketch/profile.py`), or those pieces are lost; whatever only follows outlines uses `with_outlined_islands`, which leaves the middles out.
- "Up" on the face is away from the material: outwards on a shaft, towards the middle in a hole.

## Agreed between sessions

**`POST /document/parts/{part_id}/wrap-features`, `PATCH .../wrap-features/{feature_id}`** (a PATCH takes any of them; type `wrap` in the feature list):

| Field | Values, default | Meaning |
|---|---|---|
| `sketch_feature_id` | required, not changed by PATCH | |
| `profile_refs` | as in Revolve, `[]` = all | |
| `face_ref` | a face reference | the curved face |
| `output` | `raise`, `engrave`, `body`, `surface` | |
| `height` | > 0, mm | up for `raise` and `body`, down for `engrave`; not used for `surface` |
| `other_side` | false | the far side of the face |
| `turn_degrees` | 0 | round the axis, right-handed about the sketch's upward direction |
| `mirrored` | false | left and right swapped in the sketch before it is laid down |

`raise` and `engrave` act on the face's own body: there is no list of target bodies.

**Where it lands.** The face has an axis (a sphere: its centre and the sketch's own y direction). *Forward* is the sketch's normal with its part along the axis taken off. The side used is the one the sketch lies on; if its plane passes within a tenth of the radius of the axis, the side forward points to. `other_side` swaps it. The line of the sketch that lies over the axis lands on the middle line of that side. Distances from that line are measured round the face, distances along it along the face, both true at the height of the sketch's origin, which lands straight under itself. Nothing is reversed. If the face does not reach the origin's height (above a ball, past the tip of a cone), the height of a place in the middle of the face takes its part; for a whole ball that is its centre.

**Refused, 422**, `detail.type`, each with a `message` for the user:

| | When |
|---|---|
| `wrap_face_not_supported` | not a cylinder, cone, sphere or torus |
| `wrap_sketch_not_along_axis` | the sketch's normal is within 45° of the axis (not for a sphere) |
| `wrap_overlaps_itself` | it goes round and runs into itself |
| `wrap_too_deep` | `height` reaches the axis (engraving a shaft, raising in a hole) or a ring's middle circle |
| `wrap_past_the_end` | it reaches a cone's tip or within 10° of a sphere's pole |
| `wrap_misses_face` | nothing is left after trimming |
| `wrap_failed` | the kernel failed |

**`GET /document/parts/{part_id}/bodies/{body_id}/faces/{index}/unrolled?sketch_feature_id=...`** answers `{"outline": [[[x, y], ...], ...], "period": mm or null}`: the face's edges in that sketch's coordinates, for the app to show; `period` is once round. Same 422s.

## Brief A. The Wrap feature on the server

**Goal.** `WrapFeature` as agreed above, exact, and safe to build on. **Not yours:** the app, open sketches, freeform faces.

**Read, in `backend/app/document/`:** `spring_routes.py` whole (the pattern for routes in their own file); and:

| File | Symbol, lines |
|---|---|
| `revolve.py` | `_thin_revolve_solid`, `resolve_revolve` 200-285 |
| `extrude.py` | `_text_world_transform` 226-261; `face_for_profile` 458-483; `select_profiles` 1282-1346; `_boolean_op_failed` 1607-1628; `_run_fuse`, `_needs_bezier_preparation`, `_prepare_for_boolean` 1723-1790; `_apply_boss_or_cut` 1876-1942; Revolve in `resolve_feature_tool_shape` 2087-2100; in `_apply_feature_to_bodies_impl`: `SurfaceFeature` 2436-2465 (how a surface is kept), Revolve 3019-3037 |
| `models.py` | `RevolveFeature` 998-1058 |
| `schemas.py` | `RevolveFeatureCreate` to `RevolveFeatureResponse` 1370-1437 |
| `graph.py` | `resolve_feature_produces` 199-240; in `build_feature_graph` 677-680 (Revolve), 774-776 (Spring); `_revolve_dependencies` 790-806 |
| `native_format.py` | Revolve in `_feature_to_dict` 1635-1650, in `_feature_from_dict` 2072-2085 |
| `router.py` | `_subshape_ref_to_domain`, `_subshape_ref_to_schema` 600-607; `_validate_target_body_ids` 2121-2174; `_validate_face_ref` 2317-2329; where the routers of other files join 11539-11550 |

**Build**
1. **The fuse helper.** Set the edge flags after `_prepare_for_boolean`'s conversion. `breplib.SameParameter(result, 1e-6, True)` makes sweeps and wraps valid, and 389 sweep, merge, mirror and boolean tests pass with it, but one shifts by 1.3 parts in a million, over its limit of 1 (`test_safe_fuse_correctly_reuses_an_already_fused_swept_operand`). Look first for a repair that sets flags without moving edges. Do not loosen that test without saying so in the PR.
2. **`wrap_layout.py`**, no OCCT: from the axis, the radius and the sketch's plane to the numbers of "Where it lands". Test it alone.
3. **`wrap.py`.** Do everything that can be done flat, flat:
   - `face_for_profile` for each profile, brought into the sketch's own x and y. Join those that touch or overlap (fuse, then `ShapeUpgrade_UnifySameDomain`).
   - Unroll the face: each edge's curve in the face (`BRep_Tool.CurveOnSurface`), scaled to millimetres. For a face that closes on itself, join as many copies side by side as the sketch needs.
   - **Raise, body, surface:** keep what lies on the unrolled face. **Engrave:** keep also what runs off it, unless there is material there (a shoulder): test each offcut's upper part against the body. Without this a letter cut across a hole's edge leaves slivers.
   - Cut what is wider than half a turn into half turns. Pieces that overlap when moved by a whole turn: `wrap_overlaps_itself`.
   - Each piece becomes a solid by the construction below; pieces that touch are **fused into one tool first**.
4. **Fuse with `_run_fuse`, not `_safe_fuse`,** checked against the volume you can work out. Let the tool go 0.2 mm (at most a quarter of the wall) into the body when raising, and 0.2 mm out when engraving: faces that coincide exactly are where booleans fail. `body` and `surface` start on the face itself.
5. The Feature everywhere Revolve is: models, schemas, `wrap_routes.py`, graph (it depends on the sketch and on the face's body), `compute_part_bodies`, saved files both ways, target bodies for later features. `produces` is a surface for `output: surface`. A failure when rebuilding leaves the feature out with a warning, as Sweep does.
6. The unrolled route. `sketch.wrap` in `API_FEATURES` (`main.py` 80).

**The construction that worked.** With `u` the angle round the face and `v` the kernel's second parameter, a sketch point is `u = u0 + x*ku`, `v = v0 + y*kv`:

| Face | ku | kv | The same face, `d` further out |
|---|---|---|---|
| cylinder, radius r | 1/r | 1 | radius r+d |
| cone, r at the origin's height, half angle a | 1/r | 1 | radius r + d cos a, its origin moved -d sin a along the axis |
| sphere, R, origin at latitude b | 1/(R cos b) | 1/R | radius R+d |
| ring, R and r, origin at v0 | 1/(R + r cos v0) | 1/r | small radius r+d |

Make your own surface, with its seam opposite the piece. Because the stretch is the same everywhere, it is exact on the control points of a B-spline:

```python
b = geom2dconvert.CurveToBSplineCurve(Geom2d_TrimmedCurve(geomapi.To2d(curve, plane), first, last))
for i in range(1, b.NbPoles() + 1):
    p = b.Pole(i); b.SetPole(i, gp_Pnt2d(u0 + p.X() * ku, v0 + p.Y() * kv), b.Weight(i))
# for the lower and the upper surface: vertices shared by (u, v), then
edge = BRepBuilderAPI_MakeEdge(b, surface, v1, v2, b.FirstParameter(), b.LastParameter()).Edge()
breplib.BuildCurves3d(edge, 1e-6, GeomAbs_C1, 14, 200)
# side face: brepfill.Face(lower_edge, upper_edge). Caps: BRepBuilderAPI_MakeFace(surface, outer_wire, True), holes added.
# then BRepBuilderAPI_Sewing(1e-5), ShapeFix_Solid().SolidFromShell, breplib.OrientClosedSolid, breplib.SameParameter(solid, 1e-6, True)
```

A side that is flat (a sketch line along the axis; on a cylinder also one square to it) should be a real plane, so that it can be sketched on.

**Tests, `test_wrap_feature.py`** (through the API):
- A flat area F on a cylinder of radius r gives a volume of F(r₂² - r₁²)/2r. Check rectangle, circle with a hole, and text in three fonts with Marcellus "&g"; raised, engraved; outside and in a hole. For cone, sphere and ring integrate numerically.
- **Points, not only volumes:** for the band and the three-turn groove, points just before, on and just after each joint are all outside the body (`BRepClass3d_SolidClassifier`). This is the only check that saw fault 2.
- Every result passes `BRepCheck_Analyzer`, also after an Extrude fused onto it and a hole cut through it.
- Where it lands: a small square at (3, 5) in the sketch, for planes XY, XZ, YZ and one offset, with each of `other_side`, `turn_degrees`, `mirrored`: the middle of the raised face is where the rules say.
- Trimmed at the end of a shaft, at a cross hole, at a shoulder (engraving does not cut into it).
- Each 422. Save and open. The sketch or the shaft's radius changed: it follows. A Surface of one shape goes through Thicken; one of several gives a Compound, which Offset Surface refuses today: make sure Thicken takes it.

**Done when:** those and the core suite pass, and the PR says how long nine letters and 80 squares take.

## Brief B. The app's Wrap tool

**Goal.** Wrap from the feature list or from a selected sketch, with a preview, and editing later. **Not yours:** the server, the unrolled guide in the sketcher (C), VR.

**Read, in `client/lib/`:** `viewport3d/revolve_panel.dart` whole (3k), `docs/flutter-widget-test-lessons.md` (4k), and:

| File | Symbol, lines |
|---|---|
| `viewport3d/part_screen.dart` | `_revolveSelectionFilter` 8525-8552; `_offsetSurfaceActive` to `_cancelOffsetSurfaceSourcePicker` 11999-12100 (a tool that asks for a face); `_startRevolveSketchPicker`, `_onRevolveSketchPicked` 19460-19500; Revolve in `_openFeatureForEdit` 19795-19830; `_openRevolvePanel` to `_cancelRevolve` 21847-22060; `revolve-panel-slot` in `_buildScaffold` 36180-36215 |
| `viewport3d/feature_picker_sheet.dart` | `FeaturePickerAction` 20-55; `kFeatureGroups` 195-262 |
| `viewport3d/feature_context_menu.dart` | `FeatureContextMenuAction` 45-60; `showRevolve`, `canRevolve` 140-200 |
| `viewport3d/feature_tree_helpers.dart` | the names 75-90, the icons 165-180 (`grep -n revolve`) |
| `viewport3d/selection_actions.dart` | `grep -n face` |
| `api/document_api_client.dart` | `createRevolveFeature`, `updateRevolveFeature` 5334-5400 |

**The way through**
1. Draw a flat sketch, on any plane that runs roughly along the axis.
2. Start Wrap: the sketch's own menu, beside Extrude, Revolve and Sweep; or Add, then Wrap, then pick the sketch. A sketch with several shapes asks which, as Extrude does.
3. "Tap a curved face". Faces that cannot be used say why when tapped.
4. The result shows at once, raised 1 mm, with the panel open. Raise / Engrave / New body / Surface is a switch there, not another feature; the rest below it.
5. Done. One "Wrap" in the build tree. Opening it brings the same panel back, and Raise can become Engrave then.

Also: with a curved face selected, "Wrap" among its actions, which then asks for the sketch.

**Build**
1. `WrapPanel` in its own file: Raise / Engrave / New body / Surface; Height (not for Surface); Face ("Tap a curved face" until there is one); Other side; Turn; Mirrored. The face is picked in the viewport, faces only.
2. Its state in one small class in its own file, not twenty more fields of `part_screen.dart`; there, only the entry, the edit and the panel's place.
3. The way through above; the preview follows changes; Cancel leaves nothing behind.
4. The server's `message` is shown in the panel, and what was typed stays.
5. The feature list ("Wrap", beside Extrude, Revolve and Sweep), the build tree's name and icon (a new SVG in the style of `feature_revolve.svg`), the sketch's menu, and a curved face's actions.

**Tests:** `wrap_panel_test.dart` (each control; Height hidden for Surface; an error shown; 360 px wide without overflow), and in `part_screen_test.dart` make, edit and cancel with the requests that are sent.

**Done when:** those pass, `flutter analyze` is clean and the full suite passes once.

## Not yet briefed

- **C. Drawing on the unrolled face.** Select a curved face, "Sketch to wrap": a sketch opens in front of it with the face's unrolled outline as a faint guide, its holes and ends in their places and a line for once round, so that you see where things will land. The route is in A. None of the packages above was found to do this.
- **D. Wrapped curves.** An open sketch wrapped as a Curve, to sweep along: cam grooves, wire paths. And Wrap on the VR design table.

## Hand-over

30 Dec 2026: the planner's work is done. Next: Wrap A, once the text tool's A is merged. C and D are briefed after the owner has used B.

## Whole-plan review

Together with the text tool's: `docs/text-tool-worker-briefs.md`, "Whole-plan review". The code review is done (30 Dec 2026); the check against the owner's decisions is not.

## The owner's checks

- [ ] After B, on the phone: a name on a mug-sized cylinder, raised, then engraved; a pattern all round.
- [ ] A printed piece: are the letters' sides clean?
