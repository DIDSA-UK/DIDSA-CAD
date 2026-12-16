# The origin: scope (O0)

Output of session O0 of [`bug-report-2026-12-03-sketch-dof-plan.md`](bug-report-2026-12-03-sketch-dof-plan.md), Part O (the "plan" below).
O0 was a design session with the owner; it is all built now (O1 to O5b, and O7's follow-ups: see the Progress table at the end). The kick-off briefs for the sessions are in
[`origin-worker-briefs.md`](origin-worker-briefs.md). Code pointers were checked against DIDSA-CAD `main` at `786e896` and DIDSA-VR `main` at
`5c6f9f4` (8 Dec 2026); line numbers drift, so search for the named symbol. Section 15 says which pointers could not be checked.

Contents: 1. owner decisions; 2. what exists (corrections to the plan); 3. the origin set; 4. backend schema (O1); 5. the sketch (O2) and its
VR impact; 6. tree contract version 7 (O3a); 7. Flutter 3D (O3a); 8. assemblies (O4); 9. the AI plan (O3b); 10. VR (O5a, O5b); 11. every
consumer to change; 12. the native format and the files to regenerate; 13. sessions and dependencies; 14. not in scope; 15. pointers not checked.

## 1. Owner decisions (8 Dec 2026)

Asked one at a time, each with a recommendation; **every answer was the recommendation**.

| # | Question | Answer |
|---|---|---|
| D1 | The first component placed in an assembly: auto-mated to the origin? | **No auto-mate.** Keep today's rule: placed at the origin and **grounded** (`fixed`), as SOLIDWORKS does (Flutter `client/lib/assembly/add_component.dart`, `isFirstOccurrence`, `'fixed': isFirstOccurrence`). O4 adds a **Mate to origin** action for a floated or later component. |
| D2 | Sketch axis lines: infinite or clipped? | **Infinite**: drawn edge to edge of the view at any zoom, thin and dashed in the axis colour (X red, Y green, Z blue), pickable anywhere along them. In the model each is a locked construction Line (section 5). |
| D3 | Does the corner triad stay? | **In the corner only.** The triad stays an orientation compass, never pickable. The variant that moves it to the world origin while a tool panel covers the corner (`PartViewport.anchorTriadAtOrigin`) is dropped: while a tool panel is open the triad is not drawn (the view cube and the real origin axes show orientation). |
| D4 | O2: the sketch's pinned origin becomes the projected part origin? | **Yes.** One pinned origin Point per sketch = the part origin projected onto the sketch plane, in every sketch. The placement origin (`SketchFeature.origin`, Pick origin) stays, and only sets the sheet's frame (where its coordinates, grid and u/v axes start). |
| D5 | May mate pickers pick another part's Origin items? | **Mates and Measure only.** The mate pickers (New Mate, Edit Mate, Width's sides, Mate to origin) and Measure may pick the Origin items of any part placed in the assembly being mated or measured. Feature pickers keep them locked (a feature can only reference its own part). The rows stay read-only otherwise: no eye, no bar actions. |
| D6 | (extra) Which world axes does a sketch show? | **Every world axis parallel to the sketch plane** (within a small tolerance, 5.1), projected through the projected origin. A sketch on XY shows X and Y; an offset plane above XY or a box's top face also gets X and Y; a tilted plane gets none (or the one axis it is parallel to). The plan's outline said "the axes that lie in its plane"; this replaces it. |

Already settled before O0 and kept: an Origin folder at the top of every part row, read-only away from the live part (tree overhaul scope
section 15, answer 2); no saved-file compatibility (the plan's "Owner decision", 3 Dec).

## 2. What exists, and corrections to the plan's Part O

The plan's "What exists" is right except for these, found while checking it:

- **VR already draws an origin and axes** on the design table: `scripts/design_table/origin_axes.gd` (a ball and three axis lines, shown by the
  Visibility drawer's "Origin, axes" tile, `Visibility.ORIGIN_AXES`, session only) and the three planes, `plane_markers.gd` (hit-tested by hand,
  pickable as sketch planes; `Visibility.REFERENCE_PLANES`). Neither is a reference: the axes cannot be picked. VR keeps its own session
  switches and never reads `Part.hidden_reference_planes` (`table_tree_window.gd` `planes_hidden`, `build_tree.gd` `live_part`).
- **The first component is already grounded at the origin** in Flutter (`add_component.dart`), so D1 changes nothing there.
- **More features use the "scattered" axis references** than the plan lists: `PatternDirectionRef` also types `SurfaceFeature.direction_ref`
  (extrude-surface direction) and `MoveFaceFeature.direction_ref`; `PatternAxisRef` also types `MoveBodyFeature.rotation_axis`
  (`backend/app/document/models.py`). They all become `AxisRef` (section 4).
- **Helix's `axis_ref` is a `PlaneRef`, not an axis** (`CurveFeature.axis_ref`, `curve.py` `_resolve_helix_from_bodies`): it needs the plane's x axis
  for where the helix starts. It **stays a `PlaneRef`** (an origin plane already gives "a helix about Z"); see section 14.
- **There is no "plane at an angle about an axis" method** (`PlaneType` has eight methods, none of them angled), so the plan's "accept
  `AxisRef` in create-plane 'angle about axis'" has nothing to change. Adding that method is new work (section 14).
- **The picker lock is a client rule, not in the spec.** Spec section 13 says the Origin rows of other parts are read-only (no bar actions,
  no eye); the lock while a picker is open is Flutter's `AssemblyTreeModel._withPick` ("A default plane of another part (version 6,
  read-only) is locked as a read-only feature row is") and VR's tree view (`occurrence_tree_view.gd`: "a default plane away from the live
  part: no actions, no eye"). D5 is written into the spec as a client rule (section 6).
- **`SketchFixedAxis` is out of scope.** `app/sketch/models.py` `SketchFixedAxis` (`x` / `y`) is the sketch's own u/v direction for a 2D
  pattern (`SketchPatternDirection`); Flutter's `SketchPatternDirectionDto.fixedAxis`, `PatternMirrorDirection.fixedAxis`. It is a local
  axis of the sheet, not a world axis, and keeps working (it could later name an axis line; not needed).
- **A sketch's frame is now worked out by the backend for both clients.** The sketch-feature response carries the whole resolved frame
  (`resolved_frame_origin`, `resolved_x_axis`, `resolved_y_axis`, `resolved_normal`, `schemas.py` `SketchFeatureResponse`), and DIDSA-VR uses it
  (`SketchMath.with_frame`, falling back to `with_origin` and `fixed_basis` for an older backend). The frame does not change in O2 (section 5),
  so VR's frame code is untouched.
- **The refresh that keeps a sketch in step with the part** is `create_plane.refresh_external_references`, run from the features listing
  (`router._sketch_reference_state`) and the external-reference routes; since part 5 it re-solves a scratch copy when it moved a Point. O2 hangs
  the origin geometry on it. **It is gated today:** it snapshots and refreshes only when the sketch has `external_references` or
  `external_curves` (`create_plane.py` around 940), `_sketch_reference_state` returns early for a sketch with none (`router.py` around 1082)
  and `_external_reference_statuses` checks `if sketch.external_references`. Most sketches have none, so O2 must run its origin step
  unconditionally (5.1).

## 3. The origin set

Seven items, the same in every part, never stored as features, never lost (no topology), drawn at the part's world zero:

| Item | Id | Reference | Tree row (v7) | Tree key | Label |
|---|---|---|---|---|---|
| Point | `origin` | `PointRef.fixed_point = "origin"` | `origin_point` | `K#point:origin` | Origin point |
| X axis | `x` | `AxisRef.fixed_axis = "x"` | `origin_axis` | `K#axis:x` | X axis |
| Y axis | `y` | `AxisRef.fixed_axis = "y"` | `origin_axis` | `K#axis:y` | Y axis |
| Z axis | `z` | `AxisRef.fixed_axis = "z"` | `origin_axis` | `K#axis:z` | Z axis |
| XY plane | `XY` | `PlaneRef.fixed_plane = "XY"` (unchanged) | `default_plane` (unchanged) | `K#plane:xy` (unchanged) | XY plane |
| XZ plane | `XZ` | `PlaneRef.fixed_plane = "XZ"` | `default_plane` | `K#plane:xz` | XZ plane |
| YZ plane | `YZ` | `PlaneRef.fixed_plane = "YZ"` | `default_plane` | `K#plane:yz` | YZ plane |

The ids keep what exists: the planes' `XY` / `XZ` / `YZ` (`REFERENCE_PLANE_IDS`, `app.sketch.models.Plane`) and the axes' `x` / `y` / `z`
(`FixedAxis`). The order (point, axes, planes) is Fusion's. The planes keep their frames (`plane_geometry._PLANE_BASIS`: XZ's x axis is -X).
In an assembly the root part's Origin is the assembly origin; each occurrence's Origin is its part's, placed by the occurrence's transform.

## 4. Backend schema (O1)

The owner decision on file compatibility applies: **one reference type replaces the scattered ones**, the native format changes outright,
`SCHEMA_VERSION` is bumped, the repo files are regenerated, no migration. The **HTTP API changes additively** within the session (the plan's
rule: the Pi server and the clients are not updated together): where a request or response shape would break, the old field is kept for a
transition and removed by the cleanup in O5a (section 13).

### 4.1 Model (`backend/app/document/models.py`)

```python
class FixedPoint(str, Enum):
    """The Origin's point (docs/origin-scope.md section 3)."""
    ORIGIN = "origin"

class FixedAxis(str, Enum):          # kept; now "the Origin's axes", used beyond patterns
    X = "x"; Y = "y"; Z = "z"

@dataclass(frozen=True)
class PointRef:                      # exactly one of three (router-validated, as today)
    vertex_ref: SubShapeRef | None = None
    sketch_point_ref: SketchEntityRef | None = None
    fixed_point: FixedPoint | None = None          # NEW: the part origin, (0, 0, 0) in the part's frame

@dataclass(frozen=True)
class AxisRef:                       # NEW; exactly one of four. Replaces PatternDirectionRef and PatternAxisRef
    fixed_axis: FixedAxis | None = None             # an Origin axis: through (0, 0, 0) along +X / +Y / +Z
    edge_ref: SubShapeRef | None = None             # a straight Body edge (its line) or a circular one (its axis)
    face_ref: SubShapeRef | None = None             # a cylindrical Body face (its axis)
    sketch_line_ref: SketchEntityRef | None = None  # a Sketch Line (entity_type LINE)

ORIGIN_POINT_ID = "origin"
ORIGIN_AXIS_IDS = ("x", "y", "z")
REFERENCE_PLANE_IDS = ("XY", "XZ", "YZ")            # unchanged
ORIGIN_ITEM_IDS = (ORIGIN_POINT_ID, *ORIGIN_AXIS_IDS, *REFERENCE_PLANE_IDS)
```

`PlaneRef` is unchanged: `fixed_plane` already is the Origin plane reference, and nothing else names an origin plane. `PatternDirectionRef`
and `PatternAxisRef` are **deleted**; every field they typed becomes `AxisRef`, and the Revolve axes become `AxisRef` under a new name:

