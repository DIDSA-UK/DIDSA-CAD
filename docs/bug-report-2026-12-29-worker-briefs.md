# Bug report 29 Dec 2026: worker briefs

Scope: the owner's nine findings while testing the app. Six were small and are fixed on the branch this document came with (`docs/status.md`, 29 Dec 2026, "Bug report"). The other three need a session: **A** (one of them) and **B** (two that share their code). **C** is what the owner decided the same day about planes made with New Plane.
Method: `docs/how-we-build.md`.

## Progress

Base commit for the review of both together: the commit on `main` that brings this document. The line numbers below are for the same commit. DIDSA-VR: `25d1364`.

| Session | Work | Model, effort | Why | Repos | Starts when | State |
|---|---|---|---|---|---|---|
| **A** | Hide and show one body of a feature | Strongest, high | Saved files, a shared API, and two apps | DIDSA-CAD, DIDSA-VR (check; a PR only if needed) | This document is on `main` | Merged (DIDSA-CAD #592, DIDSA-VR #147) |
| **B** | 3D sketch lines and points for New Plane and for 2D sketches | Strongest, medium | The design is settled below; many call sites | DIDSA-CAD | A merged (both change `router.py`, `native_format.py` and `part_screen.dart`) | Merged (#593) |
| **C** | Planes made with New Plane: a size that suits the part, and handles to change it | Strongest, high | A new touch control on top of the busiest gestures; saved with the part | DIDSA-CAD | B merged (the same files, and B adds a kind of plane) | Merged (#594) |

## Reading as little as possible

The rules are in `docs/how-we-build.md`, section 8. For this plan:
- Do not read this document whole. Your start line prints the part you need.
- Read only the line ranges your brief gives. They are for the commit that brought this document to `main`. If a line has moved, `grep -n` the symbol and read as many lines from there.
- Files too big to read whole, besides those in `CLAUDE.md`: `backend/app/document/native_format.py`, `models.py`, `create_plane.py`, `graph.py` and `schemas.py` in the same folder, `client/lib/sketch/sketch_screen.dart`. `docs/3d-sketch-scope.md` is not needed: what matters is below.
- Tests: only your own while working. Each session runs the backend core suite, `flutter analyze` and `flutter test` once at the end.

## Facts every worker needs

- **Body ids:** a feature's bodies are `<feature id>` when it makes one, `<feature id>#0`, `#1`... when it makes several. `graph.base_feature_id` takes the end off. The number comes from the order of the solids, so an edit of the feature can move it to another body; nothing in the app promises more than that (`body_appearances` and `body_names` live with the same).
- **Saved files:** new keys are additive, written only when not empty, read with `.get`. No version bump and no migration.
- **`API_FEATURES`** in `backend/app/main.py` (from line 78): add a name for new behaviour, so that an app on an older server can tell.
- **Licences:** no code goes from `backend/` to `client/`.
- **In `part_screen_test.dart`** the fake server is `_FakeDocumentBackend`; the visibility tests are in the group "Hide / Show is Part state" (`grep -n`).

## Agreed between sessions

- A adds `Part.hidden_body_ids` and `body_ids` on `PATCH /visibility`. B does not touch visibility.
- B adds `sketch_3d_line_ref` and `sketch_3d_point_ref` to a Create Plane. A does not touch planes.
- C adds `extent` to a Create Plane, for every kind of plane, B's too.

## Brief A. Hide and show one body of a feature

**Goal.** One Extrude of two separate shapes makes two bodies, listed on two rows of the feature tree. Hide on one row hides both (owner, 29 Dec). It must hide only that body: in the tree, in the viewport, in the menus, in the saved file, and in VR's world.

**Cause.** Hide / Show is kept by feature everywhere: `Part.hidden_feature_ids`, and `_hiddenFeatureIds` in the app. The eye of a body's row toggles the feature that made it.

**The rule to build (settled, do not redesign)**
1. New `Part.hidden_body_ids: set[str]`, beside `hidden_feature_ids`. **A body is hidden when its feature is in the first set or it is in the second.**
2. `PATCH /parts/{id}/visibility` also takes `body_ids`. Hide adds them. **Show of a body whose whole feature is hidden** shows that body and leaves the others hidden: the server takes the feature out of `hidden_feature_ids` and puts the feature's other bodies into `hidden_body_ids`. The server does this, so both apps get it.
3. Hide or Show of a **feature** (or a whole category) clears that feature's ids from `hidden_body_ids`. So the state stays simple, and an app that knows only features still works as before.
4. When every body of a feature is hidden one by one, turn it into the hidden feature (same picture, and an older app then agrees).
5. A feature with one body has a body id equal to its feature id: treat it as the feature, never as an entry in `hidden_body_ids`.
6. An id whose body no longer exists hides nothing and is no error. Clear a feature's ids when it is deleted.
7. The response of `PATCH /visibility` and `PartResponse` carry `hidden_body_ids`. Feature flag: `visibility.bodies`.

**Where, backend** (`backend/app/document/`)
- `models.py` 3515-3530 (the fields), 3585-3620 (what a delete clears: two places).
- `schemas.py` 118-130, 150-175 (`PartVisibilityUpdate` is just above the response).
- `router.py` 575-592 (Part answer), 3905-3951 (`set_part_visibility`), 10230-10310 (mesh of a Part), 10505-10532 (assembly glb: already works by body id once `hidden` is known).
- Others that ask "is this body hidden": `face_owner.py` 130, `file_solids.py` 219 (the slicer's bodies), `sketch_lines.py` 65 (features only: no change). **Put the question in one function** (`body_is_hidden(part, body_id)`) and use it in all of them. Check with `grep -rn hidden_feature_ids backend/app`.
- `native_format.py` 2655-2670 (write), 2905-2910 (read), 2970-2976 (the top-level copy that older apps read: leave as features), 3016-3030 (migration: no change).
- `feature_insert.py` 60-75: what is copied when a feature is brought in from a file; `graph.py`: only `base_feature_id`.

**Where, app** (`client/lib/`)
- `api/document_api_client.dart` 60-155 (`PartDto`, `PartVisibilityDto`), about 4100-4150 (the `PATCH`).
- `viewport3d/part_screen.dart`: 1445-1475 (`_visibleBodies` and its cache: a hidden body must also leave it, and the ghost while selected still works), 2160-2260 (the state and `_setFeaturesHidden`; the change is shown at once and put right by the server's answer, keep that), 2368-2400, 2454-2520 (category chips, `_anythingHidden`: some bodies hidden is "partial"),
  2830-2850, 12207 and 15300-15440 (what a mesh request sends), 16700-16755 and 20090-20110 (long-press menus on a body), 20432-20495 (multi-select Hide), 20750-20825 (row menu), 28145-28235 (toggle, and after a delete), 33300-33350 and 33590-33610 (the tree's rows and their eyes).
- Surfaces and curves (`20181`, `20217`) stay by feature.
- The tree itself (`viewport3d/assembly_tree_view.dart` and its model) only reports which row's eye was tapped. It should need no change; the row already knows its body id. If a feature row stands for several bodies, its eye shows hidden only when all are.
- A server without `visibility.bodies`: the app keeps today's behaviour (the feature).

**VR check** (`DIDSA-VR`, read only these): the world gets hidden bodies from the glb's `hidden_body_ids` (`scripts/mesh_identity.gd` 95-115, `scripts/hidden_bodies.gd`), so it should work with no change. The design table works by feature: `scripts/main.gd` 3390-3425, `scripts/native_compose.gd` 350-375, `scripts/design_table/table_build.gd` 160-175, 200-295.
Check two things: a save from VR keeps `hidden_body_ids`; Show in VR of a feature with one hidden body shows all its bodies. Fix there only what fails, in its own PR.

**Tests.** `backend/tests/test_part_visibility.py` (extend): one of two bodies hidden, in the mesh, the glb's `hidden_body_ids` and the slicer's file; each of rules 2 to 6; save and open; an old file. App: `client/test/part_screen_test.dart`, same group: the eye on one body's row hides one row and sends `body_ids`; the long-press menu says Show for the hidden one and Hide for the other; the Bodies chip is partial; multi-select with one body of two; an older server.

**Done when**
- [ ] The two bodies of one Extrude hide and show separately from the tree, the long-press menu and multi-select, and stay so after save and open.
- [ ] The Visibility chips, Show all, and hiding the feature's own row still do what they did.
- [ ] A hidden body is not in the slicer's or an exported mesh where a hidden feature's body was not, and nowhere else differs.
- [ ] VR checked as above; the PR says what was run.
- [ ] Both reviews: `/code-review high` on the PR, then `/code-review medium` on the commit that fixes its findings.

**Cannot be verified by you:** a phone, a headset, the owner's own files.

## Brief B. 3D sketch lines and points for New Plane and for 2D sketches

**Goal.** Two findings of 29 Dec:
1. **New Plane does not take a line of a 3D sketch.** Wanted: a line and one of its ends give a plane square to the line there (a tube's profile plane; also on the roadmap for Fabrications). In the 3D sketch plan this was left out because the server had no such plane.
2. **In a 2D sketch, making a point coincident with a point of a 3D sketch is refused with a 404.** Wanted: the 3D point is taken into the sketch as a reference, and the relation holds, also when the 3D sketch changes later.

### Part 1: the plane

**Server.** `CreatePlaneFeature` gets `sketch_3d_line_ref: Sketch3DEntityRef | None` and `sketch_3d_point_ref` (`models.py` 449-456 and 623-700). They are for `NORMAL_TO_LINE_AT_POINT` only, **both or neither**, instead of `line_ref` and `point_ref`. The point has to be an end of the line: `point_not_on_line` otherwise. The line's direction goes from its `a` to its `b`.
- `schemas.py` 935-1012 (three classes); `router.py` 3345-3385 (`_all_other_create_plane_fields_empty`: add both, or other types would accept them), 3540-3625 (validation), 8020-8060 (create), 8095-8165 (update), about 1020-1030 (the answer). The checks of a 3D reference (kind, exists, no loop) are already there for `AxisRef` and `PointRef`: `grep -n "sketch_3d_ref" backend/app/document/router.py` and use the same helpers.
- `create_plane.py` 1185-1233 (`resolve_create_plane_from_bodies`): places from `sketch_3d.line_ends` and `point_position` (`sketch_3d.py` 224-240). `plane_geometry.py` 431-476 shows the plane to make (`arbitrary_perpendicular_basis`); share the last lines, do not copy them. A line of no length: the error the other plane types use.
- `graph.py` 1140-1195: the dependency on the 3D sketch. `native_format.py` about 1577 and 2014, optional keys.
- `lost_entities` (`sketch_3d.py` 245) finds the new fields by itself (`find_refs`); test that a deleted line gives `line_missing`.
- `API_FEATURES`: `plane.sketch_3d_line`. The AI plan's checks (`test_ai_plan_validate.py`) are out of scope.

**App** (`client/lib/viewport3d/part_screen.dart`)
- 22690-22760 `_onCreatePlaneTapped` already pairs one point and one line. 22965-22995 makes the call: `_sketchIdForFeatureId` is null for a 3D sketch, so it does nothing today. Send the 3D references there. Line and point from two different sketches: say so in words, as now for 2D.
- 18597-18680: `_gathering` is one kind (`sketchPoint` after "Plane", 18891 and 23138; `sketchLine` for Fill Surface, 18827 and 18856), and a line tapped after "Plane" gets "Plane does not take a line of a 3D sketch". Make it a set, so that Plane takes both. Change the hint at 18893 to name it.
- Edit of such a plane: 23000-23060. `selection_actions.dart` about 269 (`contextActionsFor`): Create Plane is offered for the pair.
- `api/document_api_client.dart`: `grep -n "createCreatePlaneFeature\|updateCreatePlaneFeature\|pointRefs"`.
- One line alone still offers nothing: which end is meant is not known. Do not guess.

### Part 2: the 404

**Cause, checked in the code.** In Select, `PartViewport` hovers and picks the geometry of **all** sketches (`part_viewport.dart` 6183-6195, `widget.sketchGeometries`), but `_handleEmbeddedSelectionToggle` (`client/lib/sketch/sketch_screen.dart` 2177-2228) uses only `entity.sketchEntityId` and never looks at `entity.sketchFeatureId`. So the other sketch's point is "selected" by an id this sketch does not have, and
`POST /sketch/.../constraints` answers 404 "Something it refers to is no longer in the sketch". **The same happens with a point or line of another 2D sketch.** The snap the owner saw was the highlight of the hover; nothing was tied to the 3D point.

**Build.** The rule is the one for a body's corner (`_tapOnBodyEntity`, `sketch_screen.dart` 2076-2100): aimed at, it becomes a pinned reference that follows its source, with no undo step and no Convert mode.
- **App, `sketch_screen.dart`:** in the toggle, an entity whose `sketchFeatureId` is not the open sketch's (its key is `_controller.sketchId ?? 'active-sketch'`, 2987) goes to a new `SketchController.ensureReferenceSketchEntity(featureId, entityId)`, and what that made is selected. The same in Draw for a **point** (it draws from the reference), and in Dimension. `preferEntityPickIncludesOtherSketches` (1861) is on only in Convert today.
  A line's midpoint (`mid:` ids) or a pattern's copy of another sketch: a midpoint is not taken, say so; a copy works by its expanded id. A sketch later in the tree: the message that Convert gives. **Never select an id the sketch does not have.**
- **App, `sketch_controller.dart`:** model it on `ensureReferencePoint` and `ensureReferenceEdge` (15111-15155): `_api.convertSketchEntities(..., entityIds: [id], reference: true, construction: true)`, drawn by `_drawConvertItems` as in `pickConvertSketchEntities` (15757-15795) but without `_recordConvertUndo`. The server gives the same copy when asked again.
- **App, `part_screen.dart` 31640-31647:** `_sketchFeatureIdsRelativeTo` counts only features of type `sketch`, so Convert refuses a 3D sketch as "not earlier" even when it is. Add 3D sketches (`f.sketch3D != null`), only for `earlier: true`; check who else reads the later set.
- **Server, `router.py` 7000-7100 `convert_sketch_entities`:** answers 404 `source_sketch_missing` for anything that is not a `SketchFeature`. Take a `Sketch3DFeature` too: its points (and `origin`) and its lines. Without `entity_ids`: every line that is not construction, and every loose point.
- **Server, `projected_curves.py` 295-400:** `project_source_entity` does the same for one entity, and **the refresh uses it** (`create_plane.py` 1076), so a copy follows its 3D sketch as soon as this works. Points through `world_point_to_basis`; lines through `sketch_3d.line_edge` and `project_edge_onto_sketch`. Places from `sketch_3d.solve_sketch` with the features before the source, as `source_sketch_basis` does for a 2D one; cache by source as now.
  A line square to the sketch plane has no length there: `source_degenerate`, and the app says in words that it can only be taken as a point. Bends: corner to corner, as `line_ends`.
- **No dependency** on the source sketch is added (`graph.py` 476-484 says why: owner's decision of 19 Nov 2026; deleting the source keeps the copy and marks it lost).
- **Loops:** only an earlier sketch can be a source, but a 3D sketch can be edited later to follow a body that this 2D sketch makes. Check that this is refused or cannot happen (`depends_on_this_feature` in the router and `graph.py`; the order rule in `source_is_upstream`). Write the test.
- `API_FEATURES`: `convert.sketch_3d`. With an older server the app shows its message, not a bare 404.

**Tests.** Backend: `test_stage_c2_create_plane.py` or a new `test_create_plane_sketch_3d.py` (sloping line, both ends, `origin`, not an end, deleted line, save and open, edit of the 3D sketch moves the plane, a sketch on it extrudes, a loop is refused); `test_convert_sketch_entities.py` (3D points and lines onto XY, a sloping plane and a face; follows a moved 3D point; asked twice; the line square to the plane; deleted source; loop).
App: `part_screen_test.dart` (Plane, then 3D line and point), `sketch_controller_test.dart` (reference made once, no undo step), a `sketch_screen` test: Select, a tap on another sketch's point (2D and 3D), then Coincident sends an id of this sketch.

**Done when**
- [ ] A 3D line and its end make a plane that follows the 3D sketch.
- [ ] A 2D point made coincident with a 3D sketch's point, or another 2D sketch's, holds and follows; no 404.
- [ ] `docs/3d-sketch-scope.md`: the two "does not exist yet" notes (`grep -n "square to a 3D line\|a plane across a line"`) and the line in `docs/roadmap.md` ("square to a sloping 3D line") are put right.
- [ ] Both reviews: `/code-review high` on the PR, then `/code-review medium` on the commit that fixes its findings.

**Leave for later:** the same plane in VR (`scripts/design_table/features/create_plane_tool.gd`); it joins "Not yet briefed". VR shows and rebuilds a plane made in the app, since the server does the work.

**Cannot be verified by you:** a phone, the owner's own files, how it feels to pick.

## Brief C. Planes made with New Plane: size and handles

**Goal** (owner, 29 Dec 2026). A plane made with New Plane is always 20 mm wide, which is lost on a large part and in the way on a small one. "They should be made at a proportional size and have resize handles." The three origin planes are another matter (one size on the screen, done).

**The rule to build (settled, do not redesign)**
1. **The size is saved with the plane, in mm:** `CreatePlaneFeature.extent: tuple[float, float, float, float] | None` = `(min_x, min_y, max_x, max_y)` in the plane's own `x_axis` / `y_axis`, from its `origin`. Not a width: the origin of a plane on a face is often a corner of it, and a corner can be dragged by itself.
2. **It only says how the plane is drawn and picked.** The plane is still endless for sketches, splits, mirrors and mates, and no body changes.
3. **The server picks the size when the plane is made** (so also for planes made by VR and the AI), unless the request has one. After that it does not change by itself when the part grows.
   - From Body faces (`OFFSET_FACE`, `MIDPLANE`, `PARALLEL_TO_FACE_THROUGH_VERTEX`): the rectangle round the faces, seen along the plane's normal, and round the vertex; plus 10 % of its longer side all round.
   - From another made plane: that plane's extent, seen the same way.
   - From an origin plane only: the rectangle round the part, seen the same way, plus 10 %.
   - `THREE_POINTS`: the rectangle round the points plus 10 %, and at least the next rule's square.
   - Square to a line, edge or curve: a square about the origin, its side a quarter of the part's largest dimension.
   - "The part" is its bodies and its sketches **before** this plane (a frame can be a 3D sketch and nothing else). Nothing there: 20 mm. Never less than 1 mm.
   - Put these numbers together as named constants: the owner will want to tune them.
4. **A plane from an older file** has none: work it out when the plane is first answered, and keep it on the feature.
5. `PATCH .../create-plane-features/{id}` takes `extent`, and `fit_extent: true` to work it out again. With only these two in it, the update skips the checks and `resolve_create_plane`, so a plane whose reference is lost can still be sized. Refuse numbers that are not finite, or a side under 0.1 mm (422 in words). Feature flag: `plane.extent`.

**The trap.** `body_cache.feature_fingerprint` (`backend/app/document/body_cache.py` 102-120) is the feature's `repr`. An ordinary new field would rebuild every later feature on each resize. Declare it `field(default=None, repr=False, compare=False)` and test that a resize keeps the cached bodies.

**Where, backend** (`backend/app/document/`)
- `models.py` 623-705 (the class; the fields are at its end), `schemas.py` 938-1030 (three classes), `router.py` 1010-1040 (answer), 8020-8070 (create), 8085-8170 (update: `extent` must survive an update of other fields; `candidate` is copied field by field), `native_format.py` 1570-1585 and 2009-2025 (optional key, only when set).
- A new small module for the sizes, `plane_extent.py`. `create_plane.py` 170-212 and 1190-1235 show how a face and each kind of plane are resolved; a box round a shape: `extrude_end.py` 45-60. A rectangle seen along the plane: transform the face to the plane's axes and take its box, not the box's corners. `sketch_lines.py` gives a part's sketches as lines in the part's frame.
- Bodies come from the snapshot the plane's own answer uses (`excluded_feature_ids_after`), which is cached. Do not add a rebuild to the list of features.

**Where, app** (`client/lib/viewport3d/`)
- `create_plane_geometry_3d.dart` whole (it is short): `createPlaneSize`, `ResolvedPlaneGeometry` (gets the extent, 20 mm square when the server sends none), `buildCreatePlaneNode`, `hitTestCreatePlanes`. The fill and border helpers are in `reference_planes.dart` (`doubleSidedQuadBuffers`, `closedLoopBorderPoints`); the origin planes use them too, so leave their behaviour alone.
- `part_viewport.dart`: 3852-3897 (nodes), 8393-8403 (hover highlight; `grep -n "createPlaneSize"` finds the only other use), 5257, 5306 and 6524 (hits).
- `part_screen.dart`: 12201-12232 (geometry from the features), 23020-23160 (edit panel, and Cancel puts the old values back: also the extent). `api/document_api_client.dart` 5992-6075, and `FeatureDto` (`grep -n "xAxis"`).
- The 3D sketch draws made planes only while one is picked, at a size that suits its view (`sketch_3d_session.dart` 171-174). No change there.

**Handles**
- **When:** exactly one made plane is selected and nothing else, or the Plane panel is open on it. Its tap menu (`part_screen.dart` 16651, `_showCreatePlaneContextSheet`) gets **Resize**, which selects it, so that it can be found without Selection mode. Not in a sketch, not while another tool is open, not for a hidden plane.
- **What:** a square dot at each corner, and one in the middle of each side; the middle ones only where that side is at least 120 px long on the screen. Drawn over the scene in screen space, 12 px, as the origin point is (`OriginItemsPainter`, `origin_items.dart` 205), so they need no GPU and can be tested. To take one: within 22 px with a finger, 10 px with a mouse; the nearest wins, a corner before a side.
- **Drag:** a corner moves two sides, a side one; the opposite ones stay. The place is where the pointer's ray meets the plane, from where it was taken, so it does not jump. No side under 24 px at the zoom at the start of the drag, or 0.1 mm; it does not turn inside out. A plane seen nearly edge on (under about 5 degrees) has no handles. Remember the focus transform of a part in an assembly (`_toLocalRay`).
- **Gestures:** take the section gizmo's way of owning a pointer exactly, with its fixes: `_tryBeginSectionGizmoDrag` 3982-4075, and the branches at 5545-5575 (down), 5668-5684 (move), 5800-5820 (up), 2405-2420 (when the tool goes away). A second finger must still pinch, and a cancelled pointer must end the drag. The plane follows the finger in the viewport; **one `PATCH` when it is let go,** and if that fails the old size comes back with the message.
- **Panel:** one button, "Fit size" (`fit_extent`). No number fields.
- A server without `plane.extent`: no handles, the size as before.

**A larger plane must not get in the way.** A plane offset from a face now covers that face. So in ordinary picking (not while a plane is asked for: a new sketch, a section, a mirror, the tool of a Split) **the inside of a made plane gives way to a body, edge, corner or sketch line behind it;** within 12 px of its border it is always the plane, and over empty space too. The origin planes do this already: do the same for the made ones, with the same `PartViewport.planesFirst` (`_planeAskedFor` in `part_screen.dart`), `kReferencePlaneBorderPx` and `overModel` (`grep -n` them in `part_viewport.dart` and `reference_planes.dart`; the tap in Orbit is in `_handleTap`, hover in `_recomputeHover`).

**Tests.** Backend, `test_plane_extent.py`: each line of rule 3 (a face whose origin is its corner, a sloping face, a part that is only a 3D sketch, an empty part), save and open, an old file, an update of the offset keeps it, a plane with a lost reference, refused numbers, the cache. App: `create_plane_geometry_3d_test.dart` (exists; hits off centre), the handles' places, hits and drag arithmetic as pure functions, with and without perspective and under a focus transform; `part_viewport` gesture tests in the style of the section drag's (`section_gizmo_touch_test.dart`, `debugForceSectionDrag`); `part_screen_test.dart`: Resize shows the handles, one `PATCH`, Cancel in the panel, a failed `PATCH`, an older server; picking a face under a plane, and the plane by its border.

**Done when**
- [ ] A plane on a 10 mm part and on a 2 m frame is made at a size that suits each, and is the same after save and open.
- [ ] Corners and sides can be dragged with one finger and with a mouse; two fingers still zoom; nothing turns or is selected during a drag.
- [ ] Resizing does not rebuild later features (tested).
- [ ] A face under a plane can still be picked; the plane by its border.
- [ ] Both reviews: `/code-review high` on the PR, then `/code-review medium` on the commit that fixes its findings.

**Cannot be verified by you:** how the handles feel on a phone, and whether the sizes look right. Say so, and name the constants to change.

## Not yet briefed

- VR: the design table's Plane tool takes a 3D sketch line and its end (after B, if the owner wants it).
- VR: handles for made planes. The table already draws them at a size that suits its view (`scripts/design_table/plane_markers.gd`), and does not use the saved one. Only if the owner misses it.

## Hand-over

- **Manager:** the session that wrote this checks each PR (how-we-build section 5), or a new one with the start line.
- **Start lines:** `docs/how-we-build.md` section 10, "Worker", with this document's name and the letter.
- **Owner owes:** a try of the six fixes on a phone.

## Whole-plan review

Three sessions with little in common: the manager's check of the three PRs together is enough, unless a review finds something that crosses them.

**Done 30 Dec 2026** (by reading: how the three meet, and the last fix commit of B and of C, which had no review). Fixed: an offset typed in the Plane panel less than half a second before Confirm was lost.

**Left:**
- In a component edited inside an assembly, a section put on a made plane uses the component's own coordinates, not the assembly's (older than this plan).
- For the owner: a 3D loop with a line square to the sketch is converted open at that line. The other choice is one shared point, which closes it but follows only one end if the line is tilted later.
