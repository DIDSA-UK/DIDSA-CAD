# Bug report of 2026-12-16: findings, what was fixed, and the plan for the rest

Source: the owner's test report of 16 Dec 2026 (Flutter client, VR client, two attached files:
`when_fillet_8.5_bad_geometry.didsa` and `Split_fails_on_body_using_surface_or_sketch.didsa`, both version 1, converted with
`tools/origin_convert/convert.py` before use). No earlier plan or status entry covered any of these, so none is a duplicate.
The VR items have their own plan: DIDSA-VR `docs/bug-report-2026-12-16-browser-plan.md`.
Code pointers were checked against `main` at `f217645` (CAD) / `f208c7b` (VR). Line numbers drift, so search for the named symbol.

## Summary

| # | Report | Root cause | Where it went |
|---|---|---|---|
| 1 | Fillet r=8.5 gives bad geometry | OCCT `BRepFilletAPI_MakeFillet` reports `IsDone()` but returns an invalid solid when the blends of several edges run into each other at the boss's sharp (~37°) corner; every edge fillets alone. r=8.4 is fine, r=9 is refused by OCCT itself | **Fixed** (branch `claude/epic-cannon-g6ctic`) |
| 2 | Split fails on a body, by a Sketch line or a Surface | (a) the cutting block was swept only from the Sketch plane towards +normal, so a Body below the plane (the owner's) was never reached; (b) an open-chain Surface (an extruded Line, the usual cutting sheet) was refused, reported as `missing_reference` | **Fixed**; keep/discard pieces in the panel: **W4** (built, see "W4 as built") |
| 3 | Edit Alone: deleting a feature gives 404 "Feature not found"; the sketch stays in the tree | `_cascadeDeleteFeature` and `_buildMultiSelectDelete` sent the **root** Part's id (`_part.id`); create and list use the focused Part (`_focusPartId`) | **Fixed**; siblings: **W2** (done, PR #478) |
| 4 | Edit Alone: the old model is still visible next to the edited one | the edited occurrence's **edges** were drawn twice: live (`_syncEdgesNode`) and from the assembly mesh fetched when Edit Alone began (`_syncAssemblyInstanceEdgesNode` lacked the exact-path skip its faces loop has) | **Fixed**; the stale assembly mesh itself: **W2** (done, PR #478) |
| 5 | Offset geometry should stay tied to its source by one editable dimension | not built: Offset is a frozen copy today | **W1**: backend W1a merged (#476), Flutter W1b merged (#477); VR W1c open |
| 6a | Fillet: the Select Other list is behind the Fillet panel | the Select Other slot sat in the viewport `Stack` before every tool panel slot | **Fixed** (all tool panels, not only Fillet) |
| 6b | Fillet: inside (concave) edges are very hard to pick | `hitTestBodies` drops an edge whose ray depth is more than `kFaceOcclusionEpsilon` (0.02, fixed) behind the nearest face. At a concave edge both faces rise towards the camera, so a cursor a few px off the edge meets a face well in front of it | **Fixed**: an edge on the nearest face's boundary is judged by its own sight line |
| 7 | (found while reproducing 2) the owner's Thicken of a ruled surface overlaps itself | the polyline section's kinks: offset faces overlap; `BRepCheck_Analyzer` says valid, `BRepAlgoAPI_Check` says not | **W3** (built: a `self_intersecting` warning, see "W3 as built") |

## What was fixed (this branch)

- **Fillet / Chamfer** (`backend/app/document/fillet.py` `opened_a_closed_body`, used by `chamfer.py` too): a result whose shell has
  free edges (it is open), from a Body whose shell was closed, is refused as `fillet_failed` / `chamfer_failed`, like `IsDone() == False`.
  That is exactly the failure in the owner's file (3 free edges at r=8.5). The check is deliberately narrow (`ShapeAnalysis_Shell`, about
  1 ms, not the strict `BRepCheck_Analyzer`): OCCT fillets often carry small tolerance faults that BRepCheck flags but that mesh and draw
  fine, and the check also runs on every rebuild, where a refusal drops the feature. A Body that was already open is not judged. Owner's
  file: r=8.5 and 8.6 are now refused and the Body is left unfilleted (as r=9 already was); r ≤ 8.4 unchanged. Tests:
  `tests/test_fillet_invalid_result.py` (the owner's outline rebuilt in OCCT; a filleted cylinder, whose seam must not count as open).
- **Split** (`backend/app/document/split.py`): `_open_chain_block` closes an open chain into a loop (the existing `_sketch_line_block`
  construction, now for a chain of any Line/Arc/EllipseArc/Spline) and `_two_sided_prism` sweeps every curve or Surface block to **both
  sides** of its Sketch plane. An open-chain Surface splits along its sheet, in its own direction. A closed-profile Surface is the swept walls
  (a tube), so it now splits inside versus outside the tube. **Behaviour change**: it used to also cut at the Sketch plane, a cap the
  Surface does not have (see W4 for saved documents). A tilted Surface direction (`direction_ref`) is handled: the sweep depth is the
  Body's height off the plane divided by `direction · normal`, and the Body's corners are carried onto the plane along the sweep before the
  chain is extended. A Split whose tool does not cross the Body is refused when it is made or edited (422 `split_no_cut`, with a
  readable `detail`), instead of being saved as a Split that changes nothing; a rebuild still tolerates it (an upstream edit can move the
  Body off the tool, and refusing there would drop every later feature). Tests in `test_stage_s_split.py`: the owner's case (a Body wholly
  below an XY Line), an open Surface, a slanted sweep 200 mm off the plane (fails on the first version of this fix), a tool that misses.
  Six older tests encoded the one-sided behaviour or used a tool that only cut through the Sketch-plane cap; they were corrected. The
  owner's file now splits into two pieces.
- **Edit Alone delete** (`client/lib/viewport3d/part_screen.dart`): both delete paths take `_focusPartId` once and send the preview and
  delete there. Widget test: `part_screen_test.dart`, "Edit Alone" group (fails on the old code).
- **Edit Alone duplicate outline** (`client/lib/viewport3d/part_viewport.dart` `_syncAssemblyInstanceEdgesNode`): the focused instance is
  skipped, as `_syncAssemblyInstanceNodes` already did for faces. `_assemblyInstanceBounds` was deliberately **not** changed: its callers
  read `widget.bodies` in the Part's own frame, so dropping the placed copy would re-centre Edit Alone on the Part's local origin.
- **Select Other above tool panels** (`part_screen.dart`): one slot, after every tool panel and picker ribbon, before the presenter overlay.
  On a phone it covers the bottom of an open tool sheet while it is up (it closes on a pick, X, Esc or a tap on the viewport).
- **Concave edges** (`client/lib/viewport3d/selection_hit_test.dart` `hitTestBodies`): an edge on the nearest face's boundary that the
  cursor ray finds behind that face gets a second look along its **own** sight line (eye to the edge's point nearest the cursor; along the
  view direction in orthographic). If no face is met well before that point, the edge is in view and stays a candidate. A bounding edge
  that really is out of sight (the back half of a cylinder's bottom circle, behind the side face) and any edge behind another face are
  still dropped. Tests in `selection_hit_test_test.dart` (the groove test fails on the original code; the hidden-bounding-edge test fails on
  the first version of this fix). `hitTestComponentInstanceEntities` (assembly instances) has its own occlusion; it got the same rule in W2 (PR #478).

### Review of these fixes

`/code-review high` on the branch raised eight findings. Four were on this branch's changes and are fixed above: the curved-face edge
(sight line), closed-profile Surface Splits that no longer cut (`split_no_cut`; saved documents: W4), the tilted Surface direction, and the
strict BRepCheck on rebuild (now the narrow free-edge check). The other four are in code this branch did not touch; they are listed,
unverified, in **W5**.

`/code-review medium` on that fix commit raised three more, all fixed with tests:
- A PATCH that changes nothing (the Split panel's Cancel puts the stored Split back) is no longer refused as `split_no_cut`, so a Split a
  rebuild left not cutting can still be restored. Any real change is still checked.
- "Empty piece" means no face, not no solid, so a shell or face Body (some imports) still splits.
- A Fillet / Chamfer result that lost its solid (a loose compound of faces, which the free-edge check cannot load) is refused. Known and
  accepted: a closed but self-intersecting result is not caught; that needs `BRepAlgoAPI_Check`, too costly on every rebuild (see W3 for
  the cost measurement, which applies here too).

## Owner's answers (16 Dec 2026)

- **Report 3, the sketch still there after reopening:** "That sounds right": the sketch was never saved after the failed delete. No save
  bug to chase.
- **Report 7 (VR browser):** the relay runs on the owner's laptop in Docker Desktop. "Crash" means the VR browser window freezes and stops
  responding. Carried into the VR plan.
- **Report 2, what Split should do:** "split a body into multiple bodies that can then be kept or deleted as chosen by user". The backend
  already gives every piece its own Body (`<target>#0`, `#1`, …, any number of pieces) and a piece can be removed with Delete Body. Making
  the choice part of the Split panel is **W4**.

## W1. Linked offset (the Offset tool keeps its geometry tied to the source)

**How other packages do it.** From their help pages and forums; checked by search only, nothing was tried hands-on.
- **SOLIDWORKS Offset Entities:** makes an Offset relation between each new entity and its source, plus one offset dimension. When the
  source changes, the offset follows. Bi-directional, Cap ends and Reverse options. It refuses offsets that would self-intersect.
- **Onshape:** one offset dimension shared by every entity of one Offset command. An "offset" constraint per curve can be removed, which
  takes that curve out of the set.
- **Fusion:** delete the offset glyph to break the link to the source. Delete the offset dimension to keep the link but free the distance.
  Trim and Break try to repair constraints, and the forums show that is fragile. There is no explicit "Break link".

The common shape: one group, one signed dimension, the link kept until the user breaks it.

**Recommended design for DIDSA (one group record, ordinary solver equations, dissolve on structural edits).**

1. **Model** (`backend/app/sketch/models.py`): `SketchOffsetGroup {id, source_entity_ids, offset_entity_ids, distance (signed), side}`
   on `Sketch.offset_groups`, persisted in `native_format.py` (the native format gains a key; older files read as no groups). The offset
   entities stay **real** Lines/Arcs/Circles: selectable, dimensionable, trimmable. This is unlike Pattern/Mirror instances, which are derived
   and never stored. Corner Points are already shared by `offset_chain` (`add_or_reuse_point`).
2. **Equations** (`backend/app/sketch/solver.py`, added at solve time from the group, not as stored constraints, so there is exactly one
   value):
   - **Line:** `point_line_distance(offset endpoint, source line) = ±d` on **both** endpoints. This implies parallel, so add no separate
     Parallel (see the `LineDistanceConstraint` docstring on redundancy). Keep the sign rule of `_signed_point_line_distance`.
   - **Free end of an open chain:** the end also needs to sit at the perpendicular foot of the source end. Use a Perpendicular between the
     source line and an *ephemeral* solver line (source end → offset end). Follow the pattern of the ephemeral helper points in
     `line_circle_distance`. A joined corner needs nothing more: it is shared and held by its two lines.
   - **Arc / Circle:** the centre is shared, as `offset_arc` / `offset_circle` already do. Radius: a new equation `r_off = r_src + s·d`,
     a builder method on the same pattern. `CircleCircleDistanceConstraint` refuses concentric circles. Arc ends: `point_on_line` on an
     ephemeral line centre → source end.
   - **The group dimension** is a constraint-like object in the DOF count and the label list (one "D" number). Its value PATCH
     (`PATCH /sketches/{id}/offset-groups/{gid}`) sets `distance` and re-solves, the way the Polygon radius twins are kept in step today.
3. **Dissolve** (the owner's "should the user trim, delete lines etc., it dissolves into standard curves/lines"): the group record is
   dropped and the geometry stays exactly where it is, with no constraints added. Triggers:
   - any delete, trim, split or extend of a member, or of a source entity;
   - deleting the group dimension;
   - an explicit **Dissolve offset** menu entry.

   One helper is called from those routes. `label_placements` pruning is the precedent for "ignored when its owner is gone". Undo restores
   the group, because the client snapshot holds it. Decide in the plan session whether a trim of one member dissolves the whole group (simple,
   predictable; recommended) or detaches only that member (Onshape-like).
4. **Client** (`client/lib/sketch/sketch_controller.dart`, `sketch_offset_bar.dart`):
   - A **Linked** switch on the value bar, on by default and remembered.
   - The group dimension is drawn as one label at the first offset entity. Double-tap edits it. A sign flip moves the offset to the other side.
   - A **Dissolve offset** entry on the label and member context menus.
   - Undo/redo carry the group.
5. **Scope:** today's offset entities are Lines, Arcs, Circles and Line/Arc chains, and so is the first cut. Ellipses and Splines stay
   unlinked. A Body-edge offset (`status.md` L1571 converts the edge first) links to the converted entities.
6. **VR:** the design table has an Offset tool (`design_table_trim_offset`). It must at least read and keep `offset_groups` (a round trip
   must not drop them) and show the dimension. A VR parity pass is a later phase.

Phases: **W1a** backend (done: PR #476, merged 17 Dec) (model, equations, routes, native format, dissolve hooks, tests incl. DOF counts and a chain with a free end);
**W1b** Flutter (done: PR #477, merged 17 Dec; see "W1b as built"); **W1c** VR read/keep + label. The doc session should first confirm the solver behaviour on a 4-line closed chain, an open
L-chain, an arc in a slot shape, with the source then dragged.

### W1a as built (backend, 16 Dec 2026, merged 17 Dec in PR #476): where it departs from the design above, and why

What W1b / W1c read: `Sketch.offset_groups` (native key `offset_groups`, written only when there are some); `linked` on the four offset
requests (default true) and `offset_group` on their responses; `offset_groups` on `POST .../solve-and-refresh`; `GET .../offset-groups`,
`GET / PATCH / DELETE .../offset-groups/{id}`. The PATCH body is `{distance}` (signed, not 0) and answers like a constraint value PATCH (the
solve result). DELETE is both "delete the group's dimension" and "Dissolve offset". The group is numbered as a dimension (`D`n, the shared
counter). Departures, each for a reason found while building it:

1. **`side` is one sign per member, not one for the group.** `offset_chain` already flips an Arc's sign when that is what meets its Line
   neighbour, so one group can hold Lines at `+d` and Arcs at `-d` (a Slot does). `side[i]` is read from the geometry the call made.
2. **One more field, `tangent_point_ids`:** the offset corners where two members continue smoothly (a Slot's or a rounded rectangle's
   corners; two Arcs tangent inside each other). There the two offset curves touch instead of crossing, and stating the corner as their
   crossing (a Line distance and a radius) is singular: py-slvs reports a redundant system. At such a corner one member places it as a free
   end would (an Arc's radial ray, preferred; else the first Line) and the other states nothing there. Measured once, when the group is made:
   measuring it at each solve would flip in the middle of a drag (a dragged Slot is not tangent until it is solved). Two Arcs that touch at
   an S-bend, each offset outward from its own centre, are *not* smooth (the offsets cross), so "smooth" means the sources are tangent **and**
   both members move the corner the same way. Smooth corners between two Arcs are walked in order: along a path every Arc but the first gives
   its radius equation up; around a closed loop of Arcs only (a four-centre oval, which first came out redundant, result 5) the first Arc
   states its radius again at the closing corner and its own stored end-radius tie is left out of the solve, as
   `arc_entity_replaced_constraint_ids` already does for an Arc with an arc length.
3. **A free Line end:** zero projected distance from the source end along the source Line, not a Perpendicular with a solver-only segment.
   py-slvs did not converge on the Perpendicular (result 2 on an L whose end was pulled 5 mm along its own direction, even with the source
   held); the projected distance states the same foot and converges.
4. **The radius equation** (`_PySlvsBuilder.concentric_radius_offset`): a solver-only point on the ray from the centre through the member's rim
   Point, at the source radius, then a signed projected distance from it to the rim. Arc ends on the ray use the segment centre → source end
   (two existing Points), so no ephemeral line was needed.
5. **The distance PATCH moves the members first and holds the sources.** Without that the solver shared the change between the offset and its
   (free) source. Each member end is scaled about its source end by new / old (a sign flip passes through the source, which Newton from the
   old shape would not find), then the solve anchors the sources' own Points (`solve_sketch` drops the anchors and retries if it must).
6. **Dissolving:** a trim / split / extend of a member dissolves the whole group (the recommended option). A trim the backend refuses (422,
   nothing to trim to) changed nothing, so the link is kept. Deleting a composite shape (Slot, Rectangle, Polygon) whose own Lines / Arcs are
   sources dissolves too. A group whose entities have gone by any other path is ignored by the solver and dropped on the next read.
7. **A fix to `offset_chain` itself** (also for the unlinked offset): at a corner where a Line meets an Arc tangentially, the Arc now takes the
   side whose raw end meets the Line's raw end. The wrong side's Arc still crossed the Line and counted as a join, so a Slot offset by +2 came
   out with its Lines inside and its Arcs outside, joined where they crossed (not an offset at all).

8. **After `/code-review high` (17 Dec 2026), five fixes:**
   - Smooth corners are measured again after every solve (`Sketch.remeasure_offset_corners`); a change re-solves once from the same start.
     Two Lines drawn in line by chance and then pulled apart no longer keep the smooth-corner equations, and an L brought into line gets
     them. After `/code-review medium` on that fix: not measured before the solve (a reseeded radius read a held tangent as broken); the
     second solve is kept only if it converges or the first did not, else the first one's positions, corners and result are put back; its
     own corners are not measured again (no flip-flop); a corner already recorded smooth is let go only past 1e-4 (`_SMOOTH_KEEP`), not
     the 1e-6 that makes a new one, so solver noise on a held Tangent does not flip it. Cost: a sketch already in conflict pays a second
     solve when its corners differ where the failed solve left them.
   - A linked offset makes its own Points (`reuse_points=False` on `offset_line` / `offset_arc` / `offset_chain`; the members still share the
     Points made in the same call). Before, offsetting the same Line twice put two groups on the same Points (the sketch stopped converging),
     and an offset landing on other geometry took its Points over (a distance edit then moved that geometry). The frozen copy still reuses.
   - A linked offset counts as a dimension for "the first dimension scales the whole freehand sketch": a sketch with one is not rescaled.
   - A group whose every Point is held is checked where it is, like any pinned constraint (it was skipped, so a solve said converged with
     the distance not holding), and its distance PATCH is a 400.
   - A converted Body edge (reference helper) that is the source of a live group counts as in use, so the pruning after a delete keeps it.

Known limits, not built: a member Arc / Circle whose own radius dimension the user confirms conflicts with the group (the solve
does not converge; W1b decides whether that should dissolve); the group's label has no saved placement (no `PUT .../label` for groups yet);
Ellipses and Splines stay unlinked, as planned.

### W1b as built (Flutter, 17 Dec 2026, merged 17 Dec in PR #477): where it departs from item 4, and why

What was built: `OffsetGroupDto` (read from `offset_groups` on `solve-and-refresh`, `GET .../offset-groups`, and `offset_group` on the four
offset answers; `toJson` writes the backend's shape back), `SketchApiClient.updateOffsetGroupDistance` / `dissolveOffsetGroup` /
`listOffsetGroups`, and `linked` on the four offset calls. A **Linked** switch on the Offset value bar, on by default, remembered across uses
and runs (`OffsetPreferences`, shared_preferences key `sketch_offset_linked`). One dimension label per group at its first member, in both
renderers. **Dissolve offset** in the right-click menu (label or a member) and as a ribbon chip (touch). Departures:

1. **"Double-tap edits it" is the same path every dimension already takes:** a tap on the label selects it and the ribbon's value editor
   opens; a second tap keeps it selected (the touch rule adds, never toggles), so a double-tap opens the same editor. There is no separate
   double-tap gesture for any dimension in the sketcher, and none was added for this one. The test double-clicks the label on the flat canvas.
2. **The label shows the size; a leading minus flips the side.** The editor takes a size, like every dimension (`resolveDimensionSign`), so
   typing `5` keeps the members' side and `-5` sends the other sign. The ribbon's value field now asks for a signed numeric keyboard (it did
   not, so a phone could not type the minus that already flipped other dimensions).
3. **Undo of a dissolve is a whole-sketch snapshot** (`GET .../export` before the DELETE, `PUT .../state` on undo, then a full reload), the
   Point merge's pattern: there is no route that re-makes a group. The same snapshot undoes a trim / split / extend / delete that dissolved a
   group (item 8). Undo of a distance edit PATCHes the old signed distance back (or restores the snapshot taken before it, if the group has
   gone since). **There is
   no redo in the sketcher** (`sketch_controller.dart` has a `// TODO: redo`); nothing was added for redo.
4. **Deleting the label dissolves the offset** (DELETE on the group, never a constraint delete), as the plan's dissolve triggers say. A mixed
   selection dissolves the groups and then deletes the rest as before.
5. **The group's label is not draggable** (no saved placement on the backend yet, W1a known limit): a grab on it falls through to the
   geometry under it.
6. **Trim / split / extend / delete of a member:** those routes already end in `solve-and-refresh`, which no longer lists the dissolved group,
   so its label (and a selected label) goes with no error. Their undo brings the link back (item 8).
7. **An older backend** (no `.../offset-groups`, 404 or 405) still opens a sketch, with no groups.
8. **Reviews on #477.** `/code-review high` found three bugs; each was reproduced by a failing test first, then fixed:
   - A right-click on the label opened the empty-canvas menu: both right-click paths hit-tested geometry only. Now the flat canvas and
     Orbit View (`PartViewport.onConstraintOverlayContextMenu`) select a dimension's or offset's label and open the entity menu.
   - Undoing a trim, split, extend or delete that dissolved a group re-made the geometry, not the link. A trim tap on a member or source,
     and any Delete in a sketch with linked offsets, now take a snapshot first. When the edit did dissolve a group, its undo entries become
     one snapshot restore; otherwise its own undo is kept. Cost: one `GET .../export` per such edit.
   - Undoing a distance edit whose group had gone since did nothing, silently. It now restores the snapshot taken before the edit.

   `/code-review medium` on that fix found six more. Five were reproduced by a failing test first, then fixed; the Orbit View one cannot be
   tested here (Impeller) and is covered by reading only:
   - The controller is held busy while the snapshot is fetched, so no other action or undo runs in between.
   - The trim's cursor and the Delete's selection are put back as they were when the user acted, because hover kept moving the cursor
     meanwhile.
   - A distance edit goes ahead when the snapshot cannot be fetched.
   - A right-click label is taken only if it is a dimension's or an offset's, and on the flat canvas only while labels are shown. A relation
     glyph (H, V, ...) or a hidden label means the geometry under it.
   - In Orbit View, a label the menu does not take falls back to the geometry under the pointer.

Not decided here (left as W1a recorded it): a member Arc / Circle whose own radius dimension the user confirms still conflicts with the group;
the client still offers that Radius / Diameter. Ribbon's single-entity "Offset" dialog uses the remembered Linked value but shows no switch.

## W2. Edit Alone / Make Focus follow-ups (Flutter; done, PR #478, see "W2 as built")

- **Other root-id calls under focus.** In `part_screen.dart`, check each of these for `_part.id` where the focused Part is meant:
  - `_assignMaterialToBody`. It also replaces `_part` with the response, so fix both.
  - The pattern coarse previews (`previewPatternFeatureCoarse`).
  - The bevel-pair and planetary coarse previews.
  - `getJobStatus` / `cancelJob` for jobs started on the focused Part.
  - `_openPartProperties`: decide whether Part Properties under focus means the focused Part.

  Write a widget test per fix in the "Edit Alone" group; its `open(intercept:)` helper is there for this.
- **The assembly mesh goes stale during focus.** `_assemblyMesh` is fetched only when Edit Alone or Make Focus starts and ends.
  Under Make Focus, other placements of the edited Part ("used 2 x") and its nested children show the old geometry until you leave.
  Refresh it, debounced, after a committed feature change on a focused Part. `_refreshAfterFeatureDelete` and the confirm paths that end in
  `_refreshFeatures` are the place.
- **`hitTestComponentInstanceEntities`** has its own occlusion. Port the concave-edge rule there (a bounding edge of the nearest face is
  judged by its own sight line: `isInSightAlongItsOwnLine` in `hitTestBodies`), so concave edges of a placed component are as easy to pick
  as the root's. Instance meshes are placed by a transform: test the sight line in the same frame as the edge.
- **Bounds:** `_assemblyInstanceBounds` keeps the focused instance's stale copy. Fix this only together with moving `widget.bodies` into
  world space in `reframeCameraIfStillFollowing` and `_syncZoomBounds`.

### W2 as built (Flutter, 17 Dec 2026, merged 17 Dec in PR #478)

**Audit of the root id under focus** (`part_screen.dart`; every API call that sent `_part.id`, `_part!.id` or a local copy of it):

| Call | Decision |
|---|---|
| `_assignMaterialToBody` | **Focused Part** (fixed). Its answer replaces `_part` only when it is the root. Nothing reads `bodyMaterialAssignments` from `_part`, so nothing else is needed. |
| `_openPartProperties` | **Focused Part** (fixed): the screen is the properties of the Part on screen. The focused Part is fetched first; `_part` is refreshed only when it is the root. |
| `_openGearScreenForEdit` (gear, rack, bevel, planetary) | **Focused Part** (fixed; not in the brief). The feature belongs to the focused Part, so the design screen's read and PATCH 404ed on the root. The three screens now get `widget.documentApi` (null in the app: they still build their own client, as D6 requires; a test's fake otherwise). |
| `_showPatternCreateCoarsePreview`, `_showLoftCreateCoarsePreview` | **Focused Part** (fixed). The real create already went to `_focusPartId`; the stand-in's error is swallowed, so it silently never showed. The Loft one has **no test** (its flow needs two sketches picked). |
| `_showJobCoarsePreview` (bevel pair, planetary), `_pollJob`, `_cancelActiveJob` | **Root, kept on purpose.** A job is started only by the Bevel / Gear Chain design screens, on a Part they have just made, and `_checkForPendingJob` tracks it only when that Part is this screen's root (nothing focused yet). Comments in the code say so. |
| `_refreshAssemblyMesh`, `_ensureAppearanceModel`, scenes, `_treeDocumentName`, saves | Root: they are the document's. |
| `_refreshSectionPreview` | **Not changed, undecided.** One request names the root and carries the focused Part's bodies (bare ids) next to root-relative instance paths; fixing it needs a decision on which frame the section planes and results are in (the planes are per Part, results of an occurrence are world-placed). |
| `_exportPart`, `AiModellingScreen(existingPartId: _part!.id)` | Not changed, undecided: Export is of the document; the AI screen's existing Part may be meant to be the focused one. Ask the owner. |

**Stale assembly mesh.** `_refreshFeatures` (where every committed create / edit / delete lands) calls `_scheduleFocusAssemblyMeshRefresh`
when a focus is active and the Part's features were read before (the first read of a Part is not a change: entering a focus fetches the
mesh itself). One refresh after 600 ms without another commit. `_refreshAssemblyMesh` drops an answer that a later call has overtaken
(`_assemblyMeshGeneration`), so a slow fetch cannot land over a newer one. The focused instance's own copy stays skipped in the viewport.

**Concave edges of placed components.** `hitTestComponentInstanceEntities` applies the `hitTestBodies` rule through one shared helper
(`_edgeIsInSightAlongItsOwnLine`): an edge more than `kFaceOcclusionEpsilon` behind the nearest face stays a candidate when it bounds that
face (same instance and Body), that face is the nearest drawn one, and no drawn triangle of any instance is met before the edge's point
nearest the cursor. The test runs in world space: the edge's segments and every drawn triangle are carried there by their instance's
transform, which is the ray's frame (so a rotated or translated placement works, in perspective and orthographic).

**Bounds (item 4): not done.** `_assemblyInstanceBounds` still keeps the focused instance's stale copy, and `widget.bodies` is not moved to
world space in `reframeCameraIfStillFollowing` or `_syncZoomBounds`; the two go together and neither was started.

**Tests.** "Edit Alone" group in `part_screen_test.dart`: Assign Material, Part Properties, gear edit, Pattern coarse stand-in and the
assembly mesh refresh (once, after a pause), each failing on the code before. `selection_hit_test_test.dart`, "a concave edge of a placed
component": translated, rotated and orthographic instances pick the edge (these three fail on the old code); a face that does not list the
edge, a bounding edge really out of sight and a nearer instance's face still hide it.

**Review.** `/code-review high` on #478: five nits, no bug. Fixed: an out-of-order assembly mesh answer (generation counter); no refresh
when the mesh fetch made on entering was still out; the concave-edge branch carried every segment of the face's mesh (now only the picked
edge's); a comment that nothing reads a Body's material from `_part`; a clearer name for "read before". Left: the branch still carries
every drawn triangle of every instance when it runs (only for an edge behind the nearest face that bounds it, so rarely, but on hover).

## W3. Thicken that overlaps itself (backend, investigate first)

The owner's Thicken (a ruled surface between an arc and a 4-line polyline, 1 mm) gives a solid that `BRepCheck_Analyzer` calls valid but
`BRepAlgoAPI_Check(shape, True, True)` does not. Splitting it by a plain box gives pieces that sum to 3482 mm³ against 3400 mm³ for the
whole. Decide whether Thicken should warn about this (a `self_intersecting` flag on the feature's mesh response) or refuse it. Refusing would
break the owner's model, so warning is the likely answer. Check the cost of `BRepAlgoAPI_Check` on a large part first.

### W3 as built

Reproduced in a test (arc plus kinked four-line polyline, ruled, thickened 1 mm): `BRepCheck_Analyzer` valid, `BRepAlgoAPI_Check(shape, False, True)`
not. `BRepAlgoAPI_Check` costs 1.2 to 1.8 s on it, 0.3 / 1.3 / 4.9 s on gears of 82 / 242 / 602 faces, 2 ms on a box. Decided: **warn**, not refuse.
`ThickenFeatureResponse.warnings` (the existing per-feature field) carries `"self_intersecting: ..."`, read back from the warnings cache (so it runs once per real rebuild, never in a validation or rollback compute); skipped above 250 faces, which
bounds the face-count cost, not the time. Numbers and the limits (owner's file not run, no client UI yet) are in `docs/status.md`,
"W3: Thicken that overlaps itself". A client that shows `warnings` for a Thicken is the remaining work.

## W4. Split: choose which pieces to keep (Flutter + a little backend)

The owner wants Split to give several Bodies that the user then keeps or deletes. The data side is there: `resolve_split_pieces` gives
`(Common, Cut)` and `_register_solids` registers every solid of each as its own Body (`<target>#0..#N`), so a tool that crosses the Body
twice gives three or more Bodies. What is missing is the choice in the Split flow.

1. **Panel.** In the Split panel's `confirming` step, once the preview is up, list the pieces (`<target>#i`, with volume from
   `/mesh` or the mass-properties route if cheap) with a **Keep** check per piece, all on by default; hovering a row highlights the piece.
   On OK, for each unchecked piece add a `DeleteBodyFeature` (`POST /parts/{id}/delete-body-features`) after the Split, as one undo step
   with the Split. No new feature type: the Split and the Delete Bodies stay editable and visible in the tree.
2. **Edit.** Reopening the Split shows the same list; a piece whose Delete Body exists is unchecked. Changing the tool can change the
   number of pieces: drop Delete Bodies whose Body no longer exists, and warn.
3. **Saved documents with a closed-profile Surface Split** (from the review): those cut at the Sketch plane before this branch and may no
   longer cut at all (one piece is the whole Body, the other empty). On load, nothing warns. Add a rebuild warning for a Split with an
   empty piece (the mesh response's existing per-feature warning path, if there is one; else a log line and a tree badge), so the owner
   sees which Splits to re-pick. Do not reintroduce the one-sided sweep.
4. **VR** has no Split tool today; nothing to do there.

Tests: widget tests for the list, the default, OK with one piece unchecked (one Delete Body request after the Split), edit round trip;
backend test that a tool crossing the Body twice gives three Bodies.

### W4 as built

Items 1 to 3 are built; item 4 (VR) has nothing to do. Details and the tests are in `docs/status.md`, "W4: Split keeps or discards pieces".
- **Panel** (`split_panel.dart`, `part_screen.dart`): pieces from the mesh (`<target>#i`, or the bare target when one piece has material), a Keep check
  each, a volume from the mesh triangles (not the mass-properties route), hover or a finger down lights the piece through `highlightOverride`.
  OK reconciles the Delete Bodies (`_reconcileSplitDeleteBodies`): one per unticked piece, cut down or removed for pieces now kept or gone.
- **Undo** is not an undo step (the client has none for Part features): Delete Bodies are made only at OK and taken back if one fails, Cancel makes none,
  and a backend dependency (`graph._split_piece_dependencies`) makes deleting the Split delete its Delete Bodies.
- **Rebuild warning:** `SplitFeatureResponse.warnings` with `split_no_cut: ...`; shown in the panel when the Split is opened. No tree badge yet.

## W5. Review findings in existing code (Flutter; done, see "W5 as built")

From `/code-review high` on this branch. Each needs a reproduction (a widget test that fails) before any fix. Line numbers are from the
review and drift.

1. **Measure ignores taps on a face behind a created Plane** (`part_screen.dart` `_measureSelectionFilter`, about L4797). It sets
   `plane: true` and `createPlane` defaults to true, so a created Plane in front of a face wins the hit and `_toggleSelectedEntity` drops
   it. Suggested fix: `createPlane: false`, as `_mateSelectionFilter` does.
2. **Revolve: a tap meant for a target Body can replace the axis** (`_revolveSelectionFilter` has `edge: true`, about L8279). An edge
   outranks a Body, and every edge tap goes to `_setRevolveAxis`. Suggested fix: take an edge as the axis only while no axis is picked, or
   only in an explicit axis step.
3. **Origin rows picked from the tree send a tree-relative occurrence path** (`_originRowOwnerKey` callers, about L31786, L27366, L32717).
   Under Edit Alone the tree is rooted at the edited assembly, so Measure / New Mate send `c2` instead of `asm-1/c2`. `_onMateTap` already
   adds `_fullPath`; do the same.
4. **Editing a Revolve whose axis is a cylindrical face loses the axis** (`_isRevolveAxisKind`, about L20350). `_axisEntityForAxisRef`
   makes a face entity, which `_isRevolveAxisKind` does not accept, and the Revolve filters have `face: false`. Suggested fix: accept
   `SelectionEntityKind.face` as an axis kind (and allow picking a cylindrical face as the axis), or map it to something the edit session
   can keep.

### W5 as built

All four findings were reproduced by a widget test that failed before the fix (`part_screen_test.dart`, groups "W5: review findings 1, 2 and 4" and "Origin O4",
+5 tests), then fixed as the plan suggests, in `part_screen.dart`:

1. **Measure** now has `createPlane: false` in `_measureSelectionFilter`. The test reads the filter the viewport gets (as the New Mate test does): a real hit
   test needs the GPU scene, which the headless suite does not have.
2. **Revolve edge tap:** an edge is taken as the axis only while none is picked, or when it is the picked one (a second tap clears it, as before). With an axis picked,
   an edge tap changes nothing (it is not turned into a Body pick). A Sketch Line or an Origin axis tapped later still replaces the axis.
3. **Origin rows under Edit Alone:** `_originRowOwnerOccurrence` adds `_fullPath` to the row's owner key; both callers (Measure's row tap, `_onLiveTreeRowPick`) use it.
   The tests check the pick (`asm-1/c2`) and Measure's `refs`; the New Mate test stops at the pick, since the send path (`_focusLevelOccurrenceId`) already
   handled a root-based path.
4. **Revolve with a `face_ref` axis:** `_isRevolveAxisKind` accepts `SelectionEntityKind.face`, so an edit keeps the stored axis (banner, preview and Confirm send
   it). **Not done:** picking a cylindrical face as a new axis (the Revolve filters still have `face: false`); a face that reaches `_toggleSelectedEntity` another way
   (box select, Select Other) now becomes the axis, and a planar one is refused by the backend as any bad axis is.

## Worker session briefs

Each brief below is a complete prompt for one session. The order that avoids conflicts: **W1a** first (it changes the sketch model the
others read), then **W1b** and **W1c**; **W2**, **W4** and **W5** all touch `part_screen.dart`, so run them one after another, not side by
side; **W3** can run any time. Every session starts from `main` once branch `claude/epic-cannon-g6ctic` is merged (until then, from that
branch). After each session: its PR gets `/code-review high`, and the commit that fixes the review gets `/code-review medium`.

Size, to choose the model by: **W1a large** (new solver equations, DOF counting, dissolve rules across many routes: the strongest
available model); **W1b medium-large** (a 30k-line screen, undo/redo, labels); **W2, W4 medium**; **W1c, W3, W5 small-medium**.

### Brief W1a: linked offset, backend

```
Repo DIDSA-UK/DIDSA-CAD (FastAPI + OCCT backend, py-slvs sketch solver). Read CLAUDE.md, docs/status.md, and
docs/bug-report-2026-12-16-plan.md section W1 (the design; follow it, and write down any place you depart from it and why).

Task: make the sketch Offset tool's result stay linked to its source by ONE editable signed distance, and dissolve into plain geometry
when the user trims, splits, extends or deletes a member or a source entity, deletes the group's dimension, or picks "Dissolve offset".

Do:
1. Model: SketchOffsetGroup {id, source_entity_ids, offset_entity_ids, distance (signed), side} on Sketch.offset_groups; native format
   read/write (a new key; files without it read as no groups; bump nothing else). Offset entities stay ordinary Lines/Arcs/Circles.
2. Make the existing offset routes (search offset_chain, offset_arc, offset_circle) create a group when the request says linked=true
   (default true).
3. Solver (backend/app/sketch/solver.py): add the group's equations at solve time (W1 item 2: point-line distance on both ends of a
   line; an ephemeral perpendicular for a free chain end; r_off = r_src + s*d for arcs/circles with the shared centre; arc ends on the
   ray from the centre). The group's distance is one dimension in the DOF count and the label list.
4. Routes: PATCH /sketches/{id}/offset-groups/{gid} {distance} re-solves; DELETE dissolves; every trim/split/extend/delete route that
   touches a member or source calls one dissolve helper first.
5. Tests (backend/tests, new file): a 4-line closed chain, an open L chain (free ends), an arc in a slot shape, a circle. For each:
   DOF count before/after, change the distance and check every member moved, drag/move the source and check the offset followed,
   each dissolve trigger leaves geometry in place with no group, native round trip keeps the group, an old file loads.
Do not touch the Flutter or VR clients (W1b/W1c do). Run the whole backend suite. Update docs/status.md. Commit on your branch, push,
open a PR. Say in the PR what you could not verify.
```

### Brief W1b: linked offset, Flutter

```
Repo DIDSA-UK/DIDSA-CAD, Flutter client in client/. Requires W1a merged (Sketch.offset_groups and the offset-group routes). Read
CLAUDE.md, docs/status.md, docs/bug-report-2026-12-16-plan.md section W1 item 4, and the W1a PR description.

Task: the client side of the linked offset.
- DTOs: read/write offset_groups on the sketch DTO; API calls for PATCH/DELETE offset-groups.
- client/lib/sketch/sketch_offset_bar.dart: a "Linked" switch, on by default, remembered between uses; send linked=true/false.
- Draw the group's distance as ONE dimension label at the first offset entity; double-tap edits it (same editor as other dimensions);
  a negative value flips the side.
- "Dissolve offset" in the label's and each member's context menu.
- Undo/redo (sketch_controller.dart snapshot) carries the group; undoing a dissolve brings the link back.
- Trim/split/extend/delete of a member: the backend dissolves; the client must refresh and drop the label without an error.
Widget tests for each of the above (tests live in client/test). Run flutter analyze and the whole flutter test suite. Update
docs/status.md. Commit, push, open a PR; say what you could not verify (feel, on-device use).
```

### Brief W1c: linked offset, VR keeps the link

```
Repo DIDSA-UK/DIDSA-VR (Godot 4.7, GDScript). Requires W1a merged in DIDSA-CAD. Read CLAUDE.md, docs/status.md,
docs/backend-api-notes.md, tests/README.md, and DIDSA-CAD docs/bug-report-2026-12-16-plan.md section W1 item 6.

Task: the design table (scripts/design_table/, its Offset tool and cad_api.gd) must keep a sketch's offset_groups through every
read/modify/write it does (nothing it sends may drop them), and show the group's distance as one dimension label that can be edited
with the existing dimension editor (PATCH offset-groups). No new VR offset UI beyond that.
Tests: a headless test that a sketch with a group survives the VR client's round trip, and an e2e test against a local backend
(tools/start_backend.sh) that edits the distance. Add them to tests/run_all.sh, tests/README.md and, for e2e, tests/e2e_ci_list.txt.
Run tests/ci.sh. Update docs/status.md. Commit, push, open a PR; do not claim anything works on the headset.
```

### Brief W2: Edit Alone / Make Focus follow-ups

```
Repo DIDSA-UK/DIDSA-CAD, Flutter client. Read CLAUDE.md, docs/status.md, docs/bug-report-2026-12-16-plan.md sections "What was fixed"
(Edit Alone items) and W2.

Background: under Edit Alone / Make Focus the screen shows a component Part (_focusPartId) inside the root (_part). Two delete paths sent
_part.id and got 404; they were fixed to use _focusPartId. Do the rest of W2:
1. Audit every API call in client/lib/viewport3d/part_screen.dart that sends _part.id or _part!.id while a focus can be active. For each,
   decide whether the focused Part is meant; fix those that are, starting with _assignMaterialToBody (also replaces _part with the
   response), the pattern / bevel-pair / planetary coarse previews, getJobStatus/cancelJob, _openPartProperties. Write a widget test per
   fix in part_screen_test.dart's "Edit Alone" group (its open(intercept:) helper records requests).
2. Refresh _assemblyMesh (debounced) after a committed feature change on a focused Part, so other placements of the same Part update.
3. Port the concave-edge rule (hitTestBodies: isInSightAlongItsOwnLine) to hitTestComponentInstanceEntities, in the instance's frame,
   with tests like the "bug report 2026-12-16" group in client/test/selection_hit_test_test.dart.
4. Leave _assemblyInstanceBounds alone unless you also move widget.bodies to world space in reframeCameraIfStillFollowing and
   _syncZoomBounds; if you do neither, say so.
Run flutter analyze and the whole flutter test suite. Update docs/status.md. Commit, push, open a PR.
```

### Brief W3: Thicken that overlaps itself

```
Repo DIDSA-UK/DIDSA-CAD, backend. Read CLAUDE.md, docs/status.md, docs/bug-report-2026-12-16-plan.md section W3.

Investigate first, then implement the smallest useful change. A Thicken (1 mm) of a ruled surface between an arc and a 4-line polyline
gives a solid that BRepCheck_Analyzer calls valid but BRepAlgoAPI_Check(shape, True, True) does not; splitting it gives pieces whose
volumes sum to more than the whole. Rebuild such a surface in a test (no owner file is needed: an arc and a kinked polyline, ruled,
thickened 1 mm outward). Measure BRepAlgoAPI_Check's cost on it and on a large part from the test fixtures. If affordable, add a
`self_intersecting` warning to the Thicken result the client already receives (look for an existing per-feature warning field before
adding one) rather than refusing the feature, so the owner's model still loads. Tests for the warning and for a clean Thicken without it.
Run the backend suite. Update docs/status.md. Commit, push, open a PR with the measurements.
```

### Brief W4: Split keeps or discards pieces

```
Repo DIDSA-UK/DIDSA-CAD (backend + Flutter client). Read CLAUDE.md, docs/status.md, docs/bug-report-2026-12-16-plan.md sections
"What was fixed" (Split) and W4.

The owner: "Split should split a body into multiple bodies that can then be kept or deleted as chosen by user." The backend already
registers every solid of a Split as its own Body (<target>#0..#N; backend/app/document/split.py, _register_solids) and has
DeleteBodyFeature. Build the choice into the Split flow (part_screen.dart, _SplitStep.confirming):
- list the pieces with a Keep check each (default all kept), hover highlights the piece;
- OK adds a DeleteBodyFeature per unchecked piece after the Split, undone together with the Split;
- editing the Split shows the same choices; pieces that vanished after a tool change drop their Delete Body, with a warning;
- a rebuild warning for a saved Split whose tool no longer crosses its Body (one piece empty), so the user can re-pick it.
Tests: backend (a tool crossing a Body twice gives three Bodies), widget tests for the list, OK, edit round trip, undo. Run the backend
suite, flutter analyze and the flutter suite. Update docs/status.md. Commit, push, open a PR.
```

### Brief W5: review findings in existing client code

```
Repo DIDSA-UK/DIDSA-CAD, Flutter client. Read CLAUDE.md, docs/status.md, docs/bug-report-2026-12-16-plan.md section W5.

Four findings from a code review, in code nobody has changed recently. For EACH: first write a widget test in client/test that shows
the bug (it must fail); if you cannot make it fail, report it as not reproduced and change nothing for it. Then fix it as narrowly as
the plan suggests and make the test pass. Findings: (1) Measure ignores a face behind a created Plane; (2) Revolve edge tap replaces
the axis; (3) origin tree rows send tree-relative occurrence paths under Edit Alone; (4) a Revolve with a face_ref axis loses it on edit.
Run flutter analyze and the whole flutter suite. Update docs/status.md. Commit, push, open a PR listing which were reproduced.
```