| Field | Before | After |
|---|---|---|
| `PatternFeature.direction_1`, `direction_2` | `PatternDirectionRef` | `AxisRef` (direction only) |
| `PatternFeature.axis` | `PatternAxisRef` | `AxisRef` |
| `SurfaceFeature.direction_ref` | `PatternDirectionRef` | `AxisRef` (direction only) |
| `MoveFaceFeature.direction_ref` | `PatternDirectionRef` | `AxisRef` (direction only) |
| `MoveBodyFeature.rotation_axis` | `PatternAxisRef` | `AxisRef` |
| `RevolveFeature.axis_ref` | `SketchEntityRef` (a Line) | **`RevolveFeature.axis: AxisRef`** |
| `RevolveSurfaceFeature.axis_ref` | `SketchEntityRef` (a Line) | **`RevolveSurfaceFeature.axis: AxisRef`** |
| `MateEntityRef` | `subshape_ref` / `plane_ref` / `point_ref` / `midplane` | + **`axis_ref: AxisRef`** (exactly one of five) |
| `MeasureEntityRef` | `subshape_ref` (required) | `subshape_ref` optional + **`origin_item: str`** (one of `ORIGIN_ITEM_IDS`), exactly one (O3a builds it; section 7) |
| `Part.hidden_reference_planes: set[str]` | the three plane ids | **`Part.hidden_origin_items: set[str]`**, any of `ORIGIN_ITEM_IDS`; empty = all seven shown. `reference_planes_hidden` (the derived bool) was kept for the transition and is removed (O5a's cleanup) |

The Revolve field is renamed (`axis`, as `PatternFeature.axis`) so the wire could carry both shapes during the transition (4.2; removed in O5a's cleanup). The
direction-only uses read `AxisRef` the same way and ignore its origin.

### 4.2 Wire (`backend/app/document/schemas.py`)

**As built after O5a's cleanup (16 Dec):** the transition fields named below are gone. A Revolve / Revolve surface body takes `axis` only (`axis_ref` with a value in a request is a 422 that says so, alone or beside `axis`; responses carry `axis` only), and `PATCH .../visibility` takes `origin_item_ids` only (`reference_planes` / `reference_plane_ids` with a value in a request is a 422; responses carry `hidden_origin_items` only). The text below says what O1 added and kept for the transition.

- `PointRefSchema` gains `fixed_point: Literal["origin"] | None`. Additive.
- `AxisRefSchema` (new) with `fixed_axis`, `edge_ref`, `face_ref`, `sketch_line_ref`. It **replaces** `PatternDirectionRefSchema` and
  `PatternAxisRefSchema` and keeps their key names, so every request an old client sends still parses and every response only gains keys
  (`face_ref` / `fixed_axis` null): additive for Pattern, Surface, Move Face and Move Body.
- **O1 (transition; the old shape is gone, see above):** Revolve and Revolve surface create, update and preview bodies take **`axis: AxisRefSchema`**; the old **`axis_ref`** (a Sketch Line
  `SketchEntityRefSchema`) was still accepted and stored as `AxisRef(sketch_line_ref=...)`. Create and preview take exactly one of the two
  (422 otherwise). Update takes at most one: `RevolveFeatureUpdate.axis_ref` is optional today (`schemas.py` around 1161) and Flutter sends it
  only when the user changed it, so neither means "keep the axis"; both is 422. Their
  responses carry `axis` and kept `axis_ref` (the Line when the axis is a Sketch Line, else null). **Transition field**: removed in O5a's
  cleanup (done: `axis` is required on create and preview, optional on update; `axis_ref` is neither read nor answered: a request that gives it a value is a 422 that says so; `null`, `false` and `[]`, which a build before the cleanup sent, are tolerated).
- `MateEntityRefResponse` (also the request side of mates) gains `axis_ref: AxisRefSchema | None`. Additive.
- **O1 (transition; only `hidden_origin_items` and `origin_item_ids` remain, see above):** `PartResponse` and `PartVisibilityResponse` gain `hidden_origin_items: list[str]` (sorted in `ORIGIN_ITEM_IDS` order) and kept
  `hidden_reference_planes` (its planes) and `reference_planes_hidden` (all three planes hidden) derived from it. `PartVisibilityUpdate` gains
  `origin_item_ids: list[Literal[...the seven...]]` and kept `reference_planes` and `reference_plane_ids` (they name planes; the union was
  applied). **Transition fields** `hidden_reference_planes`, `reference_planes_hidden`, `reference_planes`, `reference_plane_ids`: removed in O5a's
  cleanup (done: `origin_item_ids` is the only visibility target for the point, the axes and the planes; a request with only an old field is 422).
- `MeasureEntityRefSchema`: `subshape_ref` optional, `origin_item` added (O3a).
- `GET /health` `api_features` (`backend/app/main.py` `API_FEATURES`) gains `origin.references` (O1) so a client can tell a backend that
  takes `fixed_point`, `fixed_axis` axes and `axis` from an older one, as `feature.insert_before` is used (spec section 13).

### 4.3 Resolution

One module, **`backend/app/document/origin_refs.py`** (new): `resolve_axis_ref(part, bodies, ref, excluded) -> gp_Ax1` and
`axis_ref_direction(...) -> gp_Dir` (direction-only uses), moved and merged from `pattern._axis_from_ref` (edge, face, sketch line),
`pattern.direction_vector` (edge, sketch line, fixed axis) and `revolve._resolve_axis` (sketch line, with its `invalid_axis_ref` errors). A fixed
axis is `gp_Ax1((0, 0, 0), ±dir)`. Callers: `pattern.py`, `move_body.py`, `move_face.py`, `surface.py`, `split.py` (it calls `direction_vector` on a
Surface feature's `direction_ref`), `revolve.py`, `revolve_surface.py`.

- `create_plane.resolve_point_ref_position` gains the `fixed_point` branch: `(0.0, 0.0, 0.0)`. Every `PointRef` user gets it: create-plane
  `THREE_POINTS`, `SketchOrigin.point_ref` (a sketch whose placement origin is the part origin: its projection), mates
  (`assembly_solver._resolve_local_geometry`).
- `assembly_solver._resolve_local_geometry` gains the `axis_ref` branch: `axis_origin`, `direction`, `perp` (`_axis_perpendicular`), exactly the
  shape a straight edge gives, so CONCENTRIC / PARALLEL / ANGLE / COINCIDENT treat it as one.
- **Errors keep their types** (clients show them): `invalid_axis_ref` (Revolve), `invalid_direction_ref`, `non_linear_edge`,
  `unsupported_axis_edge`, `non_cylindrical_face` (pattern). One validator, `router._validate_axis_ref(ref, field_name, direction_only)`, replaces
  `_validate_pattern_direction_ref` and `_validate_pattern_axis_ref`. Direction-only: a straight edge, a cylindrical face (its axis
  direction), a Sketch Line or a fixed axis (today's direction rule plus `face_ref`). Full axis: also a circular edge.
- **Point refs are validated in three places today**; make it one `_validate_point_ref` (exactly one of three): create-plane payload
  validation, `_validate_sketch_origin` (around `router.py` 5730, "origin.point_ref"), and `_validate_mate_entity_ref` (exactly one of five).
- **A Revolve axis must lie in the sketch plane.** A Line of the profile's own Sketch always does; a Line of another Sketch, a fixed axis, an
  edge or a cylindrical face may not (a revolve about Z of a sketch on XY, or about X of a sketch on an offset plane above XY). (O1 checks every kind.) Refuse it before OCCT sees it: `invalid_axis_ref` with the
  reason `axis_not_in_sketch_plane` when the axis direction is not parallel to the plane (1e-6, as 5.1) or its point is off the plane (a
  linear tolerance, 1e-6 mm). Revolve and Revolve surface, create, update and preview; tests for each. AI plans hit this most (section 9).
- **Graph** (`graph.py`): `_revolve_dependencies` and `_revolve_surface_dependencies` read `feature.axis_ref.sketch_id`; make one
  `_axis_dependency(part, ref)` from `_pattern_direction_dependency` and `_pattern_axis_dependency` (a fixed axis depends on nothing, as a
  `fixed_plane` does).
- **Lost / moved references:** `subshape_identity._rebuild` walks every dataclass field, so `AxisRef.edge_ref` / `face_ref` are checked with no
  change; the reported paths change (`axis.edge_ref`, `references[0].axis_ref.edge_ref`). Clients that label paths must know the new ones.
- `mate_suggest.pick_kind`: an `axis_ref` is a new kind `AXIS`, suggested like `ROUND` (CONCENTRIC); a `fixed_point` is `OTHER`. (O4.)

### 4.4 Native format (`backend/app/document/native_format.py`)

- `SCHEMA_VERSION = 2` (the next free one: if P4-II bumped first, take the next).
- `_point_ref_to_dict` / `_from_dict`: `fixed_point`.
- `_pattern_direction_ref_*` and `_pattern_axis_ref_*` become `_axis_ref_to_dict` / `_axis_ref_from_dict`, keys `fixed_axis`, `edge_ref`,
  `face_ref`, `sketch_line_ref` (written as today: every key, null when unset).
- Revolve and Revolve surface: key **`axis`** (an `AxisRef` dict) instead of `axis_ref`; required.
- Mates: `axis_ref` in `_mate_entity_ref_to_dict` / `_from_dict`.
- Part: **`hidden_origin_items`** (sorted, written only when not empty) instead of `hidden_reference_planes`. Delete the read of the old
  `hidden_reference_planes` and the `reference_planes_hidden` bool fallback (no migration).
- O2 adds `world_axis_lines` to a sketch (section 5.2) with no version bump: a new key, written only when not empty.

## 5. The sketch (O2): the frame change and its VR impact

### 5.1 What changes, what does not

- **The frame does not change.** `basis_for_sketch` (anchor plane, alignment, flip / turns, then the placement origin) stays exactly as built;
  a sketch point `(u, v)` is still `resolved_frame_origin + u * resolved_x_axis + v * resolved_y_axis`. `SketchFeature.origin`, Pick origin, the
  "auto" bottom-left corner, `x_axis_ref` alignment: unchanged, and they now only move the sheet's frame (D4).
- **The origin Point moves.** Today `Sketch.origin_point()` makes a Point at local `(0, 0)` and the solver pins it. After O2 the document
  layer keeps that same Point (same id, `origin_point_id`, still pinned, still not deletable or movable) **at the projection of the part origin**:
  `u0 = dot(-O, x)`, `v0 = dot(-O, y)` with `O, x, y` the resolved frame. On a fixed plane with no placement origin that is `(0, 0)` as today,
  so most sketches and files do not change. On a face sketch whose frame sits at the face's corner it is wherever the part origin projects.
- **Axis lines are added** (D2, D6): for each world axis `a` with `|dot(a, n)| < 1e-6`, a **construction Line** from the origin Point to a
  pinned **tip Point** at `(u0, v0) + L * (dot(a, x), dot(a, y))`, `L` a fixed length (start from 10 mm and check part 1's calibration, below).
  Clients draw it infinite (D2); the tip is an implementation detail: never drawn, selected, snapped to, dimensioned to or numbered. The
  tolerances: 1e-6 to add a Line (a plane built from a face of a revolved or patterned body is parallel only to float precision, so 1e-9 would
  miss it), and a looser 1e-4 before retiring one, so a Line does not come and go on round-off. Not `NORMAL_TOLERANCE_DEGREES` (8 degrees is a
  picking tolerance, far too loose).
- **In the backend the axis Line is a segment** (origin to tip, `L` long) but means an infinite line. Every backend operation that uses another
  Line as a boundary or a target treats an axis Line as infinite: trim and extend to it, split at it, and intersection snaps with it (the
  clients snap, 5.4, but the backend's trim / extend / split compute their own intersections). Its Midpoint is never offered (constraint
  menus and snaps). Tests: trim and extend a Line to the X axis beyond the tip, split at it, and no Midpoint target on it.
- **The step runs on every sketch, unconditionally.** The refresh is gated on external references today (section 2), so the origin step is
  either its own call made wherever the refresh is, before the gate, or the gate is removed: `refresh_external_references` (snapshot taken
  whatever the sketch holds), `_sketch_reference_state` and `_external_reference_statuses` lose their early returns for the origin part. The
  resolved frame is already computed once per response (`router._resolved_sketch_frame`, around 1213): reuse it, do not resolve the plane
  twice. Test: a sketch with no external references at all, on a face whose frame sits at its corner, reads its origin at the projected part
  origin after the features listing and after a Pick origin.
- **Geometry tied to the origin follows the part origin.** When the frame moves (Pick origin, flip, rotate, alignment, a redefined plane, an
  upstream change), the origin Point and tips move in local coordinates; part 5's re-solve in `refresh_external_references` (it re-solves a
  scratch copy when it moved any Point and writes it back only if it converged) carries everything constrained to them, while free geometry moves
  with the frame, as 3b decided. A sketch that cannot follow (a conflict) keeps the old write-back rule (rigid guess only) and reads not converged.
- **An axis that stops being parallel** (the plane was redefined): if nothing refers to its Line, the Line and tip are removed; if something
  does, they stay where they were, pinned, and the sketch feature reports a lost reference `world_axis_lines.<axis>` with the reason
  `axis_not_parallel` (the tree's usual red state), as a lost vertex reference keeps its last position.

### 5.2 Sketch model and wire (`backend/app/sketch/`)

- `Sketch.world_axis_lines: dict[str, str]` (`"x"` / `"y"` / `"z"` -> Line id; the Line's `start_point_id` is the origin Point, its
  `end_point_id` the tip). Persisted under `world_axis_lines`, written when not empty (`native_format.sketch_to_dict`, beside
  `origin_point_id`).
- `Sketch.origin_geometry_point_ids` (the origin Point and every tip) and `Sketch.is_origin_geometry(id)` (those Points and the axis Lines):
  the one test every place that special-cases the origin today uses instead of `== origin_point_id`.
- `SketchResponse` (`app/sketch/schemas.py`, beside `origin_point_id`) gains `world_axis_lines: dict[str, str]` (additive). The Lines and tip
  Points are in the ordinary `lines` / `points`, so an older client draws them as short construction lines; it cannot move them (the backend pins
  the tips and the origin and refuses the edits of 5.3).
- The bare `/sketch` API (no SketchFeature) cannot know the part: it keeps `origin_point()` at `(0, 0)` and makes no axis lines. The document
  layer makes them when a SketchFeature is created and, in the refresh, whenever they are missing (the same "ensure" rule `origin_point()` has;
  needed because a client can make the Sketch first and wrap it after).

### 5.3 Places that special-case the origin today (each must also cover the axis lines and tips)

| Where | What |
|---|---|
| `app/sketch/solver.py` (`origin_point_id=` around 708, 727, 755-759, 1354, 1652) | pins the origin in the fixed group; pin every origin-geometry Point |
| `app/sketch/freedom.py` (around 129) | adds the origin to the pinned set; add the tips. Re-run part 1's calibration tests (`tests/test_sketch_freedom.py`): the tips widen the sketch's extent, which sets the probe nudge (bounded 0.02-0.05 mm) |
| `app/sketch/router.py` (`update_point` around 897, the bulk update around 2170, `is_fixed` around 1915 and 1989) | refuse moving the origin; extend to tips, and refuse delete, trim / split / extend, fillet / chamfer of a corner, construction toggle and any edit of an axis Line (find every route that takes a Line id; 422 `origin_geometry_locked`) |
| `app/sketch/numbering.py` (around 98, 157, 181) | the origin has no number; neither do the axis Lines and tips |
| `app/sketch/point_merge.py` (around 111) | the origin cannot be merged; nor can a tip |
| `app/sketch/models.py` (around 4263, "Cannot delete the sketch's origin point") | the delete guard for the origin; extend it to the tips and the axis Lines |
| `app/document/projected_curves.py` (around 348) | the origin is never pruned as unused; nor are the tips and axis Lines |
| `app/sketch/models.py` `origin_point()` (around 1429) | unchanged (the lazy `(0, 0)` Point); the document layer moves it |
| `app/document/create_plane.py` `refresh_external_references` (918) | new step first: place the origin Point and tips from the resolved basis, make missing axis Lines, retire non-parallel ones (5.1). Then the existing reference refresh and part 5's re-solve |
| `app/document/router.py` `_sketch_reference_state` (1071) and the sketch-feature create, `sketch-origin` (around 5748) and `sketch-alignment` (around 5784) PATCHes, and the flip / rotation update | today the refresh runs from the features listing; make sure every route that changes a sketch's frame runs it before answering, so the sketch read next has the origin where it belongs |

Usable in constraints as ordinary geometry: Coincident and Point on Line (to the infinite line), Collinear, Parallel / Perpendicular / Angle,
point-line Distance, Symmetric about a line, Mirror about (a `SketchMirrorInstance` axis is a Line id of the same sketch), a 2D pattern's
`line_id`. Inference snaps onto them (clients, 5.4). A constraint between two pieces of origin geometry only is redundant; P4-I refuses it
(if P4-I is not merged when O2 lands, O2 adds the test and P4-I keeps it green).

### 5.4 Clients

**Flutter sketcher** (`client/lib/sketch/`, O2): `SketchDto` / `sketch_api_client.dart` parses `world_axis_lines`; `SketchController`
(`_originPointId` and its uses: `_isPointDragLocked`, `fixedPointIds` around 3018, the drag pins around 7914 and 7938, the hit-test exclusions
around 4955, 5211, 5604) treats every origin-geometry id as the origin is treated; `sketch_canvas.dart` draws each axis Line infinite across the
canvas, dashed, in `triadColorX` / `Y` / `Z` (`viewport3d/triad.dart`), hit-tests it along its whole length, never draws or hits the tips;
inference snaps a point onto an axis line anywhere along it (Point on Line); `dof_analysis.dart`'s leftovers (after P2) and the colours ignore
origin geometry; the 3D sketch geometry (`viewport3d/sketch_geometry_3d.dart`, `originPointId` around 358 and 1242) draws neither the tips nor the
axis Lines (the 3D view has the real axes, O3a). The origin marker is drawn where the Point is (it already reads the Point's coordinates, not
`(0, 0)`).

**DIDSA-VR impact (O5a):**
- **Frames: none.** VR builds a sketch's frame from the resolved frame (`SketchMath.with_frame`), which O2 does not change; `with_origin` and
  `fixed_basis` stay as the older-backend path.
- **The origin Point: none in the code.** VR reads `origin_point_id` from the backend (`sketch_session.gd` `origin_id`, around 168 and 190) and
  the Point's coordinates (`_point_at_origin`, snapping `snap_resolver.gd` around 90-96, `is_origin`), never assumes `(0, 0)`.
- **What changes:** `sketch_view.gd` draws "the origin's axes" as a cross at sheet `(0, 0)` (around 555-560); after O2 `(0, 0)` is the frame,
  not the origin. Draw the axis Lines from `world_axis_lines` across the sheet window in the axis colours, and keep the `(0, 0)` cross only as a
  grey frame mark. `sketch_session.gd` keeps `world_axis_lines` and treats the tips like the origin (`is_origin` and the fixed / pinned sets
  around 3620, 4125, 4156); `snap_resolver.gd` snaps onto axis Lines along their whole length and never to a tip; point drag and delete refuse
  them (the backend refuses too). `tests/helpers/fake_cad.gd` (the sketch create around 198) returns `world_axis_lines`.
- **Tests that may assume the origin at `(0, 0)` on a face sketch:** `tests/sketch_origin.gd`, `tests/design_table_sketch_origin.gd`,
  `tests/design_table_sketch_frame.gd` (check each).

**Handed over by O2 to O5a (owner, 15 Dec 2026: no interim VR change; O5a makes VR right):**
- **VR's live-backend tests are red against O2's backend until O5a.** `tests/ci_e2e.sh` against O2's branch: 44 failures in 11 tests
  (`e2e_references`, `e2e_references_more`, `e2e_references_face`, `e2e_references_lost`, `e2e_sketch_select`, `e2e_sketch_infer`,
  `e2e_sketch_merge`, `e2e_sketch_methods`, `e2e_loft_sweep`, `e2e_loft_guides_helix`, `e2e_visibility`); all 71 were green against O1's
  backend. On VR's CI (15 Dec, the e2e workflow dispatched with `cad_ref` set to O2's branch, run 49528770542): 30 false lines in **12** tests,
  those eleven plus `e2e_build_tree`, which dimensions the first horizontal line it finds: on CI that was the X axis Line (refused a new length,
  so the part stays 60 wide), locally a user line, so it passes or fails with line order. Check every e2e test that takes "the first" line or
  point of a sketch, not only the twelve. Cause: VR holds the two axis Lines and their tips as ordinary geometry, so a test that counts a sketch's lines (`s.lines.size() == 1`)
  or takes its first one (`s.lines.keys()[0]`) reads an axis Line. Once `sketch_session.gd` keeps `world_axis_lines` apart, count and index
  the user's own Lines (the backend tests' `user_lines` / `user_points` helpers in `backend/tests/test_sketch_part_origin.py` do the same).
  `tests/ci.sh` (no backend) stays green: the regenerated files carry the axis Lines and nothing there counted them.
- **Picking:** an axis Line is hit along its whole length but loses a tie to a user Line drawn on it: Flutter weighs the axis Lines after
  every other edge and lets one win only when it is closer by `_axisPickTieMargin` (`sketch_controller.dart` `_entityAt`). Do the same in VR.
- **What the backend refuses (422 `origin_geometry_locked`, `{type, message, ids}`), so VR should not offer it:** moving, deleting, trimming,
  splitting, offsetting, toggling construction on or re-lengthening origin geometry; a constraint naming a tip; Equal Length or At Midpoint on
  an axis Line; an axis Line as a pattern or mirror **source** (a mirror **about** an axis Line, Point on Line, Collinear and Parallel with one
  are allowed). The origin Point keeps its old 400s. New geometry that lands on a tip (offset, trim, extend, split) gets its own Point; the
  backend never reuses a tip.
- **A lost axis:** when a redefined plane stops being parallel to an axis that something uses (a constraint on its tip, a mirror or pattern,
  a reference dimension, a feature or a mate), its Line stays in `world_axis_lines`, pinned, keeping its direction and length, and the
  feature reports `lost_references` `world_axis_lines.<axis>` with reason `axis_not_parallel`. Draw it from `world_axis_lines` like the
  others; the lost-reference list already carries the path.

## 6. Tree contract version 7 (O3a)

A change of the contract (spec rule: the spec, the reference, the vectors and both clients at once; Flutter in O3a, VR in O5a).

- **Spec section 13**, Origin folder: `count` **7**; when open it lists, in this order, `origin_point` "Origin point" (`K#point:origin`),
  `origin_axis` "X axis" / "Y axis" / "Z axis" (`K#axis:x` / `y` / `z`), then the three `default_plane` rows as now (`K#plane:xy` / `xz` / `yz`).
  The new rows behave as `default_plane` rows do: state `hidden` or `none`, `hidden` flag, no bubble, cannot open, never open keys, read-only away
  from the live part (`hidden` false, state `none`, `type` null when `live` is given). Keys: `#point:` and `#axis:` are new prefixes, so they
  cannot collide with `#plane:` keys or `#origin` (the folder key is `K#origin`; no key starts `K#origin:`).
- **Input** `live.default_planes_hidden` (`{xy, xz, yz}`) is **renamed `live.origin_items_hidden`**: `{origin, x, y, z, xy, xz, yz}`, a
  missing key false. (Renamed with the model field, as the plan says.)
- **Spec section 7** (row kinds list), **8** (key table), **11 / 13** (the filter: the new rows match by label and `:hidden` as the default planes
  do; "axis" lists the three axes of every part row whose Origin is open, as "xy" lists the XY plane today), **12** (never open keys), **9**
  (version 7; which cases changed).
- **Picker rule (new paragraph in section 13, client rule, no vectors):** while a feature picker is open, the Origin rows of a part that is not
  live are locked (today's behaviour); while a **mate picker or Measure** is open, the Origin rows of any part row are pickable (D5). The live
  part's own Origin rows are pickable by any picker that takes their kind.
- `tools/assembly_tree_vectors/reference.py`: `DEFAULT_PLANES` and `emit_origin` (around 344 and 541) become the seven items; the input name;
  `generate.py`: `VERSION = 7` and its history comment, new cases (an Origin open on the live part with some items hidden; on a part row that is
  not live; a filter "axis" and `:hidden` over the new rows; a restore dropping a stored `K#axis:x`), `generate.py --changed` against v6 to list
  the changed cases in spec section 9 (every case listing an `origin_folder` row changes, its `count`; every case with an Origin open gains four
  rows); `test_reference.py`; `docs/assembly-tree/vectors.json`; `backend/tests/data/assembly_tree_rollup_vectors.json` (regenerated; it carries
  no origin rows, only `schema_version`, section 12).
- **Flutter adopts v7 in the same PR:** `assembly_tree_model.dart` (`AssemblyRowKind` gains `originPoint`, `originAxis`; the hidden map;
  `_withPick` takes the D5 rule: a picker gains a flag `takesOtherPartsOrigin`, set by the mate pickers and Measure), `assembly_tree_view.dart` (the row kinds
  around 2178 and the icons around 2456-2505), `part_screen.dart` (`hiddenDefaultPlanes:` around 31607 becomes the origin map; `_onTreeRowTap`
  (around 27108), the long-press and context-menu switches (around 27214, 27248) and the live-row handlers around 31722-31815 gain the two kinds), `test/assembly_tree_model_test.dart` and the vector runner.
- Sequencing (plan, "Sequencing with the tree work"): start when no tree chunk is open, and take the next free contract version (7 unless a
  tree chunk took it). On 8 Dec none is open (DIDSA-CAD #448 and DIDSA-VR #114 are merged); the round-3 device checks may add a chunk.

## 7. Flutter 3D (O3a)

- **Drawing.** `viewport3d/reference_planes.dart` draws the three planes. Add the point and three axes at world zero at a **screen-constant size**
  (an axis a fixed number of logical pixels long, the point a fixed radius), in `triadColorX` / `Y` / `Z`; each item honours
  `Part.hidden_origin_items`. Only the live part's Origin is drawn in 3D (as the planes today); another part's Origin is reached through its tree
  rows (D5) and, in O4, drawn while a mate picker has it in hand.
- **Picking.** `SelectionEntityKind` (`selection_hit_test.dart`) gains `originPoint` and `originAxis` beside `referencePlane`, with the
  selection filter, Select Other, the selection drawer and context panel (`selection_filter.dart`, `select_other_sheet.dart`,
  `selection_list_drawer.dart`, `selection_context_panel.dart`, `selection_actions.dart`). Hit test in screen space (a point radius, a segment
  distance).
- **Pickers that accept them:** sketch plane (planes, as now); Revolve and Revolve surface axis (an axis: send `axis: {fixed_axis}`; the
  axis pick may also take a straight or circular Body edge, which O1 makes valid); Pattern direction and axis, Move Body rotation axis, Move
  Face and Surface direction (`fixed_axis`, wire unchanged); Mirror plane (planes, as now); create plane `THREE_POINTS` (the origin point as
  `{fixed_point: "origin"}`); Measure (`origin_item`, below); mates in O4. `move_face_panel.dart` and `surface_panel.dart` already offer X / Y / Z by
  buttons: keep them, and let a pick of an origin axis set the same value.
- **DTOs** (`api/document_api_client.dart`): `AxisRefDto` replaces `PatternDirectionRefDto` (around 717) and `PatternAxisRefDto` (around 746);
  `PointRefDto` (around 551) gains `fixedPoint`; Revolve DTOs send and read `axis`; `MateEntityRefDto` (around 2430) gains `axisRef`; Part DTOs
  read `hidden_origin_items` and the visibility call sends `origin_item_ids`.
- **Visibility:** `_hiddenReferencePlanes` (`part_screen.dart`, `part_viewport.dart`, `sketch/sketch_screen.dart` passes all three hidden) becomes
  the origin items' set. "Show / Hide Reference Planes" (`viewport_context_menus.dart` around 120, `part_toolbar.dart` `referencePlanesHidden`)
  becomes **Show / Hide Origin** (all seven); each row's eye in the tree hides one item.
- **Triad (D3):** delete `PartViewport.anchorTriadAtOrigin` (`part_viewport.dart` around 1115, its painter around 8257, the call in
  `part_screen.dart` around 33126); while a tool panel is open (`_anyToolPanelOpen`) the triad is not painted. Its tests change with it.
- **Measure** (`backend/app/document/measure.py` and its client): `MeasureEntityRef.origin_item` resolves to geometry, not a sub-shape. The
  point is `BRepBuilderAPI_MakeVertex` at the origin, so the existing pair code works for it; an axis and a plane need the analytic cases
  `measure.py` already has for faces and axes (`_axis_to_axis_distance`, `_point_to_plane_distance`) fed from a `gp_Ax1` / `gp_Pln` rather than a
  shape, not a finite OCCT edge or face (a closest point past its end would be wrong). Results: point-point, point-axis, point-plane, axis-axis,
  axis-plane (angle, distance when parallel), plane-plane, and each against a picked vertex, edge or face where the existing code can answer.
  On an occurrence the item is placed by its transform, as `occurrence_id` already is.

**Built in O3a (DIDSA-CAD #467, merged 15 Dec 2026); handed over to O4, O5a and O5b.** What later sessions build on, and what O3a left:

- **Tree v7 as built:** row kinds `origin_point` / `origin_axis`, labels "Origin point" and "X axis" / "Y axis" / "Z axis", keys `K#point:origin`
  and `K#axis:x` / `y` / `z`, input `origin_items_hidden` (`origin`, `x`, `y`, `z`, `xy`, `xz`, `yz`). `generate.py --changed` against v6: 36
  cases (spec section 9 lists them); 191 cases in all. The root lists its own Origin folder only while it is the live row (spec section 7), so
  every non-live Origin row belongs to an occurrence row and its owner is the row key before `#`.
- **For O4 (mates).** `AssemblyPicker.takesOtherPartsOrigin` exists and nothing sets it yet: the mate pickers set it (D5). Measure is not a tree
  picker: while Measure is open, a tap on any part's Origin row toggles that item with its occurrence id (`part_screen.dart` `_onTreeRowTap`,
  `_originEntityOfRow`, `_originRowOwnerKey`), so Measure's half of D5 is done. `_onLiveTreeRowPick` already turns a non-live Origin row into a
  selection with its owner's occurrence id, for a picker that allows it. **Not built: `MateEntityRefDto.axisRef`** (the section 7 DTO list named
  it; O3a left mates alone): O4 adds it. In 3D, `viewport3d/origin_items.dart` draws one Origin; `originScreenGeometry(camera, size,
  transform:)`, `originItemRayDistance(..., transform:)` and `originItemDistanceTo(..., transform:)` take a placement (O3a passes the focus
  transform), so the in-hand component's Origin is the same code with its world transform. A pick of it must carry the occurrence id:
  `originItemIdsOf` and the default planes' highlight light only items with an empty id (the live or focused part's). Ties: a body vertex or
  edge beats an Origin item only when it lies on the item (`originPickLosesTie`); otherwise the nearer along the ray wins.
- **Feature pickers and D5:** Revolve and Revolve surface refuse an edge of another placed occurrence as their axis ("The axis must be in this
  part"). Mirror's plane, Pattern's direction and axis, Move Body's rotation axis and Move Face's direction still take another occurrence's face
  or edge from 3D, as on `main` before O3a (section 14).
- **Make Focus:** the Origin point and axes and, since O3a's review, the three default planes are drawn, highlighted and hit in the focused
  part's frame (they were drawn at world zero before; created planes already followed the focus). Measure sends them as the focused part's
  `origin_item` with an empty occurrence id.
- **Measure as built (for O5b's `measure_tool.gd`):** `origin_item` replaces `subshape_ref` (exactly one; 422 `invalid_measure_selection`,
  reason `subshape_ref_or_origin_item`). Two Origin items, or an Origin axis or plane against a picked point (a vertex, or a circle edge's
  centre), are measured analytically as infinite lines and planes. Against any other picked edge, face or body the picked side stays finite:
  `distance`, `point_a`, `point_b` are on the sub-shape itself, and `angle_degrees` (new in `MeasurementResult`), `axis_distance` /
  `axes_parallel` (a straight edge's, a circle's or a cylinder's axis) and `normal_distance` / `faces_parallel` (a parallel planar face) come from
  the infinite readings. `face-owner-features` refuses an Origin item (422 `subshape_ref_required`); `component-pattern-direction` takes an
  Origin axis and returns its direction.
- **For O5a's cleanup (done 16 Dec):** Flutter sent `origin_item_ids` and Revolve's `axis`, and read `hidden_origin_items`, but kept three transition
  reads and writes that the cleanup removed with the backend fields: `setVisibility` always sends `reference_planes` (false) and still accepts
  `referencePlanes` / `referencePlaneIds` (no caller passes them); `hiddenOriginItemsFromJson` falls back to `hidden_reference_planes` /
  `reference_planes_hidden`; `FeatureDto.fromJson` reads a Revolve's `axis_ref` before `axis.sketch_line_ref` (`helixAxisRef`, a `PlaneRefDto`, is
  Helix's and stays).

## 8. Assemblies (O4)

- **The assembly origin** is the root part's Origin (`MateEntityRef.occurrence_id == ""`, the root's own content, as `MeasureEntityRef` uses
  it). The backend already accepts a mate whose one side is the root's own content: `_validate_mate_entity_ref` and
  `_check_mate_occurrence_path` (`router.py` around 4208-4230) take `""`. What the solver then does with an origin item on the root is O4's
  first measurement.
- **Each occurrence's Origin is pickable for mates** (D5): in the tree (lift the lock for the mate pickers, section 6) and in 3D: while a mate
  picker is open, the Origin of the component under the pointer (or the selected one) is drawn at its placement and can be picked. A pick
  makes a `MateEntityRef` with `point_ref {fixed_point}`, `axis_ref {fixed_axis}` or `plane_ref {fixed_plane}` and the occurrence's id. Which
  mate types take which kind: as a straight edge (axis), a vertex (point), a planar face (plane) today; the router's `_validate_mate_entity_ref`
  rules apply unchanged once `axis_ref` is accepted.
- **Mate to origin** (D1): a component menu action (and VR's in O5b). Recommended form: three COINCIDENT mates between the component's XY / XZ
  / YZ and the root's, aligned, which fully define it; first measure what the assembly solver answers for them (DOF 0, converged, no conflict;
  it accepts redundant-but-consistent mates through its residual check). If it does not settle, use COINCIDENT origin points plus PARALLEL
  Z axes plus PARALLEL X axes and say why. Offered on a component that is not grounded; on a grounded one the action says "grounded: Float it
  first", as VR's mates tool does. The first component stays grounded (D1).
  **Measured in O4 (15 Dec)** with `POST /document/parts/{id}/mates?occurrence_id=...&solve=group` and with the three mates in one solve, a
  10 x 10 x 7 box part placed at six starting poses ((40, 30, 5) unturned and turned 30 degrees about Z, (-12, 7, 40) turned 170 degrees
  about (1, 2, 3), (3, -8, 2) 120 degrees about (1, 1, 1), the origin turned 180 degrees about X, (5, 5, 5) 90 degrees about Y): every
  solve converged, `constraint-status` reads `fully_constrained` with DOF 0, the three mates' statuses `ok`, no `X-Mate-Tolerance`, and the
  placement is the identity. The fallback form (coincident origin points, parallel Z, parallel X) answers the same; not used. Built as
  `POST /document/parts/{part_id}/occurrences/{occurrence_id}/mate-to-origin`: the three mates solved together (`solve=group`), stored
  only when the solve converges (422 `mate_solve_did_not_converge` otherwise, nothing stored), 422 `occurrence_is_fixed` on a grounded
  component; `API_FEATURES` `origin.mates`.
- `mate_suggest.py` (`pick_kind` around 47): the `AXIS` kind (4.3); with a round face or circle, suggest CONCENTRIC.
- `mate_status.py`, `mate_measure.py`, `occurrence_moves.py`, `pattern_dissolve.py`, `section.py`, `assembly.py`, `assembly_group.py`: they copy or
  read mate references; check each still carries an `axis_ref` (most go through `dataclasses.replace` or `_rebuild` and need nothing;
  `assembly_group.py` around 522 builds `MateEntityRef(... plane_ref=...)` for a Width mate's sides, unaffected).
- `ComponentPatternAxis` (a free origin and direction, deliberately not resolved from geometry) is **not** changed: picking an occurrence's
  axis for a component pattern is later work (section 14).

## 9. The AI plan (O3b)

The plan language is validated by the backend (`ai_plan.py`, `ai_plan_schemas.py`) and run by Flutter (`client/lib/ai/ai_plan.dart`,
`ai_plan_translator.dart`, described to the model by `ai_scoping_prompt.dart`), so both change in one PR:

- `RevolveStep.axis_ref: str` (the `local_id` of a `sketch_line` step) becomes **`axis: AxisStep`**.
- `PatternDirectionStep` and `PatternAxisStep` become one **`AxisStep`**: `fixed_axis` or `sketch_line_ref` (a `local_id`), exactly one. This
  also lets a Circular Pattern turn about Z, which `PatternAxisStep` could not (its docstring says why: `PatternAxisRef` had no fixed axis).
- `MoveBodyStep.rotation_axis` takes `AxisStep`.
- `MateEntityRefStep`: `point_ref` may be `{fixed_point: "origin"}`; new `axis_ref` (`{fixed_axis}` only: a plan has no edges, as today).
- `MirrorPlaneStep` keeps `fixed_plane`. `CreatePlaneStep`'s points may be the origin.
- Translator: `_axis_ref` / the direction helper (`ai_plan.py` around 1613-1643) and Flutter's twin build `AxisRefDto`; the summary
  (`ai_plan_summary.dart`) names the origin items; the prompt (`ai_scoping_prompt.dart`) and `docs/ai-modelling/03-structured-plan-schema.md`,
  `04-translator-and-execution.md`, `07-editable-system-prompt.md` describe the new shapes. Tests: `backend/tests/test_ai_plan_validate.py`,
  `test_validation_uses_body_cache.py`, `client/test/ai_scoping_prompt_test.dart`, `ai_plan_translator_test.dart`.
- The AI eval fixtures (`tools/ai_eval/fixtures/plt-platform-6m-25t/plan/*.json`) use none of these steps' axis fields (checked: their
  `rotation_axis` is `move_component`'s free vector, which does not change), nor do the selftest bundles (`tools/ai_eval/selftest/`); the
  fixtures' `.didsa` files are regenerated in O1 for the version alone.
- **No old plans** (owner, 8 Dec): the plan stays `"version": 1` (`PlanValidateRequest.version`, `ai_plan_schemas.py` around 774) and a
  Revolve step with the old `axis_ref` string is refused like any unknown field; no alias, no migration. Plans and zips written from an older
  hand-off do not import. Pattern's directions and axis and Move Body's rotation axis keep working unchanged: `{"sketch_line_ref": ...}` and
  `{"fixed_axis": ...}` are already `AxisStep`'s two shapes.
- **O1 already widens plan mates.** `MateEntityRefStep` reuses `PlaneRefSchema` / `PointRefSchema` verbatim and converts them through the
  router (`ai_plan._mate_entity_ref_from_step`, around 1252-1303), so once O1 adds `fixed_point` a plan mate with `point_ref: {"fixed_point": "origin"}`
  validates. O1 adds one `test_ai_plan_validate.py` case showing the dry run resolves it (on `""` and on a placed component), or refuses it
  cleanly if it cannot. O3b adds `axis_ref` to that step and to the exactly-one check (around 1264).
- **The "backend is older" gate** (`client/lib/ai/ai_plan_features.dart` `requiredApiFeatures`): a plan using a fixed or non-line axis on
  Revolve or a circular Pattern, an origin `point_ref` or an `axis_ref` in a mate needs O1's `origin.references`; add it, so importing a zip
  against an older backend says so once instead of failing step by step.
- **Keep the hand-off lean.** The prompt is sent on every turn and pasted whole into external chats: every option it teaches costs tokens and is
  one more thing a model can pick wrongly. So:
  - The prompt is not taught origin mates (in-app or external: `assemblyModeVocabularyText` and
    `assemblyModeExternalVocabularyText`, around 1033 and 1091, the hand-off preambles in `ai_plan_export.dart` and the mates-fix package stay as they are). Plans may still use them (they
    validate); face selectors remain the taught way to mate, and the line "plane_ref/point_ref also exist but are rarely what you want"
    (around 743) stays.
  - The axis change replaces text, it does not add it: Revolve's `axis_ref` line (around 291) and vocabulary (around 341), Move Body's
    `rotation_axis` (around 443) and the circular-pattern paragraph that explains why `axis` cannot be a fixed axis (around 464-469) become one
    short `AxisStep` description, plus one line for the in-plane rule (4.3). The worked revolve example (around 1287) may switch to a world
    axis if that shortens it.
  - Report the prompt's length (in-app and `externalHandoff: true`, each generation mode) before and after in the PR; it should not grow.
- `docs/ai-modelling/09-existing-part-editing.md` (around 37) and `12-provenance-edge-selectors.md` (around 125) also name `revolve.axis_ref`:
  update them with 03, 04 and 07.
- Unchanged and checked: the existing-part summary skips construction entities (`ai_existing_part_summary.dart` around 89), so O2's axis lines
  never reach the model; the render-back check draws the B-rep in the backend (`line_drawing.py`), so viewport origin glyphs cannot reach it.

**Built in O3b (DIDSA-CAD #468, merged 15 Dec 2026); handed over to O4 and O5a.**

- **As built:** `AxisStep` / `AiAxisStep` for every plan axis (Revolve `axis`, Pattern `direction_1` / `direction_2` / `axis`, Move Body `rotation_axis`);
  `MateAxisStep` / `AiMateAxisStep` (`fixed_axis` only) as a plan mate's `axis_ref`; a plan mate's `point_ref` takes `{fixed_point: "origin"}`;
  `create_plane` `three_points` entries are a `sketch_point` `local_id` or `{"fixed_point": "origin"}` (`OriginPointStep` / `AiCreatePlanePoint`).
  The old revolve `axis_ref` is refused by a `model_validator` on `RevolveStep` and by Flutter's parser (a `FormatException`); other stray keys are
  ignored, as on every other step kind. The plan stays `"version": 1`.
- **For O4:** `MateEntityRefDto.axisRef` **already exists** (O3b added it, with `fromJson` / `toJson`); O4 only builds the picks that fill it.
  The plan mate path now checks a side's `point_ref` with the router's `_validate_point_ref`, so a plan mate and a real mate agree.
- **For O5a's cleanup grep:** `axis_ref` is not only the Revolve transition field now. `MateEntityRef.axis_ref` (O1), the plan's
  `MateEntityRefStep.axis_ref` and Flutter's `AiMateEntityRefStep.axisRef` / `MateEntityRefDto.axisRef` are real, permanent fields: remove only
  Revolve's `axis_ref` (the response field and the request field of `RevolveFeatureCreate` / `Update`), never those. O3b changed no HTTP
  schema and added no `API_FEATURES` name: `origin.references` covers it, and `ai_plan_features.dart` asks for that name.
- **Left, by design:** the prompt teaches no origin mates and no origin plane points (scope 9, lean hand-off); a model may still use them and
  the validator accepts them. The prompt's revolve text says a `fixed_axis` suits an unoffset XY / XZ / YZ sketch only. The backend gate
  (`missingApiFeatures`) is called only for a mates plan, so a revolve or pattern in a part plan against an older backend is not gated. No live
  model was run on the new axis text.

## 10. VR (O5a, O5b)

**O5a: the tree, the sketch, the new wire, and the cleanup.**
- Contract v7: copy `vectors.json` to `tests/fixtures/assembly_tree_vectors.json`; `scripts/tree/occurrence_tree_model.gd` (`DEFAULT_PLANES`
  around 954, the Origin emit around 998-1003, the kinds around 1073-1077, `NON_MATCHING_KINDS`, `OPEN_KINDS`); `occurrence_tree_view.gd` (the
  kinds around 2109-2112); `design_table/build_tree.gd` `live_part` (`default_planes_hidden` around 413 becomes `origin_items_hidden`: VR's
  "Origin, axes" switch for the point and axes, "Ref. planes" for the planes); `design_table/table_tree_window.gd` (the kinds around 354-407,
  535, 582: the eyes of the new rows drive `Visibility.ORIGIN_AXES`); `tests/occurrence_tree_model.gd` (`version == 7`, the per-kind counts
  around 218), `tests/tree_c8.gd`, `tests/tree_x11.gd`, `tests/design_table_build_tree.gd`, `tests/design_table_visibility_tree.gd`.
- The sketch (section 5.4).
- The wire: Revolve sends `axis` (`design_table/part_features.gd` around 68 builds `axis_ref` from a Sketch Line); a revolve axis may also be
  an origin axis (picked in O5b). Pattern, Move Face (`pattern_tool.gd` around 160-223, `move_face_tool.gd` around 89, `part_features.gd` around
  304) already send `fixed_axis` and keep working; `helix_tool.gd`, `gear_common.gd`, `mirror_tool.gd`, `split_tool.gd`, `build_tree.gd` around 114
  keep `fixed_plane` unchanged. `docs/backend-api-notes.md`, `docs/status.md`.
- **Cleanup (a small DIDSA-CAD PR, last):** once Flutter (O3a) and VR (this session) send `axis` and `origin_item_ids` and read
  `hidden_origin_items`, delete the transition fields of 4.2 (Revolve `axis_ref`; `hidden_reference_planes`, `reference_planes_hidden`,
  `reference_planes`, `reference_plane_ids`). Grep both clients for them first. **Revolve's `axis_ref` only:** Helix's
  `CurveFeature.axis_ref` (a `PlaneRef`; VR `helix_tool.gd` around 286, `part_features.gd` around 194 and 215; Flutter `helixAxisRef` in
  `document_api_client.dart` around 1637) and the AI plan's step fields are not transition fields and stay. Grep for the Revolve DTOs and
  routes, not the bare name.

**Handed over by O5a to O5b (16 Dec).** VR's sketch keeps `axis_lines` / `axis_tips` apart from `lines` / `points`; code that needs every line (the drag projector) asks `session.all_lines()`, and `is_axis_line` / `is_origin_geometry` / `axis_of` tell them apart. In VR's tree the seven Origin items all draw as row kind `plane` (the row's `srow["kind"]` still says `origin_point` / `origin_axis` / `default_plane`; `ORIGIN_ITEM_ICONS`); their eyes toggle the session switches `Visibility.ORIGIN_AXES` and `Visibility.REFERENCE_PLANES`, not the backend's visibility route. The D5 picker rule is not built in VR: the rows are read-only and a press selects nothing. `design_table/origin_axes.gd` is untouched. Revolve sends `axis` with `sketch_line_ref` only; a fixed, edge or face axis is O5b's. Not built, now O5b's: a dimension to an axis Line (`_ghosts_for` returns none). The Z axis in a sketch is not a gap: it is the sheet's normal on an XY-parallel sketch, so the backend lists no line. `docs/backend-api-notes.md` ("O5a in this client") has the rest.

**O5b: the origin in 3D, picks and mates.** **Built 16 Dec 2026 (DIDSA-VR #125 and DIDSA-CAD #472, merged, VR first).** The Progress table (section 13) says what was built and how it was run; the list below is the brief as it was given, and "Handed over by O5b" after it says what is left.
- **Also here (left open by O1's review and O5a):** a dimension to an axis Line in the sketch (`_ghosts_for` returns none; point-to-axis distance first, then an angle if the backend takes it); the reference kinds VR's tools do not yet read back (`pattern_tool.gd` reads only `sketch_line_ref`, a rectangular pattern's edge or face direction, a Move Face's edge or face axis summary, a mate's `axis_ref` in `mates_tool.gd`). **Not here, by design:** the Z axis in a sketch (the sheet's normal: no line; in 3D it is an Origin item).
- `design_table/origin_axes.gd` becomes pickable (the point and the three axes, hit-tested by hand as `plane_markers.gd` does its planes); a pick
  feeds the revolve axis, the pattern direction and axis, move face / body, and the mates tool.
- `scripts/mates_tool.gd` (the reference kinds around 304-306): `point_ref {fixed_point}`, `axis_ref {fixed_axis}`, `plane_ref {fixed_plane}` on any
  occurrence; the World tree's Origin rows pickable while the mates tool picks (D5); **Mate to origin** in VR's component menu, O4's form.
- `scripts/measure_tool.gd` (it posts `MeasureEntityRef`s with a `subshape_ref`, around 143-156): an origin pick sends `origin_item`.
- `docs/backend-api-notes.md`, `docs/status.md`. Never "works on the headset".

**Handed over by O5b (16 Dec).** What a later session builds on:
- **Picking.** `scripts/origin_pick.gd` is the pure maths (`hit`, a ray against the point and the three axes; `wire_ref`, `measure_item`, `item_of_key`, `owner_of_key`, `mate_to_origin_refusal`). The point wins, else the axis the ray passes nearest; reach 0.02 m, the point's twice that (guesses, not tried by hand). On the design table `design_table/origin_axes.gd` is the picker and `table_editor.gd` has a `pick_origin` state (Move Face's and Move Body's "Pick axis", pressed again to call off; Revolve and Pattern pick an axis in their own states). In the world `scripts/world_origin.gd` draws and hit-tests the assembly's Origin and the Origin of the component under the laser, in that occurrence's frame, while the Mates tool or Measure picks; a face clearly nearer (1 cm) wins.
- **Wire.** Origin picks are `occurrence_id` plus `point_ref` / `axis_ref` / `plane_ref` `fixed_*` (the root is `occurrence_id ""` and is never the part that moves); Measure sends `origin_item` (`{occurrence_id, origin_item}` per side). A gear, rack, screw or limit mate takes no Origin; a Width or Symmetric mate takes Origin planes only.
- **D5 in the tree.** The World tree's Origin rows are pickable only while the Mates tool or Measure (not a local-only one) picks, with the row's own occurrence id (`occurrence_tree_view.gd` `origin_pick_tool`); elsewhere they stay read-only and the status line says what would make them pickable. The feature pickers keep their own part's Origin only.
- **Mate to origin.** `mates_tool.gd` `mate_to_origin` (`POST .../mate-to-origin`; the three mates, DOF 0); the button is in the **World tree's bar only** (`occurrence_tree_model.gd` action `mate_origin`, dropped by the view for the table's PARTS tab and a room's tree because the bar-width render tests showed no room).
- **Features.** Move Body has a rotation (`rotation_axis` + `rotation_angle_degrees`). Other reference kinds read back and are kept (`PartFeatures.compact_ref` strips the null kinds the backend answers). **To clear a Move Body's turn on an edit send `rotation_angle_degrees: 0.0`:** `PATCH /move-body-features` reads a `null` axis or angle as "keep" (checked live), so the stored axis stays, inert.
- **Sketch.** A Point or Line to an axis Line takes a perpendicular Distance or an Angle against the infinite line; the backend refuses Equal length and Midpoint on one and lists no line-to-line distance for two axis Lines.

## 11. Every consumer to change

From `git grep -lwE` over the names the brief lists (`fixed_plane`, `hidden_reference_planes`, `fixed_axis`, `FixedAxis`, `axis_ref`,
`PointRef`, `MateEntityRef`, `origin_folder`, `originFolder`, `default_plane`, `default_planes_hidden`) plus `PatternDirectionRef`,
`PatternAxisRef`, their Dart DTO names, `axisRef`, `fixedAxis`, `fixedPlane`, `hiddenReferencePlanes`, `referencePlanesHidden`, `defaultPlane`.
Rerun it at the start of each session; "no change" rows are listed so nobody re-checks them.

### 11.1 DIDSA-CAD backend (`backend/app/`)

| File | Change | Session |
|---|---|---|
| `document/models.py` | `FixedPoint`, `AxisRef`, `PointRef.fixed_point`, the fields of 4.1, `MateEntityRef.axis_ref`, `Part.hidden_origin_items`, `ORIGIN_*` ids; delete `PatternDirectionRef`, `PatternAxisRef`; docstrings | O1 (Measure: O3a) |
| `document/schemas.py` | 4.2 | O1 (Measure: O3a) |
| `document/router.py` | converters (`_pattern_direction_ref_to_domain` / `_to_schema`, `_pattern_axis_ref_*`, around 893-925) become `_axis_ref_*`; `_validate_axis_ref`, `_validate_point_ref`; Revolve / Revolve-surface create, update, preview take `axis` or `axis_ref`; responses; `set_part_visibility` (around 3783) and `_part_response` (around 558); `_validate_mate_entity_ref` (around 4208); the sketch routes of 5.3 | O1, O2 |
| `document/native_format.py` | 4.4; O2's `world_axis_lines` | O1, O2 |
| `document/origin_refs.py` (new) | 4.3 | O1 |
| `document/pattern.py` | `_axis_from_ref` and `direction_vector` move to `origin_refs.py`; `_FIXED_AXIS_DIRECTIONS` with them | O1 |
| `document/revolve.py`, `revolve_surface.py` | `_resolve_axis` moves to `origin_refs.py`; read `feature.axis` | O1 |
| `document/move_body.py`, `move_face.py`, `surface.py`, `split.py` | call `origin_refs` | O1 |
| `document/create_plane.py` | `resolve_point_ref_position` `fixed_point`; `refresh_external_references` origin step (5.1) | O1, O2 |
| `document/plane_geometry.py` | docstrings only (`PointRef` mentions) | O1 |
| `document/graph.py` | `_axis_dependency` (4.3) | O1 |
| `document/assembly_solver.py` | `axis_ref` branch in `_resolve_local_geometry`; `fixed_point` through `resolve_point_ref_position`. (Its `fixed_axis` at around 569 is a parameter name: no change) | O1 |
| `document/mate_suggest.py` | `AXIS` kind | O4 |
| `document/measure.py` | `origin_item` (section 7) | O3a |
| `document/ai_plan.py`, `ai_plan_schemas.py` | section 9 | O3b |
| `document/curve.py` | none (Helix keeps `PlaneRef`) | - |
| `document/sweep.py`, `sketch_origin.py`, `subshape_identity.py`, `assembly.py`, `assembly_group.py`, `occurrence_moves.py`, `pattern_dissolve.py`, `section.py` | none expected (docstrings, or generic walks); check that a mate's `axis_ref` survives each | O1 / O4 check |
| `document/step_assembly.py` | `build_native_payload(..., schema_version: int = 1)` defaults to `SCHEMA_VERSION` | O1 |
| `document/add_component.py` | none (compares the two files' versions) | - |
| `sketch/models.py` | `world_axis_lines`, `origin_geometry_point_ids`, `is_origin_geometry`; `SketchFixedAxis` unchanged | O2 |
| `sketch/solver.py`, `freedom.py`, `router.py`, `numbering.py`, `point_merge.py`, `schemas.py`; `document/projected_curves.py` | 5.3 | O2 |
| `main.py` `API_FEATURES` (`GET /health`) | `origin.references` (O1), `origin.sketch_axes` (O2), `origin.measure` (O3a) | O1-O3a |

Backend tests: 61 test files name one of these today; the ones that build `PatternDirectionRef` / `PatternAxisRef` / Revolve `axis_ref` or
`hidden_reference_planes` change with O1 (chiefly `test_stage_j_pattern.py`, `test_stage_k_pattern_circular.py`, `test_stage_l_pattern_skip.py`,
`test_stage_f_revolve.py`, `test_stage_f_graph.py`, `test_revolve_surface_feature.py`, `test_revolve_thin.py`, `test_surface.py`,
`test_surface_graph.py`, `test_stage_native_format.py`, `test_part_visibility.py` (its old-bool test is deleted), `test_resolve_feature_produces.py`,
`test_ai_plan_validate.py`). New: `tests/test_origin_refs.py` (every consumer with each kind of `AxisRef`, the origin `PointRef`, the
errors), `tests/test_sketch_part_origin.py` (O2).

### 11.2 DIDSA-CAD Flutter (`client/lib/`)

| File | Change | Session |
|---|---|---|
| `api/document_api_client.dart` | `AxisRefDto`, `PointRefDto.fixedPoint`, Revolve `axis`, `MateEntityRefDto.axisRef`, `hidden_origin_items`, visibility, Measure | O3a (Mates: O4) |
| `api/sketch_api_client.dart` | `world_axis_lines` (its `SketchPatternDirectionDto.fixedAxis` is sketch-local: no change) | O2 |
| `assembly/assembly_tree_model.dart`, `viewport3d/assembly_tree_view.dart` | contract v7, the picker rule | O3a (mate pickers' flag set: O4) |
| `viewport3d/part_screen.dart` | origin pickers, visibility, tree rows, triad call, Revolve axis, Mate to origin | O3a, O4 |
| `viewport3d/part_viewport.dart`, `reference_planes.dart`, `triad.dart` | drawing, hit test, triad (D3) | O3a |
| `viewport3d/selection_hit_test.dart`, `selection_filter.dart`, `select_other_sheet.dart`, `selection_list_drawer.dart`, `selection_context_panel.dart`, `selection_actions.dart` | `originPoint`, `originAxis` kinds | O3a |
| `viewport3d/move_face_panel.dart`, `surface_panel.dart`, `mirror_panel.dart` | an origin pick sets the axis / plane | O3a |
| `viewport3d/width_pick.dart` | Width's sides may be origin planes of an occurrence | O4 |
| `viewport3d/part_toolbar.dart`, `viewport_context_menus.dart` | Show / Hide Origin | O3a |
| `gear/gear_design_screen.dart`, `bevel_design_screen.dart`, `gear_chain_design_screen.dart` | none (`PlaneRefDto.fixedPlane` unchanged) | - |
| `sketch/sketch_controller.dart`, `sketch_canvas.dart`, `sketch_screen.dart`, `dof_analysis.dart`; `viewport3d/sketch_geometry_3d.dart` | 5.4 (the `fixedAxis` hits in `sketch_controller.dart`, `pattern_mirror_expansion.dart`, `sketch_geometry_3d.dart` are sketch-local: no change) | O2 |
| `ai/ai_plan.dart`, `ai_plan_translator.dart`, `ai_scoping_prompt.dart`, `ai_plan_summary.dart`, `ai_plan_features.dart` | section 9 | O3b |
| `assembly/assembly_graph_composer.dart` (`'schema_version': 1`, around 471), `assembly/relative_path.dart` (comment around 52) | the version from the backend's constant or the files read, not a literal | O1 |

Flutter tests naming these today: `ai_scoping_prompt_test.dart`, `assembly_tree_helpers_test.dart`, `assembly_tree_model_test.dart`,
`document_api_client_test.dart`, `mate_first_guess_m4_test.dart`, `mate_hover_light_test.dart`, `mate_measured_distance_m41_test.dart`,
`part_screen_test.dart`, `pattern_followers_test.dart`, `sketch_controller_test.dart`, `sketch_geometry_3d_test.dart`, `touch_pivot_test.dart`,
`width_mate_test.dart`; plus every test holding a native document inline (section 12).

### 11.3 DIDSA-CAD tree contract and tools

`docs/assembly-tree/spec.md` (sections 7, 8, 9, 11, 12, 13), `tools/assembly_tree_vectors/reference.py`, `generate.py`, `test_reference.py`,
`docs/assembly-tree/vectors.json`, `backend/tests/data/assembly_tree_rollup_vectors.json` (O3a; the rollup's `schema_version` in O1, by
rerunning `generate.py`). `tools/assembly_tree_vectors/generate.py` `native_document` (around 1164) writes `"schema_version": 1`: take the
backend's constant (O1).

### 11.4 DIDSA-VR (`scripts/`)

| File | Change | Session |
|---|---|---|
| `tree/occurrence_tree_model.gd`, `tree/occurrence_tree_view.gd`, `design_table/build_tree.gd`, `design_table/table_tree_window.gd` | contract v7 | O5a |
| `design_table/sketch_session.gd`, `sketch_view.gd`, `snap_resolver.gd`, `point_drag.gd` | axis lines and tips (5.4) | O5a |
| `design_table/part_features.gd` | Revolve `axis` (around 68) | O5a |
| `design_table/features/pattern_tool.gd`, `move_face_tool.gd`, `move_body_tool.gd`, `feature_tool.gd`, `part_features.gd` | an origin pick, the kept reference kinds read back, Move Body's rotation | O5b |
| `design_table/features/helix_tool.gd`, `gear_common.gd`, `mirror_tool.gd`, `split_tool.gd`, `spring_tool.gd` | none (`fixed_plane`, Helix `PlaneRef`) | - |
| `design_table/origin_axes.gd`, `table_editor.gd`, `sketch_math.gd`, `sketch_session.gd` | pickable origin items; a dimension to an axis Line | O5b |
| `origin_pick.gd` (new), `world_origin.gd` (new), `controller.gd`, `main.gd` | the ray test; the in-world Origin; the laser's pick order | O5b |
| `tree/occurrence_tree_model.gd`, `tree/occurrence_tree_view.gd` | Origin rows pickable under the mates tool and Measure; Mate to origin in the World bar | O5b |
| `mates_tool.gd`, `measure_tool.gd` | origin references in mates (and measure) | O5b |
| `main.gd` (`_SNAPSHOT_SCHEMA_VERSION := 1`, around 2677) | the new version | O1 |
| `native_compose.gd` (around 144), `project_save.gd` (around 133) | none (they copy `schema_version` from the file) | - |
| `tests/helpers/fake_cad.gd` | `world_axis_lines`; Revolve `axis`; visibility fields | O5a |

DIDSA-VR tests naming these: listed by `git grep -lwE` in that repo (the design-table feature tests, `tests/mate_health.gd`,
`tests/mate_highlight.gd`, `tests/design_table_mates.gd`, `tests/pattern_followers.gd`, the tree tests of section 10, `tests/e2e_gears.gd`).

## 12. The native format change and the files to regenerate

**O1 bumps `SCHEMA_VERSION` to 2** (4.4). The backend refuses any other version (`native_format.import_native`), so every native document
in both repos is regenerated **in O1**, by a script committed under `tools/origin_regen/` (so the second of O1 and P4-II, and O2, can rerun
it; **deleted in O5a's cleanup, 16 Dec**: a branch that still carries version 1 files recovers it with `git show b2a01e5:tools/origin_regen/regen.py`; not a loader path, the backend still refuses version 1): read each file, set `schema_version` 2, rewrite
the changed keys (a Revolve's / Revolve surface's `axis_ref` Line becomes `axis: {sketch_line_ref: ..., fixed_axis: null, edge_ref: null,
face_ref: null}`; a Part's `hidden_reference_planes` becomes `hidden_origin_items`; a pattern's `direction_*` / `axis` and the surface / move
references gain the `face_ref` / `fixed_axis` keys), import it into the new backend, export it, and commit the export. Check each still loads in
the backend tests and both clients' tests.

| Repo | Files |
|---|---|
| DIDSA-CAD | `backend/tests/data/` (`*.didsa`, `*.DIDSAprt`, `mitred_frame_member.didsa.json`; folders `broken_mate_deep/`, `bug_report_2026_12_03/`, `frame_ai_test/`, `table_top_frame/`: 26 files), `client/test/data/` (3), `client/test/fixtures/` (2), `docs/assembly-tree/test-documents/broken-mate-3-deep/` (8; made by `tools/test_documents/broken_mate_deep.py`, rerun it), `tools/ai_eval/fixtures/plt-platform-6m-25t/` (15 `.didsa`), `backend/tests/data/assembly_tree_rollup_vectors.json` (rerun `generate.py`) |
| DIDSA-VR | `assembly.didsa`, `demo/assemblies/` (`gear_train/` 1, `plate_and_peg/` 3, `table/` 5; shipped in the APK), `tests/data/` (4), `tests/fixtures/` (3) |
| Inline documents in code | DIDSA-CAD: the backend tests and tools that write `"schema_version": 1` (today `git grep -l schema_version -- backend client tools`, data files left out, lists 36 backend files (4 of them in `app/`), 20 client files and 3 tools); DIDSA-VR: `git grep -l schema_version -- tests tools` lists 20 `.gd` tests, `tests/e2e/session_common.py` and `tools/assembly_tree_render_check/assembly_tree_render_check.gd` (the last two copy the exported version). Use the constant where the code can see it; otherwise the literal 2 |

Tests that exist to load **old** files (`backend/tests/test_didsacad_backward_compat.py`, `client/test/data/*_legacy.didsa`,
`gear_train_demo_old_bevel_indices.didsa`, `test_part_visibility.py`'s old-bool case) keep only what still means something after
regeneration; delete what tested a fallback this scope removes, and say so in the PR.

**Deployment, said plainly:** after O1, files saved by an older client or server do not load, and the Pi server and both clients must be
updated together for files to open (the API itself stays additive). The owner's own files on devices and on the server need re-saving from a
pre-O1 build first, or are lost; the owner accepted that no compatibility is owed. **O2 does not bump:** `world_axis_lines` is a new key the
refresh fills in when missing, and O2 reruns the script so the committed files carry stable ids. O2's pass must run the refresh (import, list
the features of every part so each sketch is refreshed, export); a bare rewrite of the JSON would not place anything.

**Existing face sketches change shape in O2** (accepted with D4): geometry Coincident to the old origin, on a sketch whose frame does not sit at
the part origin, follows the origin Point to the projected part origin. For the committed files the O2 pass keeps their shapes: before the
refresh it replaces each constraint to the old origin with one to a new Fixed Point at the old `(0, 0)`. O2's PR lists the files where it did
this; the owner's own files get the new behaviour. **P4-II also regenerates the files**: the
second of O1 and P4-II to merge reruns its script on the other's outputs.

## 13. Sessions and dependencies

| Wave | Session | Repos | Starts when | Model, effort |
|---|---|---|---|---|
| 1 | **O1** Backend: the origin references, `AxisRef`, visibility, format v2, files | DIDSA-CAD (backend; the client's version literal and inline docs), DIDSA-VR (files, `main.gd` constant) | now; independent of P2-P5 and S (coordinate the files with P4-II) | Opus, high |
| 2 | **O2** Sketch: the projected origin and axis lines (backend + Flutter sketcher) | DIDSA-CAD, DIDSA-VR (env script, files) | O1 merged | Opus, high |
| 2 | **O3a** Flutter 3D origin, tree contract v7, pickers, Measure, triad | DIDSA-CAD | O1 merged; no tree chunk open | Opus, high |
| 2 | **O3b** AI plan: axes and the origin in plans | DIDSA-CAD | O1 merged | Sonnet, medium |
| 3 | **O4** Assemblies: origins in mates, Mate to origin | DIDSA-CAD | O3a merged | Opus, high |
| 4 | **O5a** VR: contract v7, sketch axis lines, the new wire; then the DIDSA-CAD transition cleanup | DIDSA-VR, DIDSA-CAD | O2 and O3a merged (O3b too, for the cleanup's grep) | Sonnet, high |
| 5 | **O5b** VR: the origin in 3D, picks, mates, Mate to origin (**done 16 Dec: DIDSA-VR #125, DIDSA-CAD #472, merged**) | DIDSA-VR | O4 and O5a merged | Sonnet, high |
| 6 | **O6** (recommended, not scheduled) the gaps found after O5b: section 14, "Gaps found after O5b"; brief in `origin-worker-briefs.md` | DIDSA-VR, DIDSA-CAD (one small backend change) | O5b merged; after the owner has tried O5b on the headset, so the reach and the drawing are tuned once | Sonnet, high |

Why: O1 is the foundation every other session's wire rests on. O2 and O3a touch different files (O2 `client/lib/sketch/` and the sketch
layer; O3a `viewport3d/`, the tree), both touch `document_api_client.dart` lightly: the second to merge rebases. O3b is small and could run any
time after O1. O4 needs O3a's pickers and drawing. VR goes last so it is written against the merged API once (O5a), and the transition fields
are removed only when no client uses them. **With the DOF plan:** O2 edits `solver.py` and `freedom.py` lightly (the pinned set); if S, P4-I or
P4-II is open at the same time the second to merge rebases and reruns `tests/test_sketch_freedom.py`.

Opus where the session designs against code the doc cannot settle line by line: O1 (a schema across 30 backend files, the format and the
files of two repos), O2 (the solver's pinned set, the refresh's re-solve, the calibration), O3a (a contract change plus 3D drawing and picking in
`part_screen.dart`), O4 (the assembly solver's answer to Mate to origin). Sonnet where the backend is settled and the client follows it: O3b, O5a,
O5b (high effort for their size and the second repo's PR).

## 14. Not in scope, and the gaps found after O5b

**The unbuilt items now live in `docs/roadmap.md`, section "Origin follow-ups"** (copied there when O7 closed, 16 Dec, DIDSA-CAD #474). This section keeps the list as it was written;
what O7 built is struck through, and nothing else here is maintained any more.

**Not in scope (all unbuilt, see the roadmap):**
- A **plane at an angle about an axis** (`PlaneType`): the obvious next use of `AxisRef`; new work, not a consumer.
- **Helix about an `AxisRef`**: it needs a start direction too; an origin plane already gives a helix about Z.
- `NORMAL_TO_EDGE_THROUGH_VERTEX` / `PARALLEL_TO_FACE_THROUGH_VERTEX` taking an `AxisRef` / `PointRef` (they take a Body edge and vertex).
- `ComponentPatternAxis` from an occurrence's axis.
- Picking an origin by hand in VR's sketch frame (the 3d note of the sketch-origin plan; VR still has no orientation step).
- Showing other parts' Origins in 3D outside a mate picker.

**Gaps found after O5b (16 Dec, written when O5b was merged; none blocks the origin work):**
- **Origin planes in VR's 3D.** (unbuilt: roadmap) The assembly's and a component's Origin planes are picked only from the tree's rows; nothing draws or hit-tests them in the world (the design table's `plane_markers.gd` does, for its own part). A mate to a plane is the most common Origin mate, so a laser pick would be the natural next step.
- **Mate to origin's reach.** (unbuilt: roadmap) Only the World tree's bar has it. Not in the tool wheel, not in the table's PARTS tab or a room's tree, refused for a nested component and a pattern copy.
- **The in-world Origin's visibility.** (unbuilt: roadmap) Drawn only while the Mates tool or Measure picks; it ignores the "Origin, axes" and "Ref. planes" switches; a pattern copy's own Origin has no 3D hover.
- ~~**`API_FEATURES` `origin.mates` is not read** by VR.~~ Built in O7: the World tree's bar hides Mate to origin when `/health` answers without `origin.mates`.
- ~~**A manual mate of a grounded component to the assembly's Origin** is stored but not solved.~~ Built in O7: VR's `create_mate` and Flutter's New Mate refuse it up front, in Mate to origin's words.
- **Measure to the assembly's own Origin** has no in-world dimension (no hit spot). (unbuilt: roadmap)
- **Verification, not code.** (open: roadmap) Nothing of O5b has been tried on a headset; no render test draws the Origin in 3D or the sketch's axis lines; live-session observers.
- ~~**Backend: clearing a Move Body's turn.**~~ Built in O7: `PATCH /move-body-features/{id}` reads an explicit `null` `rotation_axis` / `rotation_angle_degrees` as clear and an omitted one as keep (`model_fields_set`), with tests. Pattern's `axis` still reads `null` as keep (roadmap).
- ~~**Flutter parity to check.**~~ Checked in O7: Flutter's Move Body edit could not clear an axis (it omitted the key) and now sends `null` when the axis is deselected; its Circular Pattern edit reads back an edge, a face and a sketch-line axis (an Origin `fixed_axis` is carried and not highlighted: roadmap).

Also built in O7 and not in this list: `tools/origin_convert/convert.py` for the owner's version-1 files (section 12, `docs/backend-setup.md` "Upgrading to native format 2"), a rack-and-pinion mate whose rack runs along an axis, Flutter's lost-axis label, and the flaky `test_planetary_gear_jobs.py`.

- ~~**Found in O2's review, not O2's to fix (on `main` before O2):** a Point merge can absorb a Sketch Point that a Mate names
  (`MateEntityRef.point_ref.sketch_point_ref`): `graph.points_referenced_by_features` walks features only, so the merge route does not anchor it
  and the mate is left naming a Point that is gone. O2's `sketch_ids_referenced_by_features` walks mates for the axis Lines but passes
  `include_mates=False` for the Points to keep merge as it was. Fix: drop that argument, and a test (a mate on a sketch Point, merge it into
  another: refused). Fits O4 (mates).~~ Fixed in O4: `points_referenced_by_features` walks the mates too.
- ~~**Found in O3a's review, not O3a's to fix (on `main` before O3a):** Mirror's plane pick (`_setMirrorPlane`), Pattern's direction and axis,
  Move Body's rotation axis and Move Face's direction take a face or edge of another placed occurrence from 3D and send it as the live part's
  `face_ref` / `edge_ref` (the backend then answers `missing_reference`, or uses the wrong body when the ids match). Revolve refuses it since
  O3a (`entity.occurrenceId.isEmpty`). Fix: the same check in each tool's pick, with a test each. Fits O4 (it already works the D5 rule).~~
  Fixed in O4: one check (`_refusedOtherOccurrencePick`) in each of those picks, each with its own message; tested for Mirror's plane and Pattern's
  direction (the others share the check and are not tested one by one).

## 15. Pointers not checked

Checked against the code: every file, symbol and line-number area named above, except these, which the sessions must check:
- ~~Whether every route that changes a sketch's frame runs the refresh before answering (5.3).~~ Checked in O2: the sketch create and the
  `sketch-origin` / `sketch-alignment` PATCHes did; `PATCH /sketch/sketches/{id}/orientation` did not and now runs it
  (`refresh_sketch_after_frame_change`); a redefined plane refreshes at the next features listing, as external references do.
- ~~The sketch routes that edit a Line.~~ Checked in O2: every edit route in `app/sketch/router.py` goes through `_refuse_origin_geometry`
  (see O2's Progress row).
- ~~What the assembly solver answers to three coincident origin-plane mates (section 8).~~ Measured in O4: DOF 0, converged, no conflict
  (section 8).
- ~~DIDSA-VR `point_drag.gd` (not opened; its gating reads `free_point_ids` after P3, so pinned origin geometry should already be refused).~~ Checked after O5a: it refuses an axis Line (`is_axis_line`, about line 144) and treats the axis tips as pinned (about line 64); nothing to change.
- ~~Which Flutter code labels lost-reference paths (4.3).~~ Checked in O3a and finished in O7: `lostReferenceReason` in `feature_tree_helpers.dart`; a sketch that lost an axis Line now names the axis and the cause.
- ~~The exact Flutter routes the Revolve DTO uses.~~ Checked in O3a: `createRevolveFeature` / `updateRevolveFeature` and the Revolve Surface
  pair; the panel's debounced preview creates the feature and then PATCHes it (no separate preview route). VR's revolve tool beyond
  `part_features.gd`: not checked (O5a).

## Progress

| Session | Landed | Tests added | Ran | Not run / not verified |
|---|---|---|---|---|
| O1 (10 Dec; DIDSA-CAD PR #465, DIDSA-VR PR #121; branch `claude/charming-cori-qzk9ca`) | `AxisRef` (`fixed_axis` \| `edge_ref` \| `face_ref` \| `sketch_line_ref`) replaces `PatternDirectionRef` / `PatternAxisRef` in pattern directions and axis, Surface and Move Face `direction_ref`, Move Body `rotation_axis`, and Revolve / Revolve surface's Sketch-Line-only `axis_ref` (now `axis`); `PointRef.fixed_point: "origin"`; `MateEntityRef.axis_ref` (solved by `assembly_solver` as an axis); one resolver module `app/document/origin_refs.py` and one router validator each for axes (`_validate_axis_ref`) and points (`_validate_point_ref`); the graph's `_axis_dependency`; `Part.hidden_origin_items` (the visibility route takes `origin_item_ids` and still the plane fields; responses carry both); `API_FEATURES` `origin.references`. The HTTP API is additive: Revolve create / PATCH take `axis` or `axis_ref` (both or neither on create is 422, neither on PATCH keeps the axis), the response carries both. An axis outside the sketch plane is refused (`invalid_axis_ref`, `reason: axis_not_in_sketch_plane`, 1e-6 angular and 1e-6 mm), a Sketch Line from another Sketch included (4.3 says a Sketch Line always lies in the plane; one from another Sketch need not, found by the review). A file or plan naming an unknown `fixed_point` / `fixed_axis` is a format error, not a 500. Flutter's composer refuses a referenced file whose version differs from the root's. `SCHEMA_VERSION` 2; `tools/origin_regen/regen.py` rewrote 38 files here and 17 in DIDSA-VR (`--check` finds nothing left); `generate.py`, `broken_mate_deep.py` rerun; `generate.py` and `step_assembly.build_native_payload` read the backend's version; the Flutter composer carries the root file's version; DIDSA-VR `_SNAPSHOT_SCHEMA_VERSION` 2; inline documents in backend, client, project-store, tools and VR tests follow. | `backend/tests/test_origin_refs.py` (46: every consumer with each axis kind it takes, a Revolve about Z with no sketch line, the kept error types, `axis` / `axis_ref` / both / neither, PATCH keeps the axis, `axis_not_in_sketch_plane` on create and PATCH and for another Sketch's Line, an unknown `fixed_point` / `fixed_axis` in a file, the origin point in a three-point plane, a sketch origin and a mate, a concentric mate to Z, the visibility PATCH both ways, the native round trip of every changed field, a version-1 file refused, `_axis_dependency`); two plan-mate cases in `test_ai_plan_validate.py` (the origin point on `""` and on placed components, a bad `fixed_point` 422). Updated: `test_part_visibility.py` (the old-bool fallback tests deleted: the fallback is gone), `test_stage_k_pattern_circular.py` (a fixed Z axis instead of monkeypatching the removed `_axis_from_ref`), `test_surface.py`, `test_stage_f_graph.py`, `test_stage_native_format.py`, `test_surface_graph.py`, `test_ai_plan_validate.py`, `test_resolve_feature_produces.py`, and the tests that wrote version 1. | Backend `pytest -n 8 tests` on the review-fix code: **4222 passed, 1 skipped** (an earlier run beside `flutter test` had 4 timing failures in `test_planetary_gear_jobs.py`, which pass alone, 8 of 8). `project-store` tests: 226 passed. `flutter analyze`: no issues; `flutter test`: **5234 passed, 68 skipped**. DIDSA-VR `tests/ci.sh`: **7110 SMOKE lines, 0 failures**; `tests/ci_e2e.sh` against a local backend from this branch: 71 tests, **1114 SMOKE lines, 0 failures** (render tests not run). `regen.py --check` on both repos: nothing to rewrite. Reviews: `/code-review high` on each PR, fixes in one commit each, `/code-review medium` on those commits (DIDSA-VR's second review's fixes in one more commit; DIDSA-CAD's second review asked only for the 4.3 wording). | Nothing on a device or a headset. **Deployment:** files saved by an older client or server do not load after this; the Pi server and both clients must be updated together, and the owner's own files need rewriting with `regen.py` (or re-saving from a pre-O1 build) first. A stored Revolve about a Line of another Sketch that lies off the profile's plane is now skipped on rebuild like a lost axis (no committed file has one: 7 revolves checked). Found by the reviews and left for later sessions: Flutter's pattern DTOs do not carry `fixed_axis` / `face_ref` (O3); a rack-and-pinion mate's rack side takes only a `subshape_ref`, so a rack given `axis_ref` is refused (O4); other enum values in a native file (`entity_type`, `shape_type`) still answer 500, as before; DIDSA-VR's pattern, Move Face and mates tools do not understand the new kinds (O5, listed in its `docs/status.md`). The composer refuses a child file of another version outright (like a malformed child), including a stale cached copy. |
| O2 (11 Dec; DIDSA-CAD PR #466, DIDSA-VR PR #122; branch `claude/optimistic-bell-2rl49v`) | Every Part sketch's pinned origin Point sits at the part origin projected onto its plane (D4): `app/document/sketch_part_origin.py` `place_part_origin`, the first step of `refresh_external_references`, which now runs on every sketch (the `before` snapshot and part 5's re-solve are no longer gated on external references; `_sketch_reference_state` runs the step for a sketch with none). Every world axis parallel to the plane (D6, add at 1e-6, retire at 1e-4) is a locked construction Line from the origin Point to a pinned tip 10 mm along it: `Sketch.world_axis_lines`, `SketchResponse.world_axis_lines`, native key `world_axis_lines` (written when not empty, no version bump). An axis that stops being parallel: unused, its Line and tip are removed; used (a constraint on the tip, a mirror, a pattern direction, a reference dimension, a feature), it stays pinned and the feature reports `world_axis_lines.<axis>`, reason `axis_not_parallel`. 5.3: `origin_geometry_point_ids` / `is_origin_geometry` / `world_axis_of` replace `== origin_point_id` in the solver's fixed group and pinned set, `freedom.py`'s pinned set, `dof_is_lower_bound`, numbering (no number; the Line reads "X axis"), Point Merge, the delete guards, `projected_curves` pruning; the sketch routes refuse moving, deleting, trimming, splitting, offsetting, toggling or re-lengthening origin geometry with 422 `origin_geometry_locked` (the origin Point keeps its old 400s), and a constraint naming a tip, or an Equal Length / Midpoint on an axis Line; trim / extend / split treat an axis Line as infinite (`line_vs_segment(clip=False)`). Frame routes: the sketch create and the sketch-origin / sketch-alignment PATCHes answer after the refresh (as before); `PATCH /sketch/sketches/{id}/orientation` now runs it through `document.router.refresh_sketch_after_frame_change`; a redefined plane or an upstream change refreshes at the next features listing, as external references do. `_resolved_sketch_frame` became `_resolved_sketch_basis`, resolved once per response. `API_FEATURES` `origin.sketch_axes`. Flutter: `SketchDto.worldAxisLines`; the controller treats the tips as it treats the origin (drag locks, pins, undo, select all and box select, merge, delete cascade) and an axis Line as an infinite line for hover, picking and Point on Line snaps (no Midpoint, no Equal; Trim and Offset refuse it with a message); the canvas draws each axis Line dashed across the canvas in `triadColorX` / `Y` / `Z` (hover and selection colours when picked) and never draws a tip; the sketch screen's and part screen's 3D sketch geometry leave both out. Files: `tools/origin_regen/regen.py` gained the O2 pass (import into the stores, list every part's features, splice the refreshed sketches back into each file's own JSON; a sketch whose origin moves and has something tied to it would keep its shape with a Fixed Point at the old origin, section 12) and rewrote 31 files here and 15 in DIDSA-VR (`--check`: nothing left); 12 of the 130 sketches have their origin moved, none with anything tied to it, so no file needed its shape kept; `broken_mate_deep.py` rerun (16 files); `generate.py --check`: unchanged. **Reviews.** `/code-review high` on #466: 5 findings, all in the diff, fixed in `3949e98`: new geometry landing on a tip (offset, trim, extend, split) reused the tip, now it gets its own Point; an axis Line could be a pattern or mirror source, now refused (422), and a source an older file holds counts as use; a mate whose axis is a Sketch Line did not keep that axis Line (`sketch_ids_referenced_by_features` now walks `part.mates`, Points still features only); a kept lost axis Line turned when the origin moved, now its tip moves with the origin; Flutter gave a user Line drawn on an axis to the axis on a tie, now the axis wins only when closer. `/code-review medium` on `3949e98`: 4 findings, 3 fixed in `7785a6f` (an older file's axis-sourced instance stays editable; 404 before 422 on the update routes; a pick margin for the tie), 1 on `main` before O2 (a Point merge can absorb a Sketch Point a Mate names) handed to O4 in section 14. DIDSA-VR #122 `/code-review high`: 6 findings, docs and `.gitignore`, fixed in `e9d8d23` (the merge order with #466 stated, the two shipped sketches whose origin moved to `(30, 0)` named, the `(0, 0)` cross handed to O5a, split and re-length in the refused list, the status header and open items, `__pycache__/` ignored); `/code-review medium` on it: none. **Owner, 15 Dec:** no interim VR change; VR's e2e stays red until O5a, which gets O2's findings in 5.4 ("Handed over by O2 to O5a") and its brief. | `backend/tests/test_sketch_part_origin.py` (25: XY, XZ, YZ, an offset plane, a box's top face, a plane tilted about X (one line) and to every axis (none), a face sketch with its frame at a corner, a Line Coincident to the origin staying on the part origin through Pick origin, flip and turns while free geometry keeps its local coordinates, the axis directions through flips and turns, the orientation route itself, Point on Line beyond the tip, Collinear, a mirror about the Y axis, Equal / Midpoint / a tip refused, two origin items refused as redundant (P4-I), delete / move / construction / trim / split of origin geometry refused, trim and extend to the X axis beyond its tip both ways, split at it, numbering / merge / prune, a redefined plane losing an unused (removed) and a used (lost) axis, the native round trip, `/health`, placing twice changes nothing); `client/test/sketch_world_axes_canvas_test.dart` (2: the axis lines painted dashed in the axis colours past both canvas edges, no marker on a tip); `sketch_controller_test.dart` group "world axis lines" (7, a fake backend returning `world_axis_lines`). Updated for the two new lines and tips: `test_reference_helpers.py`, `test_reference_convert_edge_robustness.py`, `test_reference_reattach_features.py`, `test_reference_dimensions.py`, `test_stage_b4_earlier_feature_editing.py`, `test_loft_feature.py`, `test_convert_sketch_entities.py` (helpers `user_lines` / `user_points`). `test_sketch_freedom.py`: one line changed (the slot's free-point count subtracts the origin geometry; DOF and calibration unchanged), green. After the reviews: `test_sketch_part_origin.py` +5 (30: an offset and an extend landing on a tip get their own Point; an axis Line refused as a pattern or mirror source; an older file's axis-sourced instance still editable, 404 first; a used lost axis keeps its direction and length; a mate's axis keeps its Line), `sketch_controller_test.dart` +1 (8: a user Line on the X axis wins the pick, past its ends the axis is hit). Each fails without its fix. | Backend `pytest -n 8 tests`: **4242 passed, 1 skipped, 5 failed**: four `test_planetary_gear_jobs.py` timing failures (the run shared the machine with DIDSA-VR's suite, as O1 saw; 8 of 8 pass alone) and `test_sketch_freedom.py::test_slot_report_has_three_dof_length_angle_radius`, whose point count assumed the slot file had no tips: that one line now subtracts the origin geometry (DOF 3 exact and the calibration unchanged; the file 37 of 37 pass), fixed after the run. `flutter analyze`: no issues; `flutter test`: **5243 passed, 68 skipped** (27 of them the viewport tests that skip with no GPU backend in this sandbox, the rest gated on live servers or manifests). DIDSA-VR `tests/ci.sh` on the regenerated files: **7110 SMOKE lines, 0 failures**. DIDSA-VR `tests/ci_e2e.sh` against a local backend from this branch (advertising `origin.sketch_axes`), the throwaway store and hub: 71 tests, **1087 SMOKE lines, 44 failures in 11 sketch tests** (`e2e_references`, `_more`, `_face`, `_lost`, `e2e_sketch_select`, `_infer`, `_merge`, `_methods`, `e2e_loft_sweep`, `e2e_loft_guides_helix`, `e2e_visibility`), all green against O1's backend: VR holds the axis lines and tips as ordinary geometry until O5a, so tests that count or index a sketch's lines, or pull its first line, read an axis line. `regen.py --check` on both repos and `broken_mate_deep.py --check`: nothing left; `generate.py --check`: up to date. Render tests not run. **After the reviews (15 Dec, on `7785a6f`):** backend `pytest -n 4`: **4252 passed, 1 skipped, 0 failed** (on `3949e98`: 4251 passed, 1 skipped); `flutter analyze`: no issues; `flutter test`: **5244 passed, 68 skipped** (the same 27 no-GPU viewport skips). DIDSA-VR e2e not rerun: the fixes change what the backend refuses and how Flutter picks, not anything VR's tests reach. **CI and merge (15 Dec):** VR's e2e workflow on #122's branch against O2's branch: 1115 SMOKE lines, 30 false in 12 tests (the eleven plus `e2e_build_tree`, order-dependent; see 5.4). DIDSA-VR #121 (O1) merged first, after its e2e was re-run against DIDSA-CAD `main` with O1 (1118 lines, 0 false); then this PR, then #122. | Nothing on a device: how the dashed axis lines read on a phone or desktop canvas, their width and colour against the grid, and the hover reach along them were not looked at. DIDSA-VR still draws the axis lines as short construction lines with a pinned end and offers the tips (O5a). Not refused by the backend: a new entity built on a tip (clients never offer one). The scope's "Symmetric about a line" has no constraint type in the backend; a mirror about an axis Line is tested instead. |
| O3a (15 Dec; DIDSA-CAD PR #467; branch `claude/charming-planck-dde5bt`) | **Tree contract version 7** (`docs/assembly-tree/spec.md` sections 7, 8, 9, 11, 12, 13): the Origin folder holds the origin point (`origin_point`, `K#point:origin`, "Origin point"), the three axes (`origin_axis`, `K#axis:x` / `y` / `z`, "X axis" ...) and the three planes, count 7; the input `origin_items_hidden`; section 13 states D5 (a feature picker locks another part's Origin rows, a mate picker or Measure may pick any part's). `reference.py`, `generate.py` (`VERSION = 7`, 7 new cases, 191 in all, `--changed` lists 36), `test_reference.py` (`VersionSeven`), `vectors.json` regenerated; the roll-up vectors unchanged. **Measure** (`measure.py`, `schemas.py`, `router.py`): `MeasureEntityRef.origin_item` (`origin`, `x` / `y` / `z`, `XY` / `XZ` / `YZ`) in place of `subshape_ref`, measured analytically (an axis is an infinite line, a plane infinite: point-line, point-plane, line-line with `angle_degrees`, line-plane, plane-plane), through the occurrence's placement when one is named; 422 `invalid_measure_selection` reason `subshape_ref_or_origin_item` unless exactly one is given; `API_FEATURES` `origin.measure`. **Flutter** adopts v7 in the same PR: `AssemblyRowKind.originPoint` / `originAxis`, `AssemblyLivePart.hiddenOriginItems`, `AssemblyPicker.originKinds` / `takesOtherPartsOrigin` and the D5 lock (reason "A feature can only use its own part's Origin"). 3D (`origin_items.dart`): the point and the three axes drawn at world zero as a screen overlay (axes 56 px in the triad colours, labelled; the point a 4 px dot), hidden per item (`Part.hidden_origin_items`, `origin_item_ids` in the visibility PATCH; the Origin chip and View's Show / Hide Origin act on all seven; the first body still auto-hides only the planes), not drawn or picked while sketching; selectable as `SelectionEntityKind.originPoint` / `originAxis` (filter flags on in `defaults`, off in a tool's own filter unless it names them; a body's vertex or edge wins a tie). Feature pickers per section 7: Revolve and Revolve surface (send `axis`), Surface's direction, Move Body's rotation axis, Move Face's direction, Pattern's direction and axis (`fixed_axis`), the three-point plane (`fixed_point: origin`); the tree is a picker of the live part's axes while one of those is open. `AxisRefDto` replaces `PatternDirectionRefDto` / `PatternAxisRefDto`; Revolve's `axis_ref` became `axis` (reading `axis_ref` still works). Triad (D3): `anchorTriadAtOrigin` deleted, the triad stays in its corner and is not painted while a tool panel is open. Measure: the point, axes and planes from 3D or any part's Origin rows send `origin_item`; the panel shows the backend's angle. Mate pickers are O4's. **Reviews.** `/code-review high` on #467: 9 findings, all in files of the diff. 7 fixed in `7b4c65c`: Measure read a picked edge or face as its infinite line or plane against an Origin axis or plane (a raised edge measured 0 from XY), now the picked side stays finite (`BRepExtrema` against the stand-in) and only the angle and axis / plane distances come from the infinite readings; a circle edge against an Origin axis now measures from its centre; `face-owner-features` and `component-pattern-direction` (they share Measure's ref schema) gave 500 for an Origin item, now 422 (`subshape_ref_required`; an Origin axis gives its direction); the overlay was drawn at world zero under Make Focus, now at the focused part's origin, its axes turned with it; its axes followed the triad's orientation-only projection, now each one's projected direction (perspective); a body edge on an Origin axis won or lost the pick by float noise; another part's Origin item picked from its tree row lit the drawn one; Revolve took another placed occurrence's edge as its axis, now refused. 1 not reachable: the root's Origin row while another part has the focus (spec section 7: the root lists its Origin folder only while live), so no change. `/code-review medium` on `7b4c65c`: 6 findings, 4 fixed in `626b3a8` (a circle edge lost its axis readings; the tie margin grew with the ray's length, now the scene hit wins only when it lies on the Origin item within the pick distance at that depth; the default planes were still drawn and hit at world zero under Make Focus while Measure sent them in the focused part's frame, now they follow the focus transform as created planes already did; Revolve now says why it refuses another occurrence's edge; a comment corrected), 1 pre-existing and not fixed here: Mirror's plane, Pattern's direction, Move Body's and Move Face's 3D picks still take another placed occurrence's face or edge, as on `main` before O3a. | `backend/tests/test_measure_origin.py` (11: one item's own geometry; an occurrence's Origin placed by its transform, and a turned occurrence's axes turned; axis to axis (distance, angle); point to axis and to plane; axis to plane and plane to plane; the origin point against a face; a plane against a planar face and an axis against a cylinder; a vertex against an axis and a body against a plane; exactly one of `subshape_ref` and `origin_item` (422); `/health` advertises `origin.measure`); `test_origin_refs.py`'s assembly helper takes a turn; `test_reference.py` `VersionSeven`; `client/test/origin_items_test.dart` (the screen geometry, hit test, ray distance); `assembly_tree_model_test.dart` (v7 rows, hidden items, the D5 lock); `document_api_client_test.dart` group "Origin O3a" (4: Revolve's `axis` on the wire, the `axis_ref` fallback, PointRef / MeasureEntityRef / angle, `hidden_origin_items` and `origin_item_ids`); `selection_filter_test.dart` (+1); `part_screen_test.dart` group "Origin O3a" (a Revolve about Z picked in 3D and from the tree sends `axis {fixed_axis: z}`, a three-point plane through the origin, hiding the Y axis from its row, Show / Hide Origin, Measure point-to-plane and axis-to-axis with the backend's numbers, a plane-creation pick ignored by Measure) and an E1 test (Revolve's axis picker locks another part's Origin rows, the live part's axes pickable); the triad test now checks no triad under a tool panel. Existing tests updated for seven Origin rows and `origin_item_ids`. After the reviews: `test_measure_origin.py` +3 (14: a raised edge and a face stay finite against XY; a circle edge measures from its centre against an axis and keeps its axis readings when coaxial; the routes sharing the ref shape answer 422, an Origin axis gives its direction), its face / cylinder test now checks the finite distances; `origin_items_test.dart` +4 (11: the drawn axes line up with model edges in perspective; under Make Focus the overlay sits at the focused part's origin; the tie rule; another part's items not highlighted); `part_screen_test.dart` +1 (Revolve refuses another occurrence's edge, with its note, and takes the part's own). The three Measure tests were run on the code before `7b4c65c` and fail there. | Reference tests: **92 passed**; `generate.py --check`: up to date (191 cases, 7 roll-up cases). Backend `pytest -n 8 tests`: **4263 passed, 1 skipped**. `flutter analyze`: no issues; `flutter test`: **5265 passed, 68 skipped, 2 failed** (`selection_filter_test`'s literal of `defaults` and a phone tree test whose rows the taller Origin folder pushed off screen, both fixed before the commit; rerun on `e53407c`: **5268 passed, 68 skipped**); the skips are the 27 viewport tests that skip with no GPU backend in this sandbox and the tests gated on live servers or manifests. **After the reviews (on `626b3a8`):** reference tests 92 passed, `generate.py --check` up to date; backend `pytest -n 8 tests`: **4265 passed, 1 skipped, 1 failed** (`test_planetary_gear_jobs.py`, a timing test; the file passes 8 of 8 alone, as O1 and O2 saw); `flutter analyze`: no issues; `flutter test`: **5273 passed, 68 skipped** (the same 27 no-GPU skips). **Merged 15 Dec** into `main` (#467), with the handover to O4, O5a and O5b at the end of section 7 and the review's pre-existing finding in section 14. VR is unchanged: it reads tree v6 until O5a, and nothing it sends changed meaning. | Nothing is drawn here: the viewport tests skip without a GPU, so the Origin overlay's look (size, colours, labels against a model, hover and selection colours) and picking it with a real pointer were not seen; the tests drive the pick callbacks. Since the second review the default planes are drawn, highlighted and hit in the focused part's frame under Make Focus: not seen, and no test reaches that viewport path. Nothing on a device. Not built: Measure of another part's Origin from 3D (only its tree rows; the overlay is the focused part's); DIDSA-VR (O5). Surface's 3D pick of an axis needs selection mode or the tree. |
| O3b (15 Dec; DIDSA-CAD PR #468; branch `claude/epic-ride-gzauj1`) | **One `AxisStep`** (`fixed_axis` \| `sketch_line_ref`, exactly one) for Revolve's `axis` (replaces `RevolveStep.axis_ref`; the old string is refused, a `model_validator` on `RevolveStep` and a `FormatException` in Flutter, no alias, plan version stays 1; other stray keys are ignored, as on every other step kind), Pattern's `direction_1` / `direction_2` / `axis` (replaces `PatternDirectionStep` and `PatternAxisStep`: a circular pattern about Z works) and Move Body's `rotation_axis`; one helper `_axis_ref` in `ai_plan.py`, `_axisRef` in the translator. A revolve about an axis off the sketch plane is refused by the dry run (`invalid_axis_ref`, `axis_not_in_sketch_plane`). `MateEntityRefStep.point_ref` may be `{fixed_point: "origin"}` and gains `axis_ref` (`MateAxisStep`, `fixed_axis` only; exactly-one check now over five refs plus `face_selector`); a `create_plane` `three_points` entry may be `{"fixed_point": "origin"}`. Flutter: `AiAxisStep`, `AiMateAxisStep`, `AiCreatePlanePoint`, `AiPointRef.fixedPoint`, `MateEntityRefDto.axisRef` (added here: O3a had not), the summary names Origin axes and origin points, `ai_plan_features.dart` asks for `origin.references` (a mate's origin point or axis, a fixed revolve / circular-pattern / move_body axis, an origin plane point). **Prompt** (no origin mates or origin plane points taught): the axis lines were replaced, not added to; characters before -> after: fresh 61242 -> 61231, multi-body 62662 -> 62651, assembly in-app 65155 -> 65144, assembly external 67772 -> 67761. Docs `ai-modelling/03, 04, 07, 09, 12`. | `test_ai_plan_validate.py` (+14: each new shape, both exactly-one refusals for revolve, pattern and move_body, the old `axis_ref` alone and next to `axis` refused (422), a revolve about Z of an XY sketch refused, a non-line `sketch_line_ref` refused, a circular pattern about Z, a Move Body fixed axis, the origin in a three-point plane, a mate `axis_ref`, a mate side with two refs, a non-fixed mate axis 422), `test_validation_uses_body_cache.py` (new revolve shape); Flutter `ai_plan_translator_test.dart` (+7: a revolve about Z, about a sketch line, a circular pattern about Z, a move_body fixed axis, a plane through the origin, a component's origin mated to the assembly's, a concentric mate of two Z axes), `ai_plan_test.dart` (+4), `ai_plan_features_test.dart`, `ai_plan_summary_test.dart`, `ai_scoping_prompt_test.dart` (shape, no origin mates taught, length guard). | Backend `pytest -n 8 tests`: 4280 passed, 1 skipped. `flutter analyze`: no issues. `flutter test`: 5290 passed, 68 skipped. | No live model was run, so whether a model picks `fixed_axis` correctly from the new prompt text is unverified. Nothing was run on a device. Review fixes (`/code-review high` on PR #468): the mate dry run now runs `_validate_point_ref`; opening a saved plan the parser refuses shows a message; the revolve prompt says a fixed axis suits an unoffset XY / XZ / YZ sketch only. `/code-review medium` on the fix commit: the saved-plan message no longer shows the raw exception; kept as is: stray keys on a revolve step are ignored like every step kind (only `axis_ref` is refused), and the prompt wording stays terse because a longer line would pass the old prompt length. Not done: teaching the origin in create_plane or mates in any prompt (by design). The backend gate is only called for mates plans (`_executeMatesPlan`), so a revolve or pattern in a part plan against an older backend is not gated. |
| O4 (15 Dec; DIDSA-CAD PR #469; branch `claude/trusting-keller-3jmqq1`) | **Measured first** (section 8): three COINCIDENT aligned origin-plane mates from six starting poses, solved one at a time (`solve=group`) and in one solve, and the fallback form: every one converged, `fully_constrained` DOF 0, the mates `ok`, no tolerance note, the placement the identity; the recommended form is built. **Backend:** `POST /document/parts/{part_id}/occurrences/{occurrence_id}/mate-to-origin` (the three mates to the root's planes solved together, stored only when converged: 422 `mate_solve_did_not_converge` otherwise, 422 `occurrence_is_fixed` on a grounded component; D1: nothing is mated automatically), `API_FEATURES` `origin.mates`; `mate_suggest` `AXIS` (with a round face, circle or axis: CONCENTRIC); section 14's merge bug fixed (`points_referenced_by_features` walks the mates). **Flutter:** New Mate takes Origin items (D5): the tree picker sets `takesOtherPartsOrigin` (point, axes, planes; a Width / Symmetric mate planes only), in the Assembly lens too (no picker was set there before); in 3D the Origin (point and axes) of the component in hand (the placed component under the pointer, else the latest pick's) is drawn at its placement and picked with its occurrence id (`PartViewport.inHandOriginEnabled`, `origin_items.dart` `inHandOriginPath` / `nextInHandOriginPath` / `hitTestInHandOrigin`); picks are sent as `point_ref {fixed_point}`, `axis_ref {fixed_axis}`, `plane_ref {fixed_plane}`; the panel titles them. Width and Symmetric take Origin planes (`fixed_plane` in the mid-plane, `plane_ref` as the mirror). Mate to origin in the component menu (disabled with a reason when grounded, nested or a pattern copy; left out without `origin.mates`); `DocumentApiClient` now fills `ApiException.detailType` so the refusals read as words. Section 14's O3a bug fixed: Mirror's plane, Pattern's direction and axis, Move Body's axis and Move Face's direction refuse another occurrence's face or edge (`_refusedOtherOccurrencePick`). **Reviews.** `/code-review high` on #469: 6 findings, all in files of the diff, all fixed in one commit: a created Plane in front of a face took its pick in New Mate (new filter flag `createPlane`, off for New Mate); a Width or Symmetric mate still drew and hit the Origin point and axes over faces (its own filter, no in-hand Origin); Mate to origin run twice stored six mates (now it makes only the missing ones and answers 422 `already_mated_to_origin` when it has all three); Width's "not parallel" check never fired, pre-existing (Measure leaves `faces_parallel` out, never false: anything but true is now refused); two comment nits (a doc comment that had slid onto the wrong method; a comment that said the root's Origin rows are pickable in the Assembly lens), in `1b02b5a`. `/code-review medium` on `1b02b5a`: 5 findings, 4 fixed in the next commit (a suppressed origin mate, or one not aligned, no longer counts as made: a Closest coincident plane pair solves face to face, so Mate to origin beside one is refused by the solve, storing nothing; the Width filter takes no vertex or edge either, pre-existing; the `plane` filter's doc names `createPlane`; checked: `flutter analyze` clean, the "Origin O4" and Width widget tests, `selection_filter_test`, `width_mate_test`, and 505 backend tests (the origin files and every mate test file) pass); not done: greying out Mate to origin in the menu when the three mates exist (the backend's refusal says so in words). | `backend/tests/test_origin_mates.py` (19: origin-to-origin coincident; an origin point on another's plane; an origin Z `axis_ref` concentric with a hole's face; a Width side on the root's YZ; the AXIS suggestions; Mate to origin from three poses (DOF 0, ok, identity), through a whole-document export / import, refused grounded, refused against conflicting mates, 404; `/health`; the merge fix, which fails without it). `part_screen_test.dart` group "Origin O4" (8: another part's Origin rows pickable in New Mate and the picks' wire shape; the in-hand Origin axis picked in 3D sends its occurrence id; Width locks point and axis rows; Measure takes another part's Origin row; Extrude's sketch picker locks them; Mate to origin makes the mates; disabled when grounded; a refusal says why), a Mirror plane refusal (fails without the fix), the Pattern edit test checks a foreign direction is refused; `origin_items_test.dart` (+4), `width_mate_test.dart` (+4), `component_context_menu_test.dart` (+2), `document_api_client_test.dart` (+2); after the reviews `test_origin_mates.py` +2 (21: Mate to origin twice refused, a partial set completed; a suppressed set does not count, a hand-made anti-aligned one is refused by the solve) and the "Origin O4" group +3 (12: the mate and Width filters, a Width pair not called parallel refused with an Origin plane measured as one, the second Mate to origin's message); on the fix: `flutter test` **5314 passed, 68 skipped**, `flutter analyze` no issues, the four origin backend files 128 passed. Tests that tap a menu's last rows now scroll them into view (the component menu grew). | Backend `pytest -n 4 tests`: **4301 passed, 1 skipped**. `flutter analyze`: no issues. `flutter test`: **5308 passed, 68 skipped, 3 failed** (menu rows below the 600-px test window, fixed in `c428059`; `part_screen_test.dart` rerun on it: **592 passed**); the skips as before (27 viewport tests without a GPU, the rest gated on live servers or manifests). | Nothing on a device; the viewport tests skip without a GPU, so the in-hand Origin's look and which component is in hand under a real pointer were not seen (the tests drive the callbacks). Not built: the root's own Origin rows in the Assembly lens (the spec lists the live part's rows in the Part lens only: the assembly origin is picked in 3D there, or from the Part lens's tree); other parts' Origin planes in 3D (picked from their rows); VR (O5b). Of section 14's refusals only Mirror and Pattern's direction are tested one by one. |
| O5a (16 Dec; DIDSA-VR PR #123 and DIDSA-CAD PR #470 (the cleanup), both on branch `claude/vibrant-curie-34zhlh`, merged VR first) | **DIDSA-VR:** tree contract v7 (`tests/fixtures/assembly_tree_vectors.json` = this repo's `vectors.json` v7, 191 cases; the Origin folder's seven items, `origin_items_hidden` filled from VR's "Origin, axes" and "Ref. planes" switches; the PARTS tab's eyes toggle them); the sketch keeps the axis Lines and tips apart (`axis_lines`, `axis_tips`, not in `lines` / `points`), draws the Lines across the sheet window in the axis colours, the (0, 0) cross a grey frame mark, snaps onto the Lines along their whole length and never to a tip, picks an axis Line after everything else (a user Line on it wins a tie, `1e-9`), refuses a drag, delete, Fix, Construction, Equal length, Midpoint, Horizontal and Vertical on one before sending; Revolve sends `axis` (`sketch_line_ref`); `fake_cad.gd` returns the new fields and 422 `origin_geometry_locked`. **Here (the cleanup):** Revolve's and Revolve surface's `axis_ref` (`axis` is now required on create and preview; a body that still gives `axis_ref`, `reference_planes` or `reference_plane_ids` a value is a 422 naming the replacement, not a 200 that ignores it; an empty one is tolerated), `hidden_reference_planes`, `reference_planes_hidden`, `reference_planes` and `reference_plane_ids` removed from the schemas, the routes and `Part`; Flutter stopped reading and writing them (`setVisibility`'s two parameters, `hiddenReferencePlanesFromJson`, a Revolve's `axis_ref`); `tools/origin_regen/` deleted. **Not removed, by design:** Helix's `CurveFeature.axis_ref` (a `PlaneRef`), `MateEntityRef.axis_ref` and the AI plan's step fields. | DIDSA-VR: `sketch_world_axes` (39 lines: axis Lines read, kept apart, picked / snapped, tips never, drags refused, menu, view colours and clip), `e2e_sketch_axes`; `occurrence_tree_model` on v7 and `tree_c8`, `tree_e4`, `tree_x11`, `design_table_build_tree`, `design_table_visibility_tree` for the seven items; the four Revolve tests for `axis`. DIDSA-CAD: `test_part_visibility` and `test_origin_refs` (the old fields are not read and not answered; an old-only Revolve body is 422), the Revolve tests' bodies, `document_api_client_test`, `part_screen_test`'s fake | DIDSA-VR `ci.sh` **7167 SMOKE lines, 0 failures**; `ci_render.sh` **134, 0 failures**; `ci_e2e.sh` against a local backend from DIDSA-CAD `main` `b2a01e5`: **74 tests, 1126 SMOKE lines, 0 failures** (the 12 tests O2 left red are green, their checks unchanged; the throwaway store and hub need the backend's python); the Revolve, visibility, sketch-frame and new axes e2e tests re-run against a backend **with this cleanup**: 0 false. DIDSA-CAD: backend suite **4304 passed, 1 skipped, 0 failed**, `flutter analyze` no issues, `flutter test` **5313 passed, 68 skipped, 0 failed**. | Anything on a headset (how the dashed axis lines look and read, the laser on them, the colours, the tree rows); a dimension to an axis Line (VR offers no ghost for one), the Z axis in a sketch (none is listed), picks of the origin in VR's 3D, mates and measure to it and Mate to origin (O5b); VR's own CI run on this branch. **Merge order:** the VR PR first (it sends `axis`), then this cleanup; a backend with the cleanup 422s a Revolve that sends only `axis_ref`, and the Pi 5 server needs the cleanup and VR's PR at the same time as the Flutter build. |
| O5b (16 Dec; DIDSA-VR PR #125 and DIDSA-CAD PR #472 (this row, the gaps and the O6 brief), both on branch `claude/loving-einstein-1e5h0x`, merged VR first) | **DIDSA-VR:** the origin point and axes are pickable, hit-tested by hand (`origin_pick.gd` pure maths; the point first, else the axis passed nearest; reach 0.02 m, the point twice that; `design_table/origin_axes.gd` on the design table, `world_origin.gd` in the world). On the design table a pick feeds Revolve's axis (`axis {fixed_axis}`, refused before sending when the axis is not in the sketch's plane, 1e-6), Pattern's direction and circular axis, Move Face ("Pick axis") and Move Body (which gained a rotation: `rotation_axis` + `rotation_angle_degrees`, X / Y / Z, Pick axis, an angle; Pick axis pressed again calls it off). In the world, while the Mates tool or Measure is on, the assembly's Origin and the Origin of the component under the laser are drawn and hit-tested in that occurrence's frame. `mates_tool.gd` builds `point_ref {fixed_point}`, `axis_ref {fixed_axis}`, `plane_ref {fixed_plane}` on any occurrence and on the root (`occurrence_id ""`); the root is never the part that moves; gear, rack, screw and limit mates take none, Width / Symmetric Origin planes only; **the World tree's Origin rows are pickable only while the Mates tool or Measure (not a local-only one) picks (D5)**, with the row's own occurrence id; `measure_tool.gd` sends `origin_item`. **Mate to origin** is a button in the **World tree's bar only** (the PARTS tab's and a room's bars have no room for another label: the bar-width render tests caught it), in O4's form (`POST .../mate-to-origin`, DOF 0), refused client-side for the assembly, a grounded component (D1, "Float it first"), a nested one, a pattern copy and while Relax all mates is on; `already_mated_to_origin`, `occurrence_is_fixed`, `mate_solve_did_not_converge` said in words. **Also here:** a Point or Line to an axis Line in the sketch takes a perpendicular Distance (point) or an Angle (non-parallel line) against the infinite line, never the tip (nothing for a parallel Line, two axis Lines, the origin Point; Equal length and Midpoint stay refused); features made elsewhere read back (Circular Pattern about a fixed axis opens with it; edge / face axes, a rectangular edge / face direction, Move Face's edge / face-axis / sketch-line direction and Move Body's other rotation axes are kept and sent back unchanged, null kinds in the backend's answer stripped, Build rows say "along an edge" / "about the X axis"); a stored `axis_ref` / `point_ref` mate is lit in 3D, a `fixed_plane` and a sketch-line axis are listed as skipped. | DIDSA-VR: `origin_picks`, `origin_tree_picks`, `design_table_origin_feeds`, `sketch_axis_dimensions` (headless); `e2e_origin_mate` (live backend: Mate to origin makes three mates, `fully_constrained`, DOF 0, the node at the origin; the second call and a grounded component are refused; a plane-to-plane Origin mate from picks is listed with `fixed_plane` XY and the root `""`), in `tests/e2e_ci_list.txt`; `e2e_sketch_axes` gained a Distance 25 and an Angle 40 to an axis Line, taken by the real backend; `occurrence_tree_model`, `design_table_modify`, `design_table_small_options`, `assembly_tree_races` follow the new actions and options. | DIDSA-VR `ci.sh` **7280 SMOKE lines, 0 failures, 0 warnings**; `ci_render.sh` **134, 0 failures**; `ci_e2e.sh` against a local backend from DIDSA-CAD `main` `bb369c1`: **73 tests, 1146 SMOKE lines, 0 failures**. Checked against the real backend by hand: `PATCH /move-body-features` reads a `null` `rotation_axis` / `rotation_angle_degrees` as keep (a 90 degree turn stayed), so VR's "No turn" on an edit sends `rotation_angle_degrees: 0.0` (the axis stays, inert). | **Gaps found afterwards are in section 14 ("Gaps found after O5b") and the O6 brief.** Anything on a headset: how the laser finds a thin axis line (0.02 m reach is a guess), the point's double reach, whether a component's Origin flickers as the laser moves between parts, the assembly's Origin at the world's centre being in the way, how a tree row press feels while the Mates tool is on, the look of the lit axes and the swollen point. **Not built:** Origin planes drawn in 3D (they are picked from the tree rows); Mate to origin in the tool wheel and in the PARTS / room bars; other parts' Origins drawn while no picking tool is on; a pattern copy's own Origin as a 3D pick (its tree row works); `API_FEATURES` `origin.mates` is not read (an older backend answers 404); the Z axis in a sketch (by design). VR's own CI run on the PR (green: headless, render and e2e jobs). |
| O7 (16 Dec; DIDSA-CAD #474 and DIDSA-VR #126, both on branch `claude/zen-gauss-hi3ra4`, merged 16 Dec, DIDSA-CAD first) | **DIDSA-CAD backend:** `tools/origin_convert/convert.py`, a one-off converter for the owner's own version-1 files (`regen.py` from `b2a01e5`, kept as a tool and not a loader path: takes files or folders of `*.didsa` / `*.DIDSAprt` / `*.didsa.json`, writes to `--out` keeping the relative layout, or `--in-place` with a `.v1` copy beside each file, never overwrites; the key rewrite then O2's sketch pass with keep-the-shape (`--kept` lists the sketches where it was used); a v2 file gets only the sketch pass and only if it lacks `world_axis_lines`; reports each file converted / unchanged / failed with the reason) and `docs/backend-setup.md` "Upgrading to native format 2 (origin, Dec 2026)". A rack-and-pinion mate's rack side may be an axis (`axis_ref`; `coupler.py` `_is_rack_line`; the only two readers of the rack's line kind were `prepare_coupler` and `mate_status`, the rows read the direction from the resolved geometry, so nothing else changed). `PATCH /move-body-features/{id}` reads an explicit `null` `rotation_axis` / `rotation_angle_degrees` as clear and an omitted one as keep (`model_fields_set`); Pattern's `axis` still reads null as keep (roadmap). The backend CI image holds `backend/` only, so `.github/workflows/backend-verify.yml` mounts `tools/origin_convert` at `/tools/origin_convert` for `tests/test_origin_convert.py` (found when the PR's first CI run failed on the missing file; not tried locally, Docker is not available here). `test_planetary_gear_jobs.py` made to wait on state: its cancel test took the first sight of the pool's workers (`ProcessPoolExecutor._processes` fills as the spawn loop runs; a probe under CPU load saw 1, 2 and 3 workers where the test needs two) and read the killed workers' state at the instant the status changed (a killed worker not yet joined is a zombie); it now waits, with generous bounds, for a pool of two and for the workers to be gone; no assertion loosened, nothing skipped or marked. **Flutter:** `lostReferenceReason` names the axis and the cause for a sketch that lost an axis Line ("X axis no longer in the sketch plane: remove what uses it"); Move Body's edit sends `rotation_axis: null` when the axis was deselected (`updateMoveBodyFeature(clearRotationAxis:)`); New Mate refuses a grounded component against the part's own Origin before sending (`mate_to_own_origin.dart`). Circular Pattern's edit was read: it reads back an edge, a face and a sketch-line axis. **DIDSA-VR:** the World tree's bar hides Mate to origin when `/health` answers without `origin.mates`; `create_mate` refuses a grounded component against the assembly's own Origin, in Mate to origin's words. **Docs:** `docs/roadmap.md` "Origin follow-ups"; section 14 points there with the built items struck; section 15's `point_drag.gd` (it refuses an axis Line and treats the tips as pinned: nothing to change) and lost-reference label items struck. | Backend `test_origin_convert.py` (21: v1 inputs from `8184422` under `backend/tests/data/origin_convert_v1/`, both passes, layout, `--in-place` and its `.v1`, v2 left alone or given the sketch pass only, malformed files reported and the run goes on, keep-the-shape, dry run); `test_coupler_mates.py` +2 (a rack along a component's Origin X turns the pinion exactly as the edge does; an axis that does not resolve, and a cylinder face, are still refused); `test_feature_move_body.py` +4 (keep when omitted, clear on explicit nulls, clear the axis or the angle alone, still set; two of them fail on the old router). Flutter `feature_tree_helpers_test` +1, `document_api_client_test` +3, `mate_to_own_origin_test` +5. VR `origin_picks` +5 and `origin_tree_picks` +9 SMOKE lines, `e2e_origin_mate` +2; the converter's three review tests (CRLF, a source outside the given folders, a failed write or backup copy leaving no `.v1`). | Backend `pytest tests -n 8`: **4327 passed, 1 skipped, 0 failures, twice in a row**, then **4331 passed, 1 skipped, 0 failures** after the review fixes added four converter tests (23, 21 and 23 minutes; the file `test_planetary_gear_jobs.py` passed in all three, and 8 of 8 alone under `-n 8` with 8 CPU burners on 4 cores, twice). `flutter analyze`: no issues; `flutter test`: **5322 passed, 68 skipped**. DIDSA-VR `ci.sh` **7294 SMOKE lines, 0 failures, 0 warnings**; `ci_render.sh` **134 SMOKE lines, 0 failures**; `ci_e2e.sh` against a local backend from this branch (store and hub started with the backend's Python): **73 tests, 1148 SMOKE lines, 0 failures**. | **The converter was not run on the owner's real files or the Pi server**, only on the copies of the v1 test files from `8184422`; the `docker run` line in `backend-setup.md` was not tried; nothing was opened in the flat app or VR to look at a converted file. Nothing on a headset or a device: the VR bar was tested with a fake `/health` (and the real one for `origin.mates`), not against a real older backend. The planetary flake did not fail in the one full `-n 8` run made here before the fix, nor in the file alone under load (8 CPU burners on 4 cores), so the cause is shown by a probe under load (the first sight of the pool saw 1 worker in some runs and 2 or 3 in others) and read from the code, not by a failing run before the fix; whether it is the only cause of the failures the owner saw is not shown. Flutter's Circular Pattern edit and Move Body panel were read from the code; no widget test covers them. |
