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
| 2 | Split fails on a body, by a Sketch line or a Surface | (a) the cutting block was swept only from the Sketch plane towards +normal, so a Body below the plane (the owner's) was never reached; (b) an open-chain Surface (an extruded Line, the usual cutting sheet) was refused, reported as `missing_reference` | **Fixed** |
| 3 | Edit Alone: deleting a feature gives 404 "Feature not found"; the sketch stays in the tree | `_cascadeDeleteFeature` and `_buildMultiSelectDelete` sent the **root** Part's id (`_part.id`); create and list use the focused Part (`_focusPartId`) | **Fixed**; siblings: **W2** |
| 4 | Edit Alone: the old model is still visible next to the edited one | the edited occurrence's **edges** were drawn twice: live (`_syncEdgesNode`) and from the assembly mesh fetched when Edit Alone began (`_syncAssemblyInstanceEdgesNode` lacked the exact-path skip its faces loop has) | **Fixed**; the stale assembly mesh itself: **W2** |
| 5 | Offset geometry should stay tied to its source by one editable dimension | not built: Offset is a frozen copy today | **W1** (design below) |
| 6a | Fillet: the Select Other list is behind the Fillet panel | the Select Other slot sat in the viewport `Stack` before every tool panel slot | **Fixed** (all tool panels, not only Fillet) |
| 6b | Fillet: inside (concave) edges are very hard to pick | `hitTestBodies` drops an edge whose ray depth is more than `kFaceOcclusionEpsilon` (0.02, fixed) behind the nearest face. At a concave edge both faces rise towards the camera, so a cursor a few px off the edge meets a face well in front of it | **Fixed**: a face never hides an edge on its own boundary (`faceEdgeIds`) |
| 7 | (found while reproducing 2) the owner's Thicken of a ruled surface overlaps itself | the polyline section's kinks: offset faces overlap; `BRepCheck_Analyzer` says valid, `BRepAlgoAPI_Check` says not | **W3** (investigate) |

## What was fixed (this branch)

- **Fillet / Chamfer** (`backend/app/document/fillet.py` `broke_a_valid_body`, used by `chamfer.py` too): a result that is not a valid
  solid, from a Body that was valid, is refused as `fillet_failed` / `chamfer_failed`, like `IsDone() == False`. A Body that was already
  invalid (some imports) is not judged, so models that work today keep working. Owner's file: r=8.5 and 8.6 are now refused and the Body is
  left unfilleted (as r=9 already was); r ≤ 8.4 unchanged. Tests: `tests/test_fillet_invalid_result.py` (the owner's outline rebuilt in OCCT).
- **Split** (`backend/app/document/split.py`): `_open_chain_block` closes an open chain into a loop (the existing `_sketch_line_block`
  construction, now for a chain of any Line/Arc/EllipseArc/Spline) and `_two_sided_prism` sweeps every curve or Surface block to **both
  sides** of its Sketch plane. An open-chain Surface splits along its sheet, in its own direction. A closed-profile Surface is the swept walls
  (a tube), so it now splits inside versus outside the tube. **Behaviour change**: it used to also cut at the Sketch plane, a cap the
  Surface does not have. Four tests in `test_stage_s_split.py` encoded the old behaviour (one used a Line that never crossed its box; it passed
  only through the Sketch-plane cut) and were rewritten, plus two new ones (the owner's case: a Body wholly below an XY Line; an open Surface).
  The owner's file now splits into two valid pieces.
- **Edit Alone delete** (`client/lib/viewport3d/part_screen.dart`): both delete paths take `_focusPartId` once and send the preview and
  delete there. Widget test: `part_screen_test.dart`, "Edit Alone" group (fails on the old code).
- **Edit Alone duplicate outline** (`client/lib/viewport3d/part_viewport.dart` `_syncAssemblyInstanceEdgesNode`): the focused instance is
  skipped, as `_syncAssemblyInstanceNodes` already did for faces. `_assemblyInstanceBounds` was deliberately **not** changed: its callers
  read `widget.bodies` in the Part's own frame, so dropping the placed copy would re-centre Edit Alone on the Part's local origin.
- **Select Other above tool panels** (`part_screen.dart`): one slot, after every tool panel and picker ribbon, before the presenter overlay.
  On a phone it covers the bottom of an open tool sheet while it is up (it closes on a pick, X, Esc or a tap on the viewport).
- **Concave edges** (`client/lib/viewport3d/selection_hit_test.dart` `hitTestBodies`): an edge on the nearest face's boundary is exempt
  from face occlusion. An edge hidden behind another face is still dropped. Tests in `selection_hit_test_test.dart` (the first fails on the old code).
  `hitTestComponentInstanceEntities` (assembly instances) has its own occlusion and is **not** changed: see W2.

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

Phases: **W1a** backend (model, equations, routes, native format, dissolve hooks, tests incl. DOF counts and a chain with a free end);
**W1b** Flutter; **W1c** VR read/keep + label. The doc session should first confirm the solver behaviour on a 4-line closed chain, an open
L-chain, an arc in a slot shape, with the source then dragged.

## W2. Edit Alone / Make Focus follow-ups (Flutter)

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
- **`hitTestComponentInstanceEntities`** has its own occlusion. Port the "a face never hides its own boundary edge" rule there, so concave
  edges of a placed component are as easy to pick as the root's.
- **Bounds:** `_assemblyInstanceBounds` keeps the focused instance's stale copy. Fix this only together with moving `widget.bodies` into
  world space in `reframeCameraIfStillFollowing` and `_syncZoomBounds`.

## W3. Thicken that overlaps itself (backend, investigate first)

The owner's Thicken (a ruled surface between an arc and a 4-line polyline, 1 mm) gives a solid that `BRepCheck_Analyzer` calls valid but
`BRepAlgoAPI_Check(shape, True, True)` does not. Splitting it by a plain box gives pieces that sum to 3482 mm³ against 3400 mm³ for the
whole. Decide whether Thicken should warn about this (a `self_intersecting` flag on the feature's mesh response) or refuse it. Refusing would
break the owner's model, so warning is the likely answer. Check the cost of `BRepAlgoAPI_Check` on a large part first.

## Questions for the owner

- **Report 3:** "opening the part in a new session showed the sketch actually wasn't there". The delete never reached the component (it
  404'd on the root), so most likely the sketch was never saved to the component's file. Did you save (Save / Save All) before reopening?
  If you did, that is a save bug under Edit Alone and needs its own look.
- **Report 2, closed-profile Surfaces:** a Split by a Surface made from a closed sketch now cuts inside versus outside the tube. It used to
  also cut at the sketch plane. Is that what you expect?
