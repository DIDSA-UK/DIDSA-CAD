import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data' show Float32List;

import 'package:flutter/foundation.dart' show ValueListenable, listEquals, mapEquals, setEquals;
import 'package:flutter/gestures.dart';
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_gpu/gpu.dart' as gpu;
import 'package:flutter_scene/scene.dart' hide OrthographicCamera, OrthographicProjection;
import 'package:vector_math/vector_math.dart' as vm;
import 'package:vector_math/vector_math_64.dart' show Vector3;

import '../api/document_api_client.dart';
import 'gpu_unavailable.dart';
import 'hidden_selection.dart';
import '../appearance/appearance_look.dart';
import '../assembly/occurrence_visibility.dart' show isOccurrencePathWithinFocus, pathEquals, soloFocusShowsInstance;
import '../sketch/sketch_controller.dart' show ConstraintOverlayItem;
import 'component_gizmo.dart';
import 'create_plane_geometry_3d.dart';
import 'edge_batching.dart';
import 'mesh_geometry.dart';
import 'mate_pick_point.dart';
import 'controls_preferences.dart';
import 'camera_sketch_view.dart';
import 'space_cursor.dart';
import '../sketch3d/view_fit.dart' show ViewFit;
import 'box_select.dart';
import 'view_cube.dart' show ViewCubeBasis, normalToUp, viewCubeEyeAndUp;
import 'mouse_navigation.dart';
import '../sketch/marquee_selection.dart' show kCrossingBoxColor;
import 'orbit_camera.dart';
import 'orthographic_camera.dart';
import 'plane_resize.dart';
import 'reference_planes.dart';
import 'presentation_mode.dart' show Turntable;
import 'input_debug.dart';
import 'touch_pivot.dart';
import 'assembly_hover_link.dart';
import 'assembly_instance_render.dart';
import 'render_mode.dart';
import 'scene_preferences.dart';
import 'origin_items.dart';
import 'screen_projection.dart';
import 'section_gizmo.dart';
import 'section_plane.dart';
import 'selection_filter.dart';
import 'selection_hit_test.dart';
import 'loft_seam_overlay.dart';
import 'sketch_constraint_overlay.dart';
import 'sketch_geometry_3d.dart';
import 'sketch_orientation_indicator.dart';
import 'sketch_plane_hit_test.dart';
import 'svg_icon.dart';
import 'triad.dart';
import 'view_appearance_override.dart';
import 'view_preferences.dart';
import 'viewport_dots.dart';

/// E2: the triangles of the live part's own bodies, in world space (at [transform], the focus transform they are drawn at, else as they are):
/// what the tree's root row lights besides the placed instances. A hidden body, or all of them hidden, is not drawn, so not lit.
List<(vm.Vector3, vm.Vector3, vm.Vector3)> ownBodyHighlightTriangles(List<BodyMeshDto> bodies,
    {required bool bodiesHidden, vm.Matrix4? transform}) {
  if (bodiesHidden) return const [];
  final m = transform ?? vm.Matrix4.identity();
  return [
    for (final body in bodies)
      if (!body.hidden)
        for (final t in trianglesFromMesh(body.mesh)) (m.transformed3(t.$1), m.transformed3(t.$2), m.transformed3(t.$3)),
  ];
}

/// E2: whether the highlight of the live part's own bodies must be rebuilt because what it was built from changed.
bool ownBodiesHighlightStale(
        {required bool shown, required bool bodiesChanged, required bool bodiesHiddenChanged, required bool transformChanged}) =>
    shown && (bodiesChanged || bodiesHiddenChanged || transformChanged);

/// E2 (review): whether two body lists differ in their bodies (the host may hand over a new list of the same bodies on every rebuild).
bool bodyListsDiffer(List<BodyMeshDto> a, List<BodyMeshDto> b) {
  if (identical(a, b)) return false;
  if (a.length != b.length) return true;
  for (var i = 0; i < a.length; i++) {
    if (!identical(a[i], b[i])) return true;
  }
  return false;
}

/// The colours a selected face or body can be drawn in; the one furthest from the body colour is picked (see
/// [_PartViewportState._highContrastFaceHighlightColor]). E2: lime is gone (the owner found the bright green hard to look at); amber, cyan
/// and magenta stay.
final List<vm.Vector4> kFaceHighlightPalette = [
  vector4FromHex('#FFC400', opacity: 0.95), // amber
  vector4FromHex('#00E5FF', opacity: 0.95), // cyan
  vector4FromHex('#FF00E5', opacity: 0.95), // magenta
];

/// The Stage 7 3D viewport: renders [mesh] (the placeholder Part mesh from
/// `/document/parts/{id}/mesh`) via `flutter_scene`'s default Unlit
/// material - no custom shaders, wireframes, or cross-sections, per the
/// project brief. Orbit/pan/zoom gestures mirror [SketchCanvas]'s
/// mouse-vs-touch handling: left-drag/single-finger-drag orbits,
/// right-drag/two-finger-drag pans, scroll wheel/pinch zooms.
///
/// Also renders the three fixed reference planes (see [ReferencePlaneKind])
/// and an orientation triad, and turns a tap (as opposed to a drag - see
/// [_tapTravelThreshold]) into a [ReferencePlaneKind] hit-test: [onPlaneTap]
/// fires for a tap that lands on a rendered plane rectangle, [onBackgroundTap]
/// for one that doesn't. [selectedPlane] only affects which plane (if any) is
/// drawn brighter - [PartScreen] owns the actual selection state, the same
/// controlled-widget pattern the old build tree panel already uses for
/// [selectedFeatureId].
class PartViewport extends StatefulWidget {
  /// Prompt A3: one entry per independently-tessellated Body (Prompt A1's
  /// `/mesh` array) - was a single `MeshDto? mesh` before this. Callers
  /// (see [PartScreen]) should only build a new `List` instance when the
  /// content actually changes (see [didUpdateWidget]), the same contract
  /// [sketchGeometries] below already documents for its own `Map`.
  final List<BodyMeshDto> bodies;

  /// Assembly support Phase 4 (`docs/assembly-scope.md` §3): Phase 2's own
  /// dedup'd per-Part geometry (`AssemblyMeshDto.geometry`) - one entry per
  /// unique Part regardless of how many [assemblyInstances] place it. Empty
  /// (the default) renders nothing new - every Part with no Occurrences at
  /// all (the overwhelming majority of existing, non-assembly usage) is
  /// completely unaffected, the same "opt-in, zero-cost when unused" shape
  /// every other assembly-support field on this widget follows.
  final List<AssemblyBodyGeometryDto> assemblyGeometry;

  /// Assembly support Phase 4: Phase 2's own placed-instance list
  /// (`AssemblyMeshDto.instances`) - each entry's own [AssemblyOccurrenceInstanceDto.occurrencePath]
  /// empty means the requested root Part's own local content (already
  /// covered by [bodies] above - see [PartViewportState._syncAssemblyInstanceNodes]'s
  /// own skip of that case) rather than a real placed Occurrence.
  final List<AssemblyOccurrenceInstanceDto> assemblyInstances;

  /// Assembly support Phase 4, fixed (`docs/assembly-scope.md` §5 appendix
  /// item 4): `AssemblyFocusStack.currentOccurrencePath` - empty means no
  /// focus has been pushed yet (every top-level instance renders fully
  /// opaque and selectable, ordinary assembly browsing). Non-empty names
  /// the full Occurrence-id chain down to the focused Occurrence; any
  /// instance whose own `occurrencePath` is that Occurrence or nested
  /// inside it ([isOccurrencePathWithinFocus]) stays opaque/selectable,
  /// while every other instance (and the root Part's own local content)
  /// fades to [kNonPrimaryAssemblyOpacity] - see [assemblyInstanceOpacity]'s
  /// own doc comment for the full rule. Was originally just the focused
  /// Part's bare id (`focusedComponentPartId`) - matched by exact `partId`
  /// equality, which read a genuinely nested instance the same as a
  /// peer/parent; replaced with the full path so "and its children" (§2d's
  /// own original language) actually holds. Same "stable `List` identity
  /// until content changes" contract [bodies] itself already documents -
  /// [AssemblyFocusStack.currentOccurrencePath] guarantees this on its own
  /// end, so [didUpdateWidget]'s `!=` check here stays meaningful.
  final List<String> focusedOccurrencePath;

  /// Assembly support Phase 20 (`docs/assembly-scope.md` §6 `[24]`): the
  /// currently-focused Part's own real world transform, composed by
  /// [PartScreenState] from the already-composed `assembly-mesh` response
  /// (`findInstanceAtPath`) - identity (the default, `null`) while nothing
  /// is focused, or while focused exactly at the document root. [bodies]
  /// itself already reflects the focused Part's own geometry once something
  /// is focused (`PartScreenState._refreshMesh` now fetches whichever Part
  /// [PartScreenState._focusPartId] names, not always the root) - this is
  /// only about *where* [_syncMeshNode]/[_syncTransientPreviewNodes]/
  /// [_syncCreatePlaneNodes] place that geometry, mirroring
  /// [buildAssemblyInstanceNode]'s own `localTransform:` shape one level up.
  final vm.Matrix4? focusWorldTransformMatrix;

  /// Fixes a real gap found auditing this app's own assembly-testing
  /// workstream (`docs/assembly-scope.md`): [Occurrence.color]'s own
  /// per-instance colour override (`buildAssemblyInstanceNode`'s `tint`
  /// param) was only ever applied by [_syncAssemblyInstanceNodes] - once
  /// Phase 20 made [_syncMeshNode] responsible for rendering the exact
  /// focused Occurrence's own content instead (see that function's own doc
  /// comment), its colour tint silently reverted to [bodyColourHex] (the
  /// global default) for the whole focus session, reappearing only on Exit
  /// Focus. `null` (the default, matching [focusWorldTransformMatrix]'s own
  /// "identity/no-op while unfocused" shape) means no override - fed by
  /// [PartScreenState]'s own `_gizmoParentInstance?.color` (the exact same
  /// lookup [focusWorldTransformMatrix] itself is derived from), so this is
  /// genuinely always in sync with whichever Occurrence is currently
  /// focused, never a second, separately-maintained source of truth.
  final String? focusOccurrenceColorHex;

  /// The Appearance tool (`docs/appearance-tool-scope.md` V3): each placed instance's look, keyed by its joined
  /// `occurrencePath` (`appearance_model.dart`'s `lookOf`). An instance with a non-empty look wears it (colour, opacity,
  /// metal, shine, glow; one primitive per look when its faces differ) instead of [AssemblyOccurrenceInstanceDto.color]'s
  /// plain tint. Empty (the default) leaves every instance as before.
  final Map<String, InstanceLook> assemblyInstanceLooks;

  /// The same for the primary content [bodies] (the root's own bodies, or the focused Part's): its look, faces keyed
  /// `'$bodyId|$faceIndex'`. Null or empty leaves [bodyColourHex] / [focusOccurrenceColorHex] as before.
  final InstanceLook? primaryLook;

  /// Test report item 3 (New Mate ghost preview): every occurrence the mate being authored would move - the driven one and
  /// any follower the solve slides (`MateSolvePreviewDto.members`) - each with its stored and solved pose. The viewport
  /// ghosts every placed instance belonging to them (a sub-assembly's leaf bodies included, see [matePreviewGhosts]) as a
  /// translucent, distinctly-tinted "not placed yet, only a proposal" copy, so what shows is what Confirm will store.
  /// `const []` (the default) renders no preview at all - also while unsolved/not converged (e.g. mid-edit with an invalid
  /// value), rather than a ghost frozen at a stale position.
  final List<MatePreviewMember> matePreviewMembers;

  /// Bug fix (assembly testing: "pattern component tool should show a ghost
  /// preview of the patterned components in their forecast positions"):
  /// [PartViewportState._syncComponentPatternPreviewNodes]' own sibling to
  /// [matePreviewMembers] - one ghost instance per
  /// entry, rather than the single "one Part at one transform" shape those
  /// two share, since a pattern always forecasts several instances at once.
  /// `const []` (the default) renders no preview at all.
  final List<ComponentPatternPreviewInstance> componentPatternPreviewInstances;

  /// Assembly support Phase 5 (`docs/assembly-scope.md` §3): the Move/
  /// Rotate gizmo's own target - the selected Occurrence's own current
  /// `RigidTransformDto` (during a live drag, [PartScreen]'s own optimistic
  /// "what it was just dragged to" value; otherwise whatever the backend
  /// last reported), or `null` to hide the gizmo entirely. `null` covers
  /// every case where showing it wouldn't make sense: not in Assembly
  /// lens, nothing selected, or - a deliberate v1 scope limit, not an
  /// oversight - the selected Occurrence isn't a *top-level* one
  /// ([PartScreen]'s own `_gizmoTargetOccurrence` gates this on
  /// `!AssemblyFocusStack.isFocused`). `Occurrence.transform` is relative
  /// to its own immediate parent, and only a top-level Occurrence's parent
  /// (the root Part) contributes a guaranteed-identity frame - so only for
  /// a top-level Occurrence does "the world-space basis the gizmo renders
  /// at" and "the local transform this widget composes drag deltas onto"
  /// coincide without needing a parent-transform conversion this phase
  /// doesn't attempt. [PartViewport] derives the gizmo's actual world-space
  /// placement from this via [matrix4FromRigidTransform]/
  /// [ComponentGizmoBasis.fromMatrix] - it never receives a separately-
  /// tracked basis of its own, so there is exactly one source of truth for
  /// "where is the selected component right now."
  final RigidTransformDto? selectedOccurrenceTransform;

  /// On-device feedback ("the gizmo is the wrong size"): the gizmo's own
  /// size input - [selectedOccurrenceTransform]'s target's own world-space
  /// bounding-sphere radius (`PartScreen._gizmoTargetBoundingRadius`,
  /// unioned across a sub-assembly target's own descendants too), fed
  /// straight into [buildComponentGizmoNode]/[hitTestComponentGizmo]'s own
  /// `targetBoundingRadius` param so the rendered gizmo and its hit-test
  /// always agree on the exact same size. `null` (no target, or its
  /// geometry hasn't loaded) falls back to a fixed world-unit constant -
  /// see [ComponentGizmoBasis]'s own file's sizing doc comments.
  final double? selectedOccurrenceBoundingRadius;

  /// Plan S8: what the mates allow for each handle of the Move/Rotate gizmo (locked/partial handles are drawn grey/
  /// dim/short and locked ones cannot be grabbed, a rotate ring may be re-pivoted onto the screw axis, an in-plane
  /// handle appears when two translations are free). `null` = no information: every handle as usual.
  final ComponentGizmoCues? componentGizmoCues;

  /// Fired on every pointer-move while a gizmo handle is being dragged,
  /// with the full resulting [RigidTransformDto] already composed
  /// ([composeTranslation]/[composeRotation]) - mirrors
  /// [onSectionGizmoDragUpdate]'s identical role for the section gizmo.
  /// [PartScreen] is expected to store this as its own live-preview value
  /// (feeding it straight back into [selectedOccurrenceTransform] and the
  /// corresponding [assemblyInstances] entry on its next build) - this
  /// widget never mutates its own input props.
  final void Function(RigidTransformDto liveTransform)? onComponentGizmoDragUpdate;

  /// Fired once when a gizmo handle is grabbed (before the first [onComponentGizmoDragUpdate]) - lets
  /// [PartScreen] start a constrained drag (`mate-motion` anchor) for a mated occurrence.
  final VoidCallback? onComponentGizmoDragStart;

  /// Fired once when a gizmo drag ends (pointer up/cancel) - mirrors
  /// [onSectionGizmoDragEnd]'s identical "notify only, the caller already
  /// has the latest value from the last [onComponentGizmoDragUpdate] call"
  /// shape. [PartScreen] is expected to PATCH-persist whatever its own
  /// live-preview value currently is and push the *previous* value onto its
  /// own local undo stack.
  final VoidCallback? onComponentGizmoDragEnd;

  /// On-device feedback ("Show reference body button in the sketcher
  /// should now toggle visibility of all bodies on/off to show user a
  /// clear view of the sketch"): true suppresses every rendered mesh/edge
  /// Node [bodies] would otherwise produce (see [_syncMeshNode]/
  /// [_syncEdgesNode]'s own gates) - a purely visual toggle, [bodies]
  /// itself stays fully intact for everything else that still needs it
  /// (real-Body hit-testing via [preferEntityPick]/`hitTestBodies`, camera
  /// framing via `boundsOfBodies`), so Convert Entities/Dimension/Offset
  /// mode's own Body-edge picking keeps working while bodies are hidden.
  final bool bodiesHidden;

  final ReferencePlaneKind? selectedPlane;
  final void Function(ReferencePlaneKind plane) onPlaneTap;
  final VoidCallback onBackgroundTap;

  /// Per-Feature 3D Sketch geometry (Lines/Circles already projected onto
  /// their plane, see [SketchGeometry3D]), keyed by Feature id - callers
  /// should omit hidden Features' entries entirely rather than passing
  /// [SketchGeometry3D.empty], and should only build a new `Map` instance
  /// when the content actually changes (see [didUpdateWidget]), since a new
  /// instance triggers a full GPU geometry rebuild of every entry.
  final Map<String, SketchGeometry3D> sketchGeometries;

  /// Which of [sketchGeometries] Fit and Reset show whole, as they do bodies: the 3D sketches, which are often all there is of a frame.
  final Set<String> framedSketchIds;

  /// Bug fix (on-device feedback: "when editing a sketch, the entities in
  /// that sketch should be visible, selectable... it shouldn't be obscured
  /// or restricted by bodies, faces which should remain visual and active
  /// but secondary during the edit"): the Feature id (a key into
  /// [sketchGeometries]) of whichever Sketch, if any, is actively being
  /// edited right now - threaded straight through to
  /// [hitTestBodies]'s own `activeSketchFeatureId` (see that parameter's
  /// own doc comment) everywhere this widget hit-tests Sketch entities, so
  /// a nearer Body face can no longer make that one Sketch's own points/
  /// lines/curves unselectable, matching [buildSketchGeometryNode]'s
  /// identical "always visible" treatment for how they render. Empty (the
  /// default) preserves ordinary face-occlusion for every caller that
  /// isn't actively editing a Sketch (e.g. `part_screen.dart`'s own
  /// Part-level face/edge selection for Fillet/Extrude) - and, within
  /// `sketch_screen.dart` itself, still leaves any *other*, merely-shown-
  /// for-reference Sketch (`SketchScreen.otherSketchGeometries`, folded
  /// into [sketchGeometries] alongside the active one) properly occludable,
  /// since only the one Feature id named here is exempted.
  final String activeSketchFeatureId;

  /// On-device feedback ("the patterned circle under the cursor is not
  /// highlighted and will not select"): a committed Pattern/Mirror
  /// instance's own derived (ghost) geometry, keyed by *owning instance*
  /// id - deliberately not folded into [sketchGeometries] (which is keyed
  /// by real entity id and shaped for [SketchGeometry3D]'s own per-kind
  /// polyline/id lists), since a Pattern/Mirror instance's own several
  /// derived copies share one id, never each getting their own the way a
  /// real Sketch entity does - see `sketch_screen.dart`'s own
  /// `_embeddedPatternMirrorGhostSegments` for how this is built (already
  /// pre-tessellated/pre-split into individual segments) and
  /// `selection_hit_test.dart`'s `hitTestSketchPatternMirrorInstances` for
  /// how it's hit-tested. Empty (the default) hit-tests/highlights
  /// nothing, matching every existing call site that hasn't opted in.
  final Map<String, List<(vm.Vector3, vm.Vector3)>> patternMirrorGhostSegments;

  /// The Feature id [patternMirrorGhostSegments]' own hits should be
  /// tagged with (see [SelectionEntityRef.sketchFeatureId]) - mirrors
  /// [sketchGeometries]' own per-entry keying, just as a single value
  /// since [patternMirrorGhostSegments] only ever covers the one Sketch
  /// currently being edited (never every Sketch in the whole Part the way
  /// [sketchGeometries] does).
  final String patternMirrorSketchFeatureId;

  /// P23 (2D-sketcher feature parity): per-entity constraint-status colour
  /// override, keyed by entity id (Point/Line/Circle/Arc/Ellipse/Spline id -
  /// see [buildSketchGeometryNode]'s own `entityColors` parameter, which
  /// this is passed straight through to for every entry in
  /// [sketchGeometries]). Empty (the default) renders every entity at
  /// [sketchLineColor], the pre-P23 behaviour - `part_screen.dart` leaves
  /// this unset deliberately (see [buildSketchGeometryNode]'s own doc
  /// comment for why); only `sketch_screen.dart`'s Orbit View opts in.
  final Map<String, vm.Vector4> sketchEntityColors;

  /// On-device feedback ("make the origin an asterisk... it should look the
  /// same independent of the zoom level"): world position of the actively-
  /// edited Sketch's own origin, if any - drawn as a small, genuinely
  /// constant-screen-size marker (see [_OriginMarkerPainter]) rather than
  /// real 3D-embedded geometry, mirroring how [_CursorCrosshairPainter]
  /// already solves the same problem for the draw/select cursor. Null (the
  /// default) draws nothing - `part_screen.dart`'s own call site (a Part's
  /// Sketches shown as fixed, non-editing context) leaves this unset, same
  /// as [sketchEntityColors].
  final vm.Vector3? originWorldPoint;

  /// C2: per-Feature resolved Create Plane geometry (null values omitted by
  /// callers - a Plane whose reference is currently unresolvable has
  /// nothing to render, same convention [sketchGeometries] uses for a
  /// Feature with no geometry at all), keyed by Feature id. Same "only
  /// build a new Map instance on genuine change" contract as
  /// [sketchGeometries].
  final Map<String, ResolvedPlaneGeometry> createPlanes;

  /// C3: fired for a tap that lands on a rendered created-Plane quad (see
  /// [createPlanes]/[hitTestCreatePlanes]) - checked after [onPlaneTap]'s
  /// fixed reference planes in [_handleTap], so a created Plane that happens
  /// to overlap one of the three fixed planes never shadows it (reference
  /// planes keep first claim on a tap, same precedence they already had
  /// before created Planes existed).
  final void Function(String featureId)? onCreatePlaneTap;

  /// Which of [createPlanes] has the handles that size it (`plane_resize.dart`), if any.
  final String? resizablePlaneFeatureId;

  /// A drag of one of those handles ended, with the plane at [extent]. While it lasts the plane follows the pointer in here only.
  final void Function(String featureId, PlaneExtent extent)? onPlaneResized;

  /// C3: which created Plane (if any) renders with [ResolvedPlaneGeometry]'s
  /// brighter "selected" tint - mirrors [selectedPlane]'s own
  /// controlled-widget pattern for the three fixed planes.
  final String? selectedCreatePlaneFeatureId;

  /// Sketcher restructure Phase 2: when non-null, a tap that misses every
  /// reference/created plane above is tested against this arbitrary plane
  /// (the current Sketch's own basis - fixed or custom alike) via
  /// [hitTestSketchPlane], firing [onSketchPlaneTap] with the resolved
  /// world-space hit point instead of falling through to [onBackgroundTap].
  /// Checked last (after the fixed/created-plane checks), but in practice
  /// mutually exclusive with them - a Sketch's own embedded viewport passes
  /// `referencePlanesHidden: true` and no [createPlanes].
  final SketchPlaneBasis? sketchPlaneBasis;

  /// Bug fix (on-device feedback: "the hit radius for selecting an entity
  /// should match the hit radius for dynamic highlight") - [worldPoint]'s
  /// own local screen-pixels-per-sketch-unit ratio, same convention and
  /// same reasoning as [onDrawCursorCommit]'s own doc comment (this is that
  /// callback's own sibling for the non-cursor tap path).
  final void Function(vm.Vector3 worldPoint, double? localPixelsPerUnit)? onSketchPlaneTap;

  /// P16: mirrors [selectionMode]'s own cursor/hover/commit shape (see the
  /// "Stage 23 Items 2/3" section below), retargeted from entity-hover to a
  /// continuous [sketchPlaneBasis] raycast - a single-finger drag moves
  /// [_cursorPosition] instead of orbiting, exactly like [selectionMode]
  /// already trades off. Mutually exclusive with [selectionMode] in
  /// practice (never both true at once); kept as its own bool rather than
  /// overloading [selectionMode] itself since that field's
  /// [SelectionFilterState]/[SelectedEntities] semantics don't apply here -
  /// same "one SketchMode, one exclusive PartViewport interaction mode"
  /// pattern P10/P12 already established. Requires [sketchPlaneBasis] to be
  /// non-null to resolve to anything (see [_recomputeDrawCursor]).
  final bool drawCursorMode;

  /// The 3D sketcher's cursor, which moves in free space and not on [sketchPlaneBasis]. Set, it has every finger and the left mouse button,
  /// ahead of [selectionMode] and [drawCursorMode]; two fingers, the wheel and the middle button move the view as always. It also works, without
  /// the scene behind it, where the device can not draw in 3D.
  final SpaceCursor? spaceCursor;

  /// P16/P17: fired with the resolved sketch-plane world point every time
  /// the draw cursor moves while [drawCursorMode] is true (not just on
  /// commit) - drives the live ghost-preview [SketchScreen] builds on top of
  /// this in P17. Null result (cursor off the plane, or [sketchPlaneBasis]
  /// unset) simply isn't fired; the caller keeps showing its last ghost.
  final void Function(vm.Vector3 worldPoint, double? localPixelsPerUnit)? onDrawCursorMoved;

  /// P16: fired instead of [onSketchPlaneTap] when a genuine tap (not a
  /// cursor drag - same travel-threshold disambiguation [_commitSelection]
  /// already uses) commits while [drawCursorMode] is true and the cursor is
  /// currently resolving to a point on [sketchPlaneBasis].
  ///
  /// Bug fix (on-device feedback: "the hit radius for selecting an entity
  /// should match the hit radius for dynamic highlight - it occurred when
  /// selecting entities after starting the dimension tool"): [worldPoint]'s
  /// own local screen-pixels-per-sketch-unit ratio (this State's own camera/
  /// viewport, resolved via the same "project a synthetic point 1 sketch-
  /// unit away, measure the screen distance" technique
  /// `sketch_constraint_overlay.dart`'s dimension painters already use - no
  /// single global ratio exists in a perspective 3D view), null if it fails
  /// to resolve. The caller ([SketchScreen]'s own handler) had no way to
  /// convert its own [SketchController.minTapHitRadiusPixels] into a
  /// sketch-unit hit radius at all, so it was calling
  /// [SketchController.handleCanvasTap] with no radius argument, silently
  /// falling back to that method's own tiny, un-zoom-scaled
  /// [SketchController.snapRadius] default - completely different from (and
  /// almost always much smaller than) the properly screen-scaled radius the
  /// mesh-hover-driven "dynamic highlight" the user sees while aiming
  /// actually uses, so a tap could visibly miss whatever was just
  /// highlighted.
  final void Function(vm.Vector3 worldPoint, double? localPixelsPerUnit)? onDrawCursorCommit;

  /// P30: overrides the [drawCursorMode] crosshair's own hover colour
  /// (green by default) - [SketchScreen] passes red instead while
  /// [drawCursorMode] is active for a mode other than genuinely drawing
  /// (currently just Trim/Extend, since [drawCursorMode]'s own gate
  /// widened to cover it too), mirroring `sketch_canvas.dart`'s own
  /// mode-tinted cursor convention (green only for `SketchMode.draw`, red
  /// for everything else it ever tints). Null (the default) keeps the
  /// pre-P30 plain green.
  final Color? drawCursorHoverColor;

  /// On-device feedback ("when I grab something to perform a drag, the
  /// cursor should disappear and it should feel like I'm now moving the
  /// entity around. after dropping the entity, the cursor should reappear
  /// at the drop location"): true while [SketchScreen]'s own drag-mode has
  /// something actually grabbed - hides the [drawCursorMode] crosshair
  /// entirely for as long as this is true, so the moving entity itself
  /// (not a separate reticle riding alongside it) is what visually reads
  /// as "being dragged". [_cursorPosition] itself keeps updating
  /// throughout regardless (it drives [SketchController.
  /// updateGrabbedPosition] via [onDrawCursorMoved]), so the crosshair
  /// simply reappears wherever it already is - the drop location - the
  /// next time this flips back to `false`, with no extra plumbing needed.
  final bool suppressDrawCursor;

  /// P17: the active draw tool's live ghost preview (see
  /// `SketchController.activeDrawGhost`/`ghostPolylines`), already
  /// tessellated and mapped into world space by the caller
  /// (`sketch_screen.dart`, via `sketchPointToWorld` - see
  /// [buildSketchGhostNode]'s own doc comment for why this widget never
  /// takes a `DrawGhost` directly). Separate from [sketchGeometries] (which
  /// only ever holds *committed* geometry) since the ghost is transient,
  /// rebuilt on every cursor move rather than only when a Sketch's real
  /// entities change. Empty (the default) renders no ghost node at all.
  final List<List<vm.Vector3>> drawGhostPolylines;

  /// P20 follow-up: overrides [drawGhostPolylines]' own rendered colour -
  /// null (the default) means "use `buildSketchGhostNode`'s own default".
  /// [SketchScreen] sets this to green while
  /// `SketchController.activeLineSnapAxis` is non-null (Line's own
  /// horizontal/vertical auto-snap recolor - a 2D-sketcher feature this
  /// brings to the 3D-embedded one), null otherwise.
  final vm.Vector4? drawGhostColor;

  /// P20 follow-up: a second, independent ghost-polyline list rendered with
  /// its own fainter style (see `sketchGhostGuideColor`) - currently only
  /// ever Polygon's circumscribed/inscribed guide circles (see
  /// `ghostGuidePolylines` in `sketch_controller.dart`), but generalized the
  /// same way [drawGhostPolylines] itself is (plain world-space polylines,
  /// no `DrawGhost` dependency) in case a later tool wants its own guide
  /// geometry too. Empty (the default) renders nothing.
  final List<List<vm.Vector3>> drawGhostGuidePolylines;

  /// The dashed alignment guides (see `SketchController.activeAlignmentGuides`), already cut into dashes: one two-point world-space
  /// polyline per dash. Drawn in the snap colour, apart from [drawGhostGuidePolylines]. Empty (the default) renders nothing.
  final List<List<vm.Vector3>> drawAlignmentGuidePolylines;

  /// P20 follow-up: the 3D-embedded counterpart to `sketch_canvas.dart`'s
  /// in-progress-anchor/snap-candidate/midpoint point emphasis - see
  /// [DrawIndicatorMarker]'s own doc comment for the full rationale.
  /// [SketchScreen] recomputes this every `SketchController` notification,
  /// same "rebuilt on every relevant change, not just committed-geometry
  /// changes" convention [drawGhostPolylines] itself already uses. Empty
  /// (the default) renders no indicator node at all.
  final List<DrawIndicatorMarker> drawIndicatorMarkers;

  /// P31 (2D-sketcher feature parity): every closed-profile loop's own
  /// sketch-local outline (see [SketchController.profileLoopOutline]) -
  /// mode-independent (unlike [drawIndicatorMarkers], visible in every mode
  /// the same way `sketch_canvas.dart`'s own `_paintClosedProfileFill` is,
  /// not just while a draw tool is active), so a profile ready to Extrude
  /// reads as "closed" no matter what's currently selected/being edited.
  /// Empty (the default) renders no fill node at all.
  final List<List<(double, double)>> profileFillOutlines;

  /// P31: every Point [SketchController.profileBranchPointIds] found -
  /// rendered via the same [DrawIndicatorMarker]/[buildDrawIndicatorsNode]
  /// machinery as [drawIndicatorMarkers], but kept as a separate prop/node
  /// since its visibility isn't draw-mode-gated the way that list is.
  /// Empty (the default) renders no marker node at all.
  final List<DrawIndicatorMarker> profileBranchMarkers;

  /// P32 (2D-sketcher feature parity): every visible constraint's own
  /// label/glyph/dimension overlay (see [SketchController.constraintOverlayItems]) -
  /// rendered as a screen-space billboard overlay via [ConstraintOverlay],
  /// same "live inside this State's own build, not externally driven"
  /// requirement [sketchOrientationBasis] already has (see
  /// [SketchOrientationIndicator]'s own doc comment for why). Only rendered
  /// while [sketchPlaneBasis] is also set - a constraint anchor is
  /// meaningless without a plane to resolve its sketch-local coordinates
  /// against. Empty (the default) renders no overlay at all.
  final List<ConstraintOverlayItem> constraintOverlayItems;

  /// P41 (on-device feedback: "I can't grab them or pick a ghost
  /// dimension"): while true, [_commitDrawCursor] checks [constraintOverlayItems]'
  /// own rendered labels for a hit *before* resolving the ordinary
  /// [onDrawCursorCommit] world-point commit - mirrors `sketch_canvas.dart`'s
  /// own `_dispatchTap`/`_handleDragModeTap`, which only intercept a tap for
  /// a ghost/constraint-label hit while in [SketchMode.dimension] or drag
  /// mode respectively, never during ordinary drawing/selecting (a tap
  /// landing near an existing dimension must never block placing new
  /// geometry there). The caller ([SketchScreen]) computes this the same
  /// way, from its own [SketchController.mode]/drag-mode state.
  final bool preferConstraintOverlayHitOnCommit;

  /// P41: fired instead of [onDrawCursorCommit] when
  /// [preferConstraintOverlayHitOnCommit] is true and the commit lands on
  /// one of [constraintOverlayItems]' own rendered labels - `hitConstraintId`
  /// is that item's own [ConstraintOverlayItem.constraintId] (a live
  /// Constraint id or a [SketchController.ghosts] key, the caller's own job
  /// to tell apart - see [constraintOverlayItemAt]'s own doc comment), or
  /// null if [preferConstraintOverlayHitOnCommit] was on but the tap missed
  /// every label. Returns whether the tap was actually consumed (true skips
  /// the ordinary [onDrawCursorCommit] fallback entirely, matching
  /// `_dispatchTap`'s own "activeGhostKey set, tap misses everything -
  /// cancel the edit, still don't fall through to placing geometry"
  /// behaviour) - false (including when this callback is itself null) lets
  /// [onDrawCursorCommit] fire normally.
  ///
  /// `cursorPoint` is the point on the sketch plane under the cursor/tap (null when the ray misses the plane), so the
  /// caller can measure where a label was grabbed without relying on its own, possibly stale, cursor.
  final bool Function(String? hitConstraintId, vm.Vector3? labelPoint, vm.Vector3? cursorPoint)? onConstraintOverlayItemTap;

  /// While true, [_handleDrawCursorMove] feeds its own raw screen delta to [onConstraintLabelDragDelta] instead of resolving/reporting
  /// a world-plane hit. Only for a relationship glyph (V, H, parallel...), whose offset is session-only screen pixels; a dimension
  /// label is dragged through the plane point under the cursor (see [onSketchLabelGrabStart] and [SketchController.dragLabelToPointer]).
  final bool isDraggingConstraintLabel;

  /// The glyph's screen delta (already scaled by the cursor sensitivity) while [isDraggingConstraintLabel] is true.
  final void Function(Offset delta)? onConstraintLabelDragDelta;

  /// A mouse press on a dimension label that drags past the tap threshold (Desktop input, like [onSketchGrabStart] for points and
  /// lines): called with the label's constraint id, the plane point under the press and the plane point under the label's centre
  /// (null if that is off the plane). True means the label was picked up; its moves then arrive through [onSketchGrabUpdate] and the
  /// release through [onSketchGrabEnd], exactly as for a point.
  final bool Function(String constraintId, vm.Vector3 pressPoint, vm.Vector3? labelPoint)? onSketchLabelGrabStart;

  /// P44b bug fix (on-device feedback: "when I click a ghost dimension to
  /// set its value, nothing happens"): the [constraintOverlayItems] entry
  /// this many-ID-spaces-removed caller currently wants a value-entry
  /// widget anchored to - a live `SketchController.activeGhostKey`, the
  /// same id [onConstraintOverlayItemTap] already reports back on tap.
  /// `sketch_canvas.dart`'s own flat 2D view has always rendered its own
  /// inline `_GhostValueEditor` the moment a ghost activates; the embedded
  /// Orbit View never had an equivalent at all - tapping a ghost here
  /// successfully called `SketchController.tapGhost` (so the ghost *did*
  /// highlight as active), but nothing ever appeared for the user to type
  /// a value into, which is exactly "the click doesn't register" from the
  /// user's own perspective. Both this and
  /// [activeConstraintOverlayItemBuilder] are null (the default) whenever
  /// nothing is active.
  final String? activeConstraintOverlayItemId;

  /// P44b: builds the value-entry widget for whichever
  /// [constraintOverlayItems] entry matches [activeConstraintOverlayItemId],
  /// given that item's own live screen-space anchor (this State's own
  /// [_camera]/[_viewportSize]/[sketchPlaneBasis], resolved the exact same
  /// way [_commitDrawCursor]'s own hit-test already does via
  /// [constraintOverlayItemLabelCenter] - kept a caller-supplied builder,
  /// not a hardcoded widget, so this generic 3D viewport stays unaware of
  /// `SketchController`/`DimensionGhost` specifics (confirm/cancel/current-
  /// value semantics) - mirrors [onConstraintOverlayItemTap]'s own
  /// delegate-everything-back-to-the-caller shape. The returned widget is
  /// expected to position itself (e.g. via [Positioned]) using the anchor
  /// it's given, the same convention `_GhostValueEditor` already follows.
  final Widget Function(Offset anchor)? activeConstraintOverlayItemBuilder;

  /// P8: colour/opacity of [sketchPlaneBasis]'s own rendered surface (see
  /// [buildSketchPlaneSurfaceNode]) - only rendered while [sketchPlaneBasis]
  /// is non-null. Unlike [bodyColourHex]/[bodyOpacity], there's no separate
  /// visibility flag - dialing [sketchPlaneSurfaceOpacity] to 0 already
  /// hides it, the same convention [bodyOpacity] itself uses.
  final String sketchPlaneSurfaceColourHex;
  final double sketchPlaneSurfaceOpacity;

  /// P9: grid lines across [sketchPlaneBasis] (see [buildSketchGridNode]) -
  /// only rendered while [sketchPlaneBasis] is non-null.
  final bool sketchPlaneGridVisible;

  /// Whether the midpoint of every Sketch Line is a pickable point (hover and
  /// tap), reported as a Sketch Point with a `'mid:<lineId>'` id (see
  /// [kSketchMidpointIdPrefix]). Set by the embedded sketcher in Select and
  /// Dimension modes; the owner materializes the real Point on pick.
  final bool sketchMidpointPicking;

  /// The draggable start markers of a loft being created or edited (one per section, null where
  /// a section has no seam), drawn over the view by [LoftSeamOverlay]. Empty hides them.
  final List<LoftSeamHandleDto?> loftSeamHandles;

  /// Dragging a loft start marker: section index and the new 0..1 position around its profile.
  final void Function(int sectionIndex, double fraction)? onLoftSeamChanged;

  /// P10: gates a new priority tier ahead of [sketchPlaneBasis]'s own plane
  /// hit, inside [_handleTap] - a tap that would otherwise place new
  /// geometry on the plane instead first checks for a real Body
  /// vertex/edge, for tools (starting with Dimension) that want to
  /// reference existing geometry rather than draw new geometry. Only
  /// meaningful while [sketchPlaneBasis] is also set; [SketchScreen]
  /// computes this from the active [SketchController.mode].
  final bool preferEntityPick;

  /// On-device feedback ("selecting a face brings in all the face edges as
  /// lines"): widens [preferEntityPick]'s own real-Body hit test to also
  /// consider a Face, not just vertex/edge - false (the pre-existing
  /// default) for every mode except Convert Entities, since a Face was
  /// never a meaningful pick target for Dimension mode (no
  /// `pickReferenceGhostFace`-equivalent exists there) - see
  /// [_handleTap]/[_commitDrawCursor]'s own `hitTestBodies` filter
  /// construction for exactly where this plugs in.
  final bool preferEntityPickIncludesFace;

  /// Reference-identity overhaul: whether [preferEntityPick]'s own real-Body hit test may land on an edge. True (the pre-existing behaviour) for every mode
  /// but the sketch draw tools, which only snap to body corners - tapping near an edge while drawing must fall through to placing geometry on the plane.
  final bool preferEntityPickIncludesEdge;

  /// The vertex counterpart of [preferEntityPickIncludesEdge] - false only while re-attaching a circle's centre, whose replacement is a circular edge.
  final bool preferEntityPickIncludesVertex;

  /// Bug report 2026-11-18 part C3: whether [preferEntityPick]'s hit test also lands on the drawn geometry of OTHER sketches ([sketchGeometries]
  /// without [activeSketchFeatureId]'s own entry): their Points, Lines, Circles, Arcs, Ellipses, elliptical Arcs, Splines and Text, reported through
  /// [onSketchEntityTap] as `sketch*` entities tagged with that sketch's Feature id and the entity's id (a pattern / mirror copy by its expanded id).
  /// The sketcher's Select, draw tools, Dimension and Convert Entities set it. A body face in front still hides them, as it hides a body edge
  /// behind it.
  final bool preferEntityPickIncludesOtherSketches;

  /// Of the other sketches only the Points are taken (a draw tool snaps to them; a tap on anything else of another sketch draws).
  final bool preferEntityPickOtherSketchPointsOnly;

  /// P10: fired instead of [onSketchPlaneTap] when [preferEntityPick] is
  /// true and the tap resolves to a real Body vertex/edge (via
  /// [hitTestBodies]) rather than landing near an existing Sketch entity
  /// (checked first via [hasEntityNearSketchTap] - a direct tap on the
  /// Sketch's own geometry always wins, mirroring the flat 2D canvas's own
  /// existing Dimension-mode priority order in `sketch_canvas.dart`'s
  /// `_dispatchTap`). The caller is expected to materialize the picked
  /// entity (see `SketchController.pickReferenceGhostVertex`/
  /// `pickReferenceGhostEdge`).
  final void Function(SelectionEntityRef entity)? onSketchEntityTap;

  /// P10: mirrors `SketchController.hasEntityNear` via callback, since this
  /// widget has no dependency on `sketch_controller.dart` - the same
  /// "backend-shaped predicate injected as a callback" pattern
  /// [sketchLineLoopGroup] already uses. Only consulted when
  /// [preferEntityPick] is true.
  final bool Function(double x, double y)? hasEntityNearSketchTap;

  /// True while [bodies] is an Extrude live preview (see [PartScreen]'s
  /// debounced create/update-then-refetch flow) rather than confirmed
  /// geometry - renders the mesh translucent and tinted so a preview solid
  /// is never mistaken for the Part's actual, saved shape.
  /// Sectioning Tool: every live section plane (enabled or not - a disabled
  /// one is still rendered as a dimmer quad, just excluded from the actual
  /// clip). Empty by default so every existing screen/test that never wires
  /// this up renders/behaves exactly as before this tool existed.
  final List<SectionPlane> sectionPlanes;

  /// Whether the section planes' quads are drawn. The clip itself always
  /// follows [sectionPlanes]; once the section panel is confirmed closed the
  /// cutaway stays but the plane quads are hidden.
  final bool showSectionPlanes;

  /// Which of [sectionPlanes] is the one [SectionPanel] is currently editing
  /// - drives which one gets its own gizmo drawn/hit-tested (only one gizmo
  /// is ever shown at a time), and which one a face/plane tap while
  /// [sectionPlacementActive] re-anchors.
  final String? activeSectionId;

  /// True while [SectionPanel] is open and the active section is eligible
  /// for a fresh tap-to-place pick - gates [onSectionPlacementTap] firing
  /// from [_handleTap] ahead of every other tap target (a reference plane,
  /// created Plane, or planar Body face), the same "live for the relevant
  /// entity kinds the whole time the panel is open, no separate arm-the-
  /// picker step" convention [MoveBodyPanel]'s own rotation-axis pick uses.
  final bool sectionPlacementActive;

  /// Fired for a tap that lands on a reference plane, an existing created
  /// Plane, or a planar Body face while [sectionPlacementActive] - the new
  /// origin/(unit) normal to re-anchor the active [SectionPlane] to. Never
  /// fires for a non-planar face (see `PartScreen._isFacePlanar`) - picking
  /// one is simply ignored, falling through to whatever an ordinary tap
  /// there would otherwise do.
  final void Function(vm.Vector3 origin, vm.Vector3 normal)? onSectionPlacementTap;

  /// The backend's accurate, capped `POST .../section-preview` result, once
  /// settled (see `docs/live-preview-pattern.md`'s debounce shape) - keyed
  /// by Body id, substituted in place of that Body's own clipped mesh once
  /// available. Empty (not present) for a Body still showing the momentary
  /// client-side [approximateClipMesh] fallback (mid-drag, or before the
  /// first debounced fetch completes).
  final Map<String, MeshDto> sectionPreviewMeshes;

  /// [sectionPreviewMeshes]' own `cut_face_ids` companion - which of that
  /// mesh's `faceIds` are newly-created cut-cap faces, rendered with a
  /// visually distinct material (see [splitMeshByCutFaces]).
  final Map<String, Set<int>> sectionPreviewCutFaceIds;

  /// Fired on every pointer-move while a section gizmo handle is being
  /// dragged, with the active [SectionPlane]'s id and its live-updated
  /// origin/normal - [PartScreen] applies this directly to its own
  /// [SectionPlane] list (driving the momentary [approximateClipMesh]
  /// preview and the Offset field's bidirectional sync), without yet
  /// scheduling the accurate backend fetch (see [onSectionGizmoDragEnd]).
  final void Function(String sectionId, vm.Vector3 origin, vm.Vector3 normal)? onSectionGizmoDragUpdate;

  /// Fired once on pointer-up at the end of a section gizmo drag - the
  /// trigger for the debounced accurate-backend-preview fetch (see
  /// `docs/live-preview-pattern.md`), mirroring every other tool's own
  /// "commit on release" moment.
  final VoidCallback? onSectionGizmoDragEnd;

  final bool isPreviewMesh;

  /// On-device feedback: a *per-Body* alternative to [isPreviewMesh] for
  /// Fillet (and, later, Chamfer - same mechanism; see
  /// `docs/live-preview-pattern.md` for the full decision tree on which of
  /// these two fields a new Feature type should use, and exactly what to
  /// mirror) - these two fields are already generic/reusable as-is, not
  /// Fillet-specific despite the name - a new Feature type wires its own
  /// preview body/mesh straight through the same pair, no `PartViewport`
  /// changes needed. [bodies] itself must stay the stable, *pre*-operation
  /// mesh for the whole live-edit session (hit-testing/edge-picking needs
  /// edge ids that
  /// never move out from under the user - see the "missing_reference"
  /// bug fix this follows), but the operation's actual current effect
  /// still needs to be *visible* somewhere, or the radius/edge-selection
  /// panel has no visual feedback at all. When [previewOverlayMesh] is
  /// non-null, [_syncMeshNode]/[_syncEdgesNode] substitute it (rendered
  /// with the same translucent tint [isPreviewMesh] uses) for the one Body
  /// in [bodies] whose id equals [previewOverlayBodyId] - every other Body,
  /// and [bodies] itself for hit-testing/selection purposes, is completely
  /// unaffected.
  final String? previewOverlayBodyId;
  final MeshDto? previewOverlayMesh;

  /// `docs/lod-strategy/01-design.md` SS5 (LOD chunk 5): a generalized,
  /// *separate* sibling of [previewOverlayBodyId]/[previewOverlayMesh] -
  /// deliberately its own mechanism rather than folded into that single-
  /// slot pair (which stays exactly as-is, still driving the live Fillet/
  /// Chamfer edit-preview overlay), since the two represent genuinely
  /// different rendering states: that pair is "this one Body's operation is
  /// mid-edit, show its current effect" (ephemeral, one Body, orange tint),
  /// while this map is "this Body's full-detail geometry hasn't arrived yet,
  /// show its real-but-coarse stand-in instead" (can span many Bodies at
  /// once, spans however long the full `/mesh` fetch takes, its own
  /// distinct tint - see [_syncMeshNode]). Keyed by `body_id` - every entry
  /// substitutes for the matching Body in [bodies] the same way
  /// [previewOverlayMesh] substitutes for [previewOverlayBodyId]'s single
  /// Body, generalized to N Bodies at once. A `body_id` with no matching
  /// entry in [bodies] is simply never rendered via this map (this is the
  /// "Part re-open" flow's own shape - the coarse and full `/mesh` responses
  /// always agree on which `body_id`s exist).
  final Map<String, MeshDto> coarseOverlayMeshes;

  /// `docs/lod-strategy/01-design.md` SS5 chunk 5, flow 1 ("creating a new
  /// coarse-eligible Feature"): a not-yet-created Feature's own coarse-
  /// preview response has no real `body_id` to key [coarseOverlayMeshes]
  /// off of (nothing is persisted - the backend mints a synthetic id, see
  /// `app.document.router._COARSE_PREVIEW_BASE_ID`), so there is no existing
  /// entry in [bodies] for it to substitute into. These render as extra,
  /// purely-visual scene nodes instead - not part of [bodies] itself, so
  /// they never participate in hit-testing/selection/camera-bounds fitting,
  /// same "visual-only, not real state" contract [previewOverlayMesh]
  /// already has for its own single-Body case. Cleared by the caller
  /// ([PartScreen]) the moment the real create call returns and the real
  /// Body takes over rendering through the ordinary [bodies] path.
  final List<BodyMeshDto> transientCoarsePreviewBodies;

  /// Bodies a tool's open preview adds to the Part (a Wrap's "New body" or "Surface"): drawn with the preview tint and, like
  /// [transientCoarsePreviewBodies], not part of [bodies], so never picked.
  final List<BodyMeshDto> previewExtraBodies;

  /// Those of [previewExtraBodies] that are chosen: drawn in the colour of what is selected.
  final Set<String> previewChosenBodyIds;

  /// Whether [previewExtraBodies] are drawn with their edges, as [bodies] are: where members of a frame meet shows only by them.
  final bool previewExtraEdges;

  /// When set, only what it says yes to lights up under the cursor: what a tap would do nothing with stays dark. Null: everything the
  /// selection filter lets through.
  final bool Function(SelectionEntityRef entity)? hoverTakes;

  /// Marks over the view that a tap in selection mode finds before anything under them. Where they are too close together some wait until
  /// the view is nearer ([placeDots]).
  final List<ViewportDot> dots;

  /// A tap on one of [dots], with its id.
  final ValueChanged<String>? onDotTap;

  /// The camera's axes, told after each frame that turned it.
  final ValueChanged<ViewCubeBasis>? onTurned;

  /// Pattern/Mirror scoping's skip-instances redesign: the body ids (from
  /// [bodies]) of every Pattern instance the user has currently marked
  /// skip - rendered with a distinct, more-transparent grey tint (see
  /// [_syncMeshNode]) instead of [isPreviewMesh]'s ordinary translucent
  /// orange, so kept vs. skipped instances read apart at a glance while
  /// every instance stays visible (and tappable, via [onSelectionToggle])
  /// throughout live editing - see [PartScreen]'s own
  /// `_ensurePatternFeatureExists` doc comment for why the mesh always
  /// contains every instance during editing regardless of the real skip
  /// selection. Empty outside a Pattern-editing session.
  final Set<String> skippedPreviewBodyIds;

  /// Stage 10b: globally hides all three reference planes - both their
  /// rendered geometry and their [onPlaneTap] hit-testing, so a tap where a
  /// hidden plane would be falls through to [onBackgroundTap] instead of
  /// silently selecting an invisible target. [PartScreen] owns the toggle
  /// (via [PartToolbar]'s "Hide/Show Reference Planes" entry), the same
  /// controlled-widget pattern [selectedPlane] already uses.
  final Set<ReferencePlaneKind> hiddenReferencePlanes;

  /// A plane is what is asked for now (a new sketch, a mirror, a section): the default planes are picked all over, not only by their border, where
  /// the model is behind them. Where it is in front, the nearer is picked as ever.
  final bool planesFirst;

  /// Every default plane is hidden.
  bool get referencePlanesHidden => hiddenReferencePlanes.length >= ReferencePlaneKind.values.length;

  /// Origin O3a: which of the Origin point and axes are hidden (`"origin"`, `"x"`, `"y"`, `"z"`; the planes are
  /// [hiddenReferencePlanes]). A hidden item is neither drawn ([OriginItemsPainter]) nor picked.
  final Set<String> hiddenOriginItems;

  /// Origin O4 (`docs/origin-scope.md` section 8, owner decision D5): while a mate picker is open, the Origin (point and axes) of the
  /// component in hand - the last placed component under the pointer, else the one the latest pick was on - is drawn at its placement and
  /// can be picked; its items carry that component's occurrence path (as its faces do). Off: only the live or focused part's Origin.
  final bool inHandOriginEnabled;

  /// Stage 11: which of [ViewportRenderMode]'s three display modes is
  /// currently active - controls whether [bodies]' filled faces are drawn
  /// at all ([ViewportRenderMode.showsFilledFaces]) and whether their real
  /// OCCT edge polylines are drawn on top ([ViewportRenderMode.showsEdges]).
  /// [PartScreen] owns this, the same controlled-widget pattern
  /// [referencePlanesHidden] already uses.
  final ViewportRenderMode renderMode;

  /// Stage 18: the 3D viewport's appearance preferences (see
  /// [ViewPreferences]) - [PartScreen] owns these, the same controlled-
  /// widget pattern [renderMode] already uses. [bgColourHex] repaints the
  /// background every frame (see `build`'s own background layer, painted as
  /// its own Stack child rather than inside [_ScenePainter] - see that
  /// class's own doc comment for why); [bodyColourHex]/[bodyOpacity] only
  /// take effect on the next [_syncMeshNode] rebuild (see [didUpdateWidget]),
  /// since they're baked into each Body's [Node] material rather than read
  /// per-frame.
  final String bgColourHex;
  final String bodyColourHex;
  final double bodyOpacity;

  /// The View menu's display override (`view_appearance_override.dart`); null = off. When set it beats every other
  /// appearance (looks, `focusOccurrenceColorHex`, an Occurrence's colour disc, a shown scene's overrides) on the primary
  /// bodies and on every placed instance, and replaces [bodyColourHex] / [bodyOpacity] for them. Live previews, overlays,
  /// ghosts, section caps, edges and selection highlights are left alone.
  final ViewAppearanceOverride? appearanceOverride;

  /// Edit Alone (`docs/view-override-edit-alone-sketch-origin-plan.md` Item 2): while true (and something is focused), every
  /// placed instance outside the focus is not drawn, instead of fading to context, and Fit frames only the target. Display
  /// only; nothing is written to the model.
  final bool soloFocus;

  /// The sketcher's context (X8, F2): every placed instance in [assemblyInstances] is drawn faded ([kNonPrimaryAssemblyOpacity])
  /// and none can be picked or hovered (the instances are in the focused Part's own frame, as the sketch is). Unlike a focus,
  /// nothing nested in the focused path stays opaque. [focusedOccurrencePath] still says which instance [bodies] stands for.
  final bool assemblyContextOnly;

  /// The `PhysicallyBasedMaterial`/lighting upgrade's own controls (see
  /// `ScenePreferences`) - same controlled-widget/next-rebuild-only
  /// convention as [bodyColourHex]/[bodyOpacity] just above for
  /// [roughness]/[emissiveIntensity] (baked into each Body's material);
  /// [lightIntensity] instead drives the single Scene-wide
  /// `Scene.directionalLight`, reapplied whenever it changes (see
  /// [didUpdateWidget]) rather than per Body.
  final double roughness;
  final double lightIntensity;
  final double emissiveIntensity;

  /// Stage 23: true while the viewport is in selection mode (as opposed to
  /// the default orbit mode) - [PartScreen] owns the toggle. Per Item 7 of
  /// the brief, this only ever gates the *new* cursor/hover/selection
  /// dispatch added below; it never alters what the existing orbit gesture
  /// handlers (`_handlePointerDown`/`_handlePointerMove`/`_handlePointerEnd`)
  /// do.
  final bool selectionMode;

  /// The currently-selected entities (Item 4/5) - [PartScreen] owns this set
  /// and decides add/remove-toggle semantics in [onSelectionToggle]; this
  /// widget only renders it (see [_syncSelectedEntityNodes]).
  final Set<SelectionEntityRef> selectedEntities;

  /// Placed instances (joined `occurrencePath`s) to highlight as whole components besides [selectedEntities]: what a tree row stands for
  /// (a sub-assembly row: every part inside it, the root row: everything). [selectedEntities] itself keeps the one entity the rest of the
  /// screen works with; an instance already in it is not drawn twice.
  final Set<String> highlightedInstanceKeys;

  /// E2: also highlight the live part's own bodies (the tree's root row stands for everything, and the live part's bodies are not
  /// placed instances, so [highlightedInstanceKeys] cannot name them). Hidden ones ([hiddenBodies]) are ghosted, as any hidden selection.
  final bool highlightOwnBodies;

  /// What is hidden in the live part and so left out of [bodies], [sketchGeometries] and [createPlanes]. Never drawn, hovered or picked as
  /// such: only what of it is selected is drawn, see-through (`hidden_selection.dart`), so a hidden thing picked in the tree can be found
  /// and one hidden while selected no longer looks as if it were still there. A hidden placed instance is in [assemblyInstances] already.
  final List<BodyMeshDto> hiddenBodies;
  final Map<String, SketchGeometry3D> hiddenSketchGeometries;
  final Map<String, ResolvedPlaneGeometry> hiddenCreatePlanes;

  /// The sketch of [hiddenSketchGeometries] whose tree row is selected (a sketch row selects no entity), or null.
  final String? selectedHiddenSketchId;

  /// C4 (#12): what the tree row under the pointer lights. A separate input from [highlightOverride] (Select Other): it dims nothing and
  /// changes no selection. Not drawn while Select Other is open or a component gizmo is being dragged.
  final ValueListenable<ViewportTreeHover?>? treeHover;

  /// C4 (#12): the placed instance (a joined `occurrencePath`) under the pointer changed, or null when none is. Called outside the build, so
  /// the host may set a notifier from it.
  final ValueChanged<String?>? onHoverOccurrenceChanged;

  /// Fired when a tap (Fix 4) commits a non-empty hover hit - the caller
  /// (see [PartScreen]) decides whether this adds or removes the entity
  /// from [selectedEntities] (Item 4's toggle rule).
  final void Function(SelectionEntityRef entity)? onSelectionToggle;

  /// M4: fired just before [onSelectionToggle] for a tap on an occurrence's face / edge / corner, with where it landed: the hit point
  /// local to that occurrence (mm; `null` when the instance is not known here) and the picking ray's direction (world). The mate
  /// panel sends them as `pick_points` / `view_direction`.
  final void Function(SelectionEntityRef entity, MatePickPoint pick)? onSelectionPickPoint;

  /// Desktop input D2: fired at the start of every committed select click,
  /// ahead of [onConstraintOverlayItemTap] / [onSelectionToggle] /
  /// [onClearSelection], with how that click applies: [SelectClick.replace]
  /// for a plain mouse click, [SelectClick.toggle] for Ctrl+click,
  /// [SelectClick.touch] for a touch tap (the caller's own rule). The
  /// caller keeps it for the callbacks that follow.
  final ValueChanged<SelectClick>? onSelectClick;

  /// Desktop input D4: fired when a mouse right click ends without a drag
  /// (the pointer travelled less than the tap slop - a drag pans, D1).
  /// [hit] is what lies under the click (the same hit-test hover runs, at
  /// the click's position), or null over empty space; [globalPosition] is
  /// where the menu goes. Not fired for a middle click, or for a touch.
  final void Function(HoverHit? hit, Offset globalPosition)? onContextMenuRequested;

  /// A right click on one of [constraintOverlayItems]' labels (a dimension, or a linked offset's label: W1b review): its id and where the menu
  /// goes. Checked ahead of [onContextMenuRequested], whose hit-test sees geometry only. Returns whether it took the click; false (a label it
  /// does not handle, such as a relation glyph) falls back to [onContextMenuRequested] with the geometry under the pointer.
  final bool Function(String constraintId, Offset globalPosition)? onConstraintOverlayContextMenu;

  /// Desktop input D5: fired when a mouse middle click ends without a drag - in a sketch tool it ends the chain being drawn, as Enter does.
  final VoidCallback? onMouseMiddleClick;

  /// Presentation mode: the turntable was switched on or off, including by a touch that took the view back.
  final ValueChanged<bool>? onTurntableChanged;

  /// Fired when a tap (Fix 4) commits while the cursor is over empty space -
  /// Item 4's "clears entire selection set" rule.
  final VoidCallback? onClearSelection;

  /// P25 (2D-sketcher feature parity): the 3D-embedded counterpart of
  /// `sketch_canvas.dart`'s own long-press-then-drag marquee-select. Fired
  /// once the marquee gesture ends with a sketch-space bounding [Rect] -
  /// both corners are resolved via [hitTestSketchPlane] against
  /// [sketchPlaneBasis] (this widget's only concept of "the sketch's own 2D
  /// coordinate space" - see [_endMarquee]'s own doc comment for why an
  /// axis-aligned sketch-space bounding box, not a screen-space one, is
  /// what's produced), then converted with [worldPointToSketch] - the
  /// caller (`sketch_screen.dart`) is expected to feed this straight into
  /// [SketchController.selectInRect], the exact method
  /// `sketch_canvas.dart`'s own marquee already uses. Requires
  /// [sketchPlaneBasis] to resolve to anything (a marquee whose corners
  /// both miss the plane fires nothing). Only engages while [selectionMode]
  /// is true.
  ///
  /// Desktop input D2: a mouse box sets [crossing] when dragged right to
  /// left and [additive] when Ctrl is held; a touch marquee sets neither.
  final void Function(Rect sketchRect, {bool crossing, bool additive})? onMarqueeSelect;

  /// Desktop input (mouse drag of a sketch entity): in selection mode over a sketch plane, a left mouse press that
  /// drags past the tap threshold calls [onSketchGrabStart] with the plane point where the press began. A true
  /// answer means an entity was picked up: the pointer's moves then call [onSketchGrabUpdate] with the plane point
  /// under it, and releasing calls [onSketchGrabEnd]. A false answer leaves the press to the box select. A touch
  /// never starts one (it uses drag mode's tap-to-grab).
  final bool Function(vm.Vector3 worldPoint, double? localPixelsPerUnit)? onSketchGrabStart;
  final void Function(vm.Vector3 worldPoint)? onSketchGrabUpdate;
  final VoidCallback? onSketchGrabEnd;

  /// Desktop input D7: a box dragged on empty space outside a sketch picks
  /// what the camera can see inside it (a mouse drag, or a touch tap-hold
  /// then drag). Fired once, on release, with the picked entities: whole
  /// components when placed instances are selectable, otherwise edges (or
  /// faces, vertices or bodies when the selection filter has no edges).
  /// [crossing] is a right-to-left mouse box, [additive] a Ctrl-held one.
  final void Function(List<SelectionEntityRef> entities, {bool crossing, bool additive})? onBoxSelect;

  /// Bug report ("if one body is entirely inside another body, it cannot be
  /// selected" - user-requested SOLIDWORKS-style "Select Other"): fired once
  /// a click-then-click-and-hold gesture (see [PartViewportState]'s own
  /// `_selectOtherHoldTimer` machinery) fires while over existing geometry.
  /// Carries every candidate [hitTestAllCandidates] found at that screen
  /// position, nearest first - the caller ([PartScreen]) owns showing the
  /// disambiguation list and feeding a chosen entity back through
  /// [onSelectionToggle], the same callback every other pick already uses.
  /// Fired with the candidates and the viewport-local point of the gesture (where a popup is anchored).
  ///
  /// X4 (F14): [undoToggle] is the entity the gesture's first tap toggled, which the hold takes back (null for the right-click menu's entry, or
  /// when the tap toggled nothing). The host undoes it and opens the list in one update, so the selection paint goes from the tap's pick
  /// straight to the list (the viewport used to undo through [onSelectionToggle] and open the list in a second call).
  final void Function(List<HoverHit> candidates, Offset anchor, {SelectionEntityRef? undoToggle})? onSelectOtherRequested;

  /// Bug report follow-up: lets [PartScreen]'s Select Other list force a
  /// live 3D highlight on whichever candidate the user is currently
  /// hovering/focusing in that list, independent of any real pointer hover -
  /// consulted by [PartViewportState._syncHoverNode] ahead of the ordinary
  /// [PartViewportState._hoverHit] whenever non-null.
  final SelectionEntityRef? highlightOverride;

  /// Bug report ("Select Other": "when the list is open, all dynamic
  /// highlighting should be off so when the user long presses one of the
  /// list options it's unambiguous"): true for as long as [PartScreen]'s
  /// Select Other sheet is open. [highlightOverride] above is null between
  /// list-row presses (before the first press, and again the instant a
  /// press ends), and [PartViewportState._syncHoverNode] used to fall back
  /// to the ordinary, pointer-driven [PartViewportState._hoverHit] whenever
  /// [highlightOverride] was null - so the *original* tap's own hover
  /// target kept glowing in the background the whole time the sheet was
  /// open, competing with whichever row the user was actually pressing.
  /// Setting this true suppresses that fallback entirely while the sheet is
  /// up, so nothing is highlighted except an explicit [highlightOverride].
  final bool suppressHoverFallback;

  /// True while a non-modal overlay that a viewport tap should only dismiss is open ([PartScreen]'s Select Other panel).
  /// A tap then calls [onClearSelection] (the screen closes the overlay) instead of toggling the hovered entity, and is
  /// not remembered as a "first click" toggle - so a click-then-hold over the viewport while the panel is open opens a new
  /// Select Other list without its hold "undoing" a toggle that never happened (which used to add the entity to the
  /// selection).
  final bool tapDismissesOverlay;

  /// Prompt A2: which entity kinds [_recomputeHover] considers - [PartScreen]
  /// owns this (its View submenu toggles write it, plus any future
  /// push/pop override - see `OverrideStack`), same controlled-widget
  /// pattern [selectionMode] already uses.
  final SelectionFilterState selectionFilter;

  /// A box also picks the bodies of placed parts, when bodies are what it picks. Otherwise only those of the part being edited.
  final bool boxPicksPlacedBodies;

  /// A4: true = perspective; false = orthographic (default). Passed to
  /// [OrbitCamera.isPerspective]; see [OrbitCamera.cameraFor] for the
  /// flutter_scene limitation note.
  final bool isPerspective;

  /// Whether the top-right Reset view button is shown. The sketch screen
  /// turns it off: it has its own Return to Default View in the same corner
  /// (desktop sketcher feedback 2026-10-28, item 1).
  final bool showResetViewButton;

  /// The desktop layout's Visibility button, directly under Reset view (bug report 2026-11-17 item 12: the phone opens the Visibility
  /// panel from the Start button's quick column, which the desktop layout has not got). Null hides it; [anythingHidden] badges it.
  final VoidCallback? onVisibilityPressed;
  final bool anythingHidden;

  /// A3: far clip override from the View menu slider or the recentre auto-fit
  /// result - null means "let the camera's own setZoomBoundsForRadius manage
  /// it" (i.e. on cold start, before the user opens the slider or recentres).
  final double? farClip;

  /// A3: fired by the recentre button's auto-fit computation so [PartScreen]
  /// can update its slider to the new value.
  final void Function(double farClip)? onFarClipChanged;

  /// Prompt G: when non-null, expands a hovered `sketchLine` entity's
  /// highlight from "just this one Line" to every Line/Circle entity
  /// sharing a closed-loop profile with it - the profile-picking flow's
  /// "hover any line in a loop, the whole loop lights up" convenience,
  /// mirroring [PartScreen]'s existing "tap a face, select its whole
  /// boundary edge loop" convenience for Fillet/Chamfer, just at hover time
  /// rather than only on toggle. [PartScreen] owns the actual profile-loop
  /// data (fetched from the Sketch's Profile-detection response) and
  /// resolves the lookup; this widget stays opaque to what a "loop" even is,
  /// same "backend-shaped predicate injected as a callback" pattern
  /// `selection_actions.dart`'s `PointOnLineChecker` already uses. Returns
  /// the full set of `sketchEntityId`s sharing a loop with [sketchEntityId]
  /// (always including it itself), or null to fall back to the ordinary
  /// single-entity hover highlight (every other mode). Only ever consulted
  /// for the *hover* highlight ([_buildEntityHighlightNode] via
  /// [_syncHoverNode]) - the *selected* (picked) highlight already shows
  /// every constituent entity because [PartScreen] adds all of a picked
  /// loop's entities into [selectedEntities] at once (see
  /// [PartScreen._toggleProfileLoop]), needing no expansion here.
  final Set<String>? Function(String sketchFeatureId, String sketchEntityId)? sketchLineLoopGroup;

  /// If set, the [OrbitCamera]'s starting orientation faces this plane
  /// exactly (via [orientationFacingPlane]) instead of [OrbitCamera]'s own
  /// angled default - read once, in [PartViewportState.initState]. Used by
  /// [SketchScreen]'s Orbit View toggle so entering it from the flat 2D
  /// sketch canvas never visibly jumps the camera on entry; the view only
  /// changes once the user actually orbits it themselves.
  final ReferencePlaneKind? initialViewPlane;

  /// Bug fix: the Sketch's own [initialViewPlane]-relative orientation (see
  /// `SketchDto.flip`/`SketchDto.rotationQuarterTurns`) - defaults to the
  /// identity, but a caller entering an oriented Sketch's Orbit View should
  /// pass the real values, or the initial camera facing (and everything
  /// [syncToSketchViewport] frames against) disagrees with how that
  /// Sketch's own geometry is actually embedded.
  final bool initialViewFlip;
  final int initialViewRotationQuarterTurns;

  /// On-device feedback (bug fix): the same starting-orientation role as
  /// [initialViewPlane], generalized to a custom (Feature-anchored) plane -
  /// [initialViewPlane] only ever covers the three fixed [ReferencePlaneKind]s,
  /// which silently left Orbit View unreachable for any Sketch on a custom
  /// Plane (e.g. via "New Sketch on Face"). Already carries
  /// [initialViewFlip]/[initialViewRotationQuarterTurns] baked in (see
  /// [SketchPlaneBasis.oriented]/[SketchPlaneBasis.withOrientation]) - those
  /// two fields are ignored when this is set. Takes precedence over
  /// [initialViewPlane] if somehow both are given, though no caller does.
  final SketchPlaneBasis? initialViewBasis;

  /// New-sketch orientation confirm step (on-device feedback: the indicator
  /// must track the camera live as the user orbits, not just refresh on a
  /// flip/rotate tap) - non-null shows [SketchOrientationIndicator] for
  /// this basis, rendered inside this widget's own [build] (not as an
  /// external overlay in [PartScreen]) specifically so it repaints on every
  /// orbit/pan/zoom-triggered rebuild this State already does for itself,
  /// with no separate camera-change plumbing needed.
  final SketchPlaneBasis? sketchOrientationBasis;

  /// Whether [_ScenePainter] paints the orientation triad (`triad.dart`'s `paintTriad`) in its fixed bottom-left corner. Origin
  /// O3a (owner decision D3, `docs/origin-scope.md`): every tool panel `PartScreen` overlays sits in that corner, so it passes
  /// false while one is open (`PartScreen._anyToolPanelOpen`) and the triad is not painted; the Origin's own point and axes, drawn
  /// at world zero, show the orientation there instead. (It used to follow the origin: `anchorTriadAtOrigin`, deleted.)
  final bool showTriad;

  const PartViewport({
    super.key,
    this.bodies = const [],
    this.assemblyGeometry = const [],
    this.assemblyInstances = const [],
    this.focusedOccurrencePath = const [],
    this.focusWorldTransformMatrix,
    this.focusOccurrenceColorHex,
    this.assemblyInstanceLooks = const {},
    this.primaryLook,
    this.matePreviewMembers = const [],
    this.componentPatternPreviewInstances = const [],
    this.selectedOccurrenceTransform,
    this.selectedOccurrenceBoundingRadius,
    this.componentGizmoCues,
    this.onComponentGizmoDragUpdate,
    this.onComponentGizmoDragStart,
    this.onComponentGizmoDragEnd,
    this.bodiesHidden = false,
    required this.selectedPlane,
    required this.onPlaneTap,
    required this.onBackgroundTap,
    this.sketchGeometries = const {},
    this.framedSketchIds = const {},
    this.activeSketchFeatureId = '',
    this.patternMirrorGhostSegments = const {},
    this.patternMirrorSketchFeatureId = '',
    this.sketchEntityColors = const {},
    this.originWorldPoint,
    this.createPlanes = const {},
    this.resizablePlaneFeatureId,
    this.onPlaneResized,
    this.onCreatePlaneTap,
    this.selectedCreatePlaneFeatureId,
    this.sketchPlaneBasis,
    this.onSketchPlaneTap,
    this.drawCursorMode = false,
    this.spaceCursor,
    this.onDrawCursorMoved,
    this.onDrawCursorCommit,
    this.drawCursorHoverColor,
    this.suppressDrawCursor = false,
    this.drawGhostPolylines = const [],
    this.drawGhostColor,
    this.drawGhostGuidePolylines = const [],
    this.drawAlignmentGuidePolylines = const [],
    this.drawIndicatorMarkers = const [],
    this.profileFillOutlines = const [],
    this.profileBranchMarkers = const [],
    this.constraintOverlayItems = const [],
    this.preferConstraintOverlayHitOnCommit = false,
    this.onConstraintOverlayItemTap,
    this.isDraggingConstraintLabel = false,
    this.onConstraintLabelDragDelta,
    this.onSketchLabelGrabStart,
    this.activeConstraintOverlayItemId,
    this.activeConstraintOverlayItemBuilder,
    this.sketchPlaneSurfaceColourHex = '#F2F2F2',
    this.sketchPlaneSurfaceOpacity = 0.18,
    this.sketchPlaneGridVisible = false,
    this.sketchMidpointPicking = false,
    this.loftSeamHandles = const [],
    this.onLoftSeamChanged,
    this.preferEntityPick = false,
    this.preferEntityPickIncludesFace = false,
    this.preferEntityPickIncludesEdge = true,
    this.preferEntityPickIncludesVertex = true,
    this.preferEntityPickIncludesOtherSketches = false,
    this.preferEntityPickOtherSketchPointsOnly = false,
    this.onSketchEntityTap,
    this.hasEntityNearSketchTap,
    this.sectionPlanes = const [],
    this.showSectionPlanes = true,
    this.activeSectionId,
    this.sectionPlacementActive = false,
    this.onSectionPlacementTap,
    this.sectionPreviewMeshes = const {},
    this.sectionPreviewCutFaceIds = const {},
    this.onSectionGizmoDragUpdate,
    this.onSectionGizmoDragEnd,
    this.isPreviewMesh = false,
    this.previewOverlayBodyId,
    this.previewOverlayMesh,
    this.coarseOverlayMeshes = const {},
    this.transientCoarsePreviewBodies = const [],
    this.previewExtraBodies = const [],
    this.previewChosenBodyIds = const {},
    this.previewExtraEdges = false,
    this.hoverTakes,
    this.dots = const [],
    this.onDotTap,
    this.onTurned,
    this.skippedPreviewBodyIds = const {},
    this.hiddenReferencePlanes = const {},
    this.planesFirst = false,
    this.hiddenOriginItems = const {},
    this.inHandOriginEnabled = false,
    this.renderMode = ViewportRenderMode.shaded,
    this.bgColourHex = ViewPreferences.defaultBgColourHex,
    this.bodyColourHex = ViewPreferences.defaultBodyColourHex,
    this.bodyOpacity = ViewPreferences.defaultBodyOpacity,
    this.appearanceOverride,
    this.soloFocus = false,
    this.assemblyContextOnly = false,
    this.roughness = ScenePreferences.defaultRoughness,
    this.lightIntensity = ScenePreferences.defaultLightIntensity,
    this.emissiveIntensity = ScenePreferences.defaultEmissiveIntensity,
    this.selectionMode = false,
    this.selectedEntities = const {},
    this.highlightedInstanceKeys = const {},
    this.highlightOwnBodies = false,
    this.hiddenBodies = const [],
    this.hiddenSketchGeometries = const {},
    this.hiddenCreatePlanes = const {},
    this.selectedHiddenSketchId,
    this.treeHover,
    this.onHoverOccurrenceChanged,
    this.onSelectionToggle,
    this.onSelectionPickPoint,
    this.onSelectClick,
    this.onContextMenuRequested,
    this.onConstraintOverlayContextMenu,
    this.onTurntableChanged,
    this.onMouseMiddleClick,
    this.onClearSelection,
    this.onMarqueeSelect,
    this.onSketchGrabStart,
    this.onSketchGrabUpdate,
    this.onSketchGrabEnd,
    this.onBoxSelect,
    this.onSelectOtherRequested,
    this.highlightOverride,
    this.suppressHoverFallback = false,
    this.tapDismissesOverlay = false,
    this.selectionFilter = SelectionFilterState.defaults,
    this.boxPicksPlacedBodies = false,
    this.isPerspective = false,
    this.showResetViewButton = true,
    this.onVisibilityPressed,
    this.anythingHidden = false,
    this.farClip,
    this.onFarClipChanged,
    this.sketchLineLoopGroup,
    this.initialViewPlane,
    this.initialViewFlip = false,
    this.initialViewRotationQuarterTurns = 0,
    this.initialViewBasis,
    this.sketchOrientationBasis,
    this.showTriad = true,
  });

  @override
  State<PartViewport> createState() => PartViewportState();
}

class PartViewportState extends State<PartViewport> with TickerProviderStateMixin {
  final OrbitCamera _camera = OrbitCamera();

  /// On-device feedback: test-only window into the camera's real
  /// target/distance, for verifying [syncToSketchViewport]'s actual effect
  /// directly (the ghost-outline/backdrop mismatch investigation needs to
  /// see what the camera really ends up at, not just what the math is
  /// supposed to produce by hand).
  @visibleForTesting
  vm.Vector3 get debugCameraTarget => _camera.target;
  @visibleForTesting
  double get debugCameraDistance => _camera.distance;
  @visibleForTesting
  vm.Quaternion get debugCameraOrientation => _camera.orientation;

  /// Regression test support for the stuck-touch-state bug (on-device
  /// feedback: "orbit stopped working and single finger drag started doing
  /// a strange combination of pan and zoom instead... persisted after
  /// exiting the section tool") - see [_sectionDragPointerId]'s own doc
  /// comment for the bug itself. [debugActiveTouchCount] lets a test
  /// confirm [_activeTouches] never ends up with an orphaned entry;
  /// [debugSectionDragHandle] lets a test confirm a second pointer's
  /// events can't end (or continue) a drag it didn't start;
  /// [debugForceSectionDrag] simulates "a gizmo drag is already in
  /// progress for this pointer" without needing to reproduce the exact
  /// 3D screen-space hit-test a real gizmo grab requires - the bug this
  /// guards against is in the pointer-dispatch gating itself
  /// (`_onPointerMove`/`_onPointerEnd`), not in `hitTestSectionGizmo`, so
  /// a test only needs `_sectionDragHandle`/`_sectionDragPointerId` set
  /// correctly to exercise it.
  @visibleForTesting
  int get debugActiveTouchCount => _activeTouches.length;
  @visibleForTesting
  SectionGizmoHandleKind? get debugSectionDragHandle => _sectionDragHandle;
  @visibleForTesting
  void debugForceSectionDrag(String sectionId, int pointerId) {
    _sectionDragHandle = SectionGizmoHandleKind.translateZ;
    _sectionDragPointerId = pointerId;
    _sectionDragSectionId = sectionId;
  }

  /// Lets a test without a GPU use the viewport as if it had one: everything but the scene's own picture is there.
  @visibleForTesting
  static bool debugWorkWithoutGpu = false;

  @visibleForTesting
  Map<PlaneHandle, Offset> get debugPlaneHandlePlaces => _planeHandlePlaces(_viewportSize);
  @visibleForTesting
  PlaneExtent? get debugPlaneResizeExtent => _planeResize == null ? null : _planeResizeExtent;
  @visibleForTesting
  HoverHit? debugHitAt(Offset at) => _hitAt(at);

  /// Where [point], in the open part's own space, is on the screen.
  @visibleForTesting
  Offset? debugScreenOf(vm.Vector3 point) =>
      worldToScreenFocused(_camera.cameraFor(_viewportSize), _viewportSize, widget.focusWorldTransformMatrix, point);

  /// Assembly support Phase 5: [debugForceSectionDrag]'s component-gizmo
  /// sibling, for the identical stuck-touch-state regression class applied
  /// to this second gizmo.
  @visibleForTesting
  ComponentGizmoHandleKind? get debugComponentGizmoDragHandle => _componentGizmoDragHandle;
  @visibleForTesting
  void debugForceComponentGizmoDrag(int pointerId) {
    _componentGizmoDragHandle = ComponentGizmoHandleKind.translateX;
    _componentGizmoDragPointerId = pointerId;
    _componentGizmoDragStartTransform = widget.selectedOccurrenceTransform ??
        RigidTransformDto(translation: const [0, 0, 0], rotationAxis: const [0, 0, 1], rotationAngleDegrees: 0);
    // Like a real drag start: the dragged component's highlight is hidden.
    setState(() {
      _syncSelectedEntityNodes();
      _syncHoverNode();
    });
  }

  /// Test-only: ends a drag started by [debugForceComponentGizmoDrag] exactly
  /// as a real pointer-up does (minus the [PartViewport.onComponentGizmoDragEnd]
  /// callback).
  @visibleForTesting
  void debugEndComponentGizmoDrag() => setState(_clearComponentGizmoDragState);

  /// Clears the component-gizmo drag fields and rebuilds what the drag
  /// suppressed: the dragged component's highlight is rebuilt once here, at
  /// its final pose, rather than every frame of the drag.
  void _clearComponentGizmoDragState() {
    _componentGizmoDragHandle = null;
    _componentGizmoDragPointerId = null;
    _syncComponentGizmoNode();
    _syncSelectedEntityNodes();
    _syncHoverNode();
  }

  /// `docs/lod-strategy/01-design.md` SS5 chunk 5: test-only window into
  /// which Bodies actually got a real filled-faces [Node] built for them -
  /// lets a test confirm [coarseOverlayMeshes] substitutes a *rendered*
  /// mesh without minting any extra body id, and that
  /// [transientCoarsePreviewBodies] renders into its own separate,
  /// non-overlapping node set (see [debugTransientMeshNodeBodyIds]).
  @visibleForTesting
  Set<String> get debugMeshNodeBodyIds => _meshNodes.keys.toSet();

  /// Test-only windows into the placed-instance render state (assembly lens):
  /// the keys of each instance's filled-face / edge Nodes, and the currently
  /// built selected-faces highlight Node (null when none is on screen) -
  /// compared by identity to tell "rebuilt" from "left stale".
  @visibleForTesting
  Set<String> get debugAssemblyInstanceNodeKeys => _assemblyInstanceNodes.keys.toSet();
  @visibleForTesting
  Set<String> get debugAssemblyInstanceEdgesNodeKeys => _assemblyInstanceEdgesNodes.keys.toSet();
  @visibleForTesting
  Object? get debugSelectedFacesNode => _selectedFacesNode;

  /// The see-through nodes of what is selected and hidden (faces, outlines, lines, points).
  @visibleForTesting
  List<Object> get debugHiddenSelectionNodes => [..._ghostNodes, ..._ghostPolylineNodes];
  @visibleForTesting
  Set<String> get debugCreatePlaneNodeIds => _createPlaneNodes.keys.toSet();

  /// C4: how many nodes light [PartViewport.treeHover] now.
  int get debugTreeHoverNodeCount => _treeHoverNodes.length;

  /// X4 (F4): whether the pointer hover's overlay is on screen, and a way to set the hover hit it draws without a pointer (a test has no ray that
  /// lands on a known face without a GPU's real camera).
  @visibleForTesting
  Object? get debugHoverNode => _hoverNode;
  @visibleForTesting
  void debugSetHoverHit(HoverHit? hit) => setState(() {
        _hoverHit = hit;
        _syncHoverNodeCore();
      });
  @visibleForTesting
  Set<String> get debugTransientMeshNodeBodyIds => _transientMeshNodes.keys.toSet();

  /// Test-only stand-in for a real manual pan gesture (`panByScreenDelta`
  /// needs a live GPU-backed viewport size/ray-cast to behave meaningfully,
  /// which this widget-test harness doesn't have) - moves [OrbitCamera
  /// .target] directly (like [OrbitCamera.panByScreenDelta] itself, not
  /// [OrbitCamera.setTarget] - a real pan never touches [OrbitCamera
  /// .setTarget]'s own `_defaultTarget` side effect), so
  /// [reframeCameraIfStillFollowing]'s "never fight a deliberate user pan"
  /// guard can be exercised without one.
  @visibleForTesting
  void debugPanCameraTarget(vm.Vector3 delta) => _camera.target = _camera.target + delta;

  /// Test-only stand-in for the real one-time auto-frame [_syncMeshNode]/
  /// [_syncAssemblyInstanceNodes] perform once `Scene.initializeStaticResources()`
  /// resolves and [_hasFramedCamera] flips - that resolution needs a real
  /// GPU/Impeller backend this widget-test harness doesn't have (confirmed:
  /// it never resolves here, same as an on-device sandbox with no GPU), so
  /// [_hasFramedCamera]/[_lastAutoFramedTarget] would otherwise never become
  /// testable at all. Sets exactly what a real auto-frame sets, the same
  /// "simulate the internal state directly, not the real trigger for it"
  /// shape [debugForceSectionDrag]/[debugForceComponentGizmoDrag] already
  /// use for their own hard-to-reproduce-in-a-test triggers.
  @visibleForTesting
  void debugMarkFramedAt(vm.Vector3 target) {
    _camera.setTarget(target);
    _hasFramedCamera = true;
    _lastAutoFramedTarget = target;
    _lastAutoFramedGeometry = target;
  }

  /// On-device feedback: "after selecting axis for revolve, 3d viewport
  /// moves and shouldn't" - [_syncMeshNode] used to re-center the camera
  /// target on every single mesh update, not just the first, so any live
  /// feature-preview refresh (Revolve's axis picker debounces a preview
  /// mesh fetch the moment an axis is picked; Extrude/Chamfer/Fillet do the
  /// same on their own inputs) silently snapped the view back to the
  /// updated body's new centre - disorienting mid-edit, and not how any
  /// real CAD tool behaves (auto-framing happens once per part/session;
  /// after that, the camera only moves because the user moved it, or via
  /// an explicit "Reset View" - see [OrbitCamera.reset]). Tracks whether
  /// that one-time auto-frame has already happened for this State's own
  /// lifetime - a genuinely new [PartViewport] (e.g. navigating to a
  /// different Part) gets a fresh [PartViewportState] and so a fresh,
  /// unframed camera, exactly as before this fix.
  bool _hasFramedCamera = false;

  /// The geometry centre [_camera.target] was last set to by an *auto*-frame
  /// (the one-time initial frame [_hasFramedCamera] gates, ["Reset
  /// View"]/[_doRecentre], or [reframeCameraIfStillFollowing] itself) - null
  /// until the first of those has happened. Lets [reframeCameraIfStillFollowing]
  /// tell "the camera is still sitting where auto-framing last put it" apart
  /// from "the user has since panned it somewhere else on purpose", without
  /// which it could not re-centre on later geometry changes (e.g. a Boolean
  /// that moves the model's effective centre well away from where it started)
  /// without also fighting a deliberate user pan - see that method's own doc
  /// comment.
  vm.Vector3? _lastAutoFramedTarget;

  /// Where the middle of the bodies was then ([_followedBounds]). It is not always [_lastAutoFramedTarget]: Fit also shows the 3D sketches.
  vm.Vector3? _lastAutoFramedGeometry;

  /// World-space distance (relative to the current scene radius) below
  /// which [reframeCameraIfStillFollowing] treats [_camera.target] as "the
  /// user hasn't moved it" / a geometry-centre change as "not worth
  /// re-centring for" - relative rather than a fixed absolute epsilon so it
  /// scales sensibly for both a tiny and a very large part.
  static const double _autoFrameFollowRelativeEpsilon = 1e-3;

  /// Null until `flutter_scene`'s static resources (shaders, default
  /// textures) finish loading - [Scene.render] silently skips frames before
  /// that, so nothing is built until this is non-null.
  Scene? _scene;

  /// Prompt A3: one filled-faces [Node] per Body, keyed by
  /// [BodyMeshDto.bodyId] - was a single `Node? _meshNode` before A3's
  /// multi-body `/mesh` response, rebuilt wholesale on every
  /// [_syncMeshNode] call the same way [_planeNodes]/[_sketchNodes] already
  /// rebuild wholesale from their own source maps.
  Map<String, Node> _meshNodes = {};

  /// Assembly support Phase 4: one filled-faces [Node] per placed Occurrence
  /// instance's own Body (`PartViewport.assemblyGeometry`/`assemblyInstances`),
  /// keyed by `'<joined occurrencePath>/<bodyId>'` - rebuilt wholesale by
  /// [_syncAssemblyInstanceNodes] the same "clear, then rebuild" shape
  /// [_meshNodes] itself uses. Always empty for every Part with no
  /// Occurrences at all.
  Map<String, Node> _assemblyInstanceNodes = {};

  /// Sectioning Tool (assembly-testing bug fix: "Section in assembly
  /// doesn't section parts") - [_sectionCutCapNodes]' own placed-instance
  /// sibling, keyed the same `'<joined occurrencePath>/<bodyId>'` way
  /// [_assemblyInstanceNodes] itself is. Always empty unless the accurate
  /// backend section-preview result for a given placed instance both
  /// arrived and actually produced cut faces.
  Map<String, Node> _assemblyInstanceSectionCutCapNodes = {};

  /// Test report item 3: one Node per Body of every ghosted instance of [PartViewport.matePreviewMembers], keyed
  /// `'<joined occurrencePath>/<bodyId>'` - [_assemblyInstanceNodes]' own sibling for the ghost preview, rebuilt wholesale by
  /// [_syncMatePreviewNode] the same "clear, then rebuild" shape. Always empty outside an active New/Edit Mate flow.
  Map<String, Node> _matePreviewNodes = {};

  /// [_matePreviewNodes]' own sibling for [PartViewport.
  /// componentPatternPreviewInstances] - keyed by list index (each entry's
  /// own [ComponentPatternPreviewInstance.partId]/`bodyId` pair isn't
  /// guaranteed unique across several forecast instances of the same
  /// source, unlike [_matePreviewNodes]' single-Part-at-a-time case),
  /// rebuilt wholesale by [_syncComponentPatternPreviewNodes] the same
  /// "clear, then rebuild" shape. Always empty outside an active Pattern
  /// Component flow.
  List<Node> _componentPatternPreviewNodes = [];

  /// Stage 11: the Part's real OCCT edge polylines, one [Node] per Body
  /// (Prompt A3), rendered separately from [_meshNodes]' filled faces -
  /// present whenever [PartViewport.renderMode] has
  /// [ViewportRenderModeX.showsEdges] set, regardless of whether the faces
  /// themselves are also showing.
  Map<String, Node> _edgesNodes = {};

  /// Bug fix (bug report: "on child parts, edges do not appear to render"):
  /// [_edgesNodes]' own placed-instance sibling, built by
  /// [_syncAssemblyInstanceEdgesNode] the same "clear, then rebuild" shape
  /// [_assemblyInstanceNodes] itself uses, keyed by the same
  /// `'<joined occurrencePath>/<bodyId>'` convention. [_syncAssemblyInstanceNodes]
  /// only ever built the filled-faces side of a placed instance
  /// ([buildAssemblyInstanceNode]) - nothing ever built its edge polylines
  /// at all, so a placed instance's edges never rendered regardless of
  /// [PartViewport.renderMode]. Always empty for every Part with no
  /// Occurrences at all.
  Map<String, Node> _assemblyInstanceEdgesNodes = {};

  /// A1: the batched edge nodes of [_edgesNodes] and [_assemblyInstanceEdgesNodes] with what the per-frame update
  /// ([_updateBatchedEdges]) needs: each one's geometry (to set its world-space width) and world-space centre.
  final List<_EdgeEntry> _edgeEntries = [];

  /// A3: whether the view is moving right now (an orbit / pan / zoom / pinch / animation / turntable step happened in
  /// the last [_kViewMovingHold]). Only read to hide edges on large models when the user turned that on.
  bool _viewMoving = false;
  Timer? _viewMovingTimer;
  static const Duration _kViewMovingHold = Duration(milliseconds: 160);

  /// Marks the view as moving; it stops 160 ms after the last call (and repaints with the edges back).
  void _noteViewMoving() {
    if (!ControlsPreferences.hideEdgesWhileMoving) return;
    _viewMoving = true;
    _viewMovingTimer?.cancel();
    _viewMovingTimer = Timer(_kViewMovingHold, () {
      _viewMovingTimer = null;
      if (!mounted) return;
      setState(() => _viewMoving = false);
    });
  }

  /// A2: the batched edge geometry, built once per Part body (and mesh) and shared by every node that draws it. One
  /// cache for the root Part's own bodies, one for placed instances, so each sync's eviction pass is its own.
  final EdgeBatchCache<_EdgeGeom> _rootEdgeCache = EdgeBatchCache<_EdgeGeom>();
  final EdgeBatchCache<_EdgeGeom> _instanceEdgeCache = EdgeBatchCache<_EdgeGeom>();

  /// The same for the faces of the root Part's own bodies: a body whose mesh is the same object as last time (`DocumentApiClient.getPartMesh`)
  /// keeps the geometry already on the GPU, whatever else changed.
  final EdgeBatchCache<UnskinnedGeometry> _rootFaceCache = EdgeBatchCache<UnskinnedGeometry>();

  /// `docs/lod-strategy/01-design.md` SS5 chunk 5: one filled-faces [Node]
  /// per [PartViewport.transientCoarsePreviewBodies] entry, keyed by that
  /// entry's own (synthetic) `body_id` - a separate map from [_meshNodes]
  /// since these Bodies are never part of [PartViewport.bodies] and must
  /// never be mistaken for real, hit-testable geometry.
  Map<String, Node> _transientMeshNodes = {};

  /// The faces of [PartViewport.previewExtraBodies]: a frame of many members changes a few of them at a time.
  final EdgeBatchCache<UnskinnedGeometry> _previewFaceCache = EdgeBatchCache<UnskinnedGeometry>();
  Map<ReferencePlaneKind, Node> _planeNodes = {};
  Map<String, Node> _sketchNodes = {};
  Map<String, Node> _createPlaneNodes = {};

  /// Sectioning Tool - mirrors [_createPlaneNodes]'s own "one Node per
  /// entry, rebuilt wholesale" shape: one bounded quad per
  /// [PartViewport.sectionPlanes] entry, keyed by [SectionPlane.id].
  Map<String, Node> _sectionQuadNodes = {};

  /// The single active section's own gizmo Node (never more than one at a
  /// time - only the section [PartViewport.activeSectionId] names ever
  /// shows a gizmo), or null while nothing is being edited.
  Node? _sectionGizmoNode;

  /// Sectioning Tool: the accurate backend result's own cut-cap faces get a
  /// second, distinctly-colored [Node] per Body alongside that Body's own
  /// entry in [_meshNodes] - see [_applySectionToMesh]/[splitMeshByCutFaces].
  Map<String, Node> _sectionCutCapNodes = {};

  /// Sectioning Tool - which gizmo handle (if any) is currently being
  /// dragged, and the state a drag needs across pointer-move calls. Null
  /// [_sectionDragHandle] means no drag in progress; every other
  /// `_sectionDrag*` field is only meaningful while it's non-null, and is
  /// simply left stale (never read) between drags rather than reset to
  /// null, mirroring this file's own [_hoverHit]-style "guarded by its own
  /// sibling flag" convention.
  SectionGizmoHandleKind? _sectionDragHandle;
  String? _sectionDragSectionId;
  vm.Vector3? _sectionDragStartOrigin;
  vm.Vector3? _sectionDragStartNormal;

  /// The pointer id that started the current section-gizmo drag - bug fix
  /// (on-device feedback: "orbit stopped working and single finger drag
  /// started doing a strange combination of pan and zoom instead... This
  /// persisted after exiting the section tool"): [_onPointerMove]/
  /// [_onPointerEnd]'s own `_sectionDragHandle != null` gates previously
  /// matched *any* pointer's event, not just the one that started the
  /// drag. A second finger touching down mid-drag got added to
  /// [_activeTouches] normally (it doesn't hit the gizmo), but if it
  /// lifted before the drag-owning finger, its up-event was swallowed by
  /// the section-drag-end branch - which cleared [_sectionDragHandle] but
  /// never called `_activeTouches.remove` for that finger, permanently
  /// orphaning its entry (that pointer id fires no further events). From
  /// then on `_handlePointerMove` always saw `_activeTouches.length >= 2`
  /// and routed every subsequent single-finger drag into
  /// [_applyPinchPan] instead of orbit - a plain mutable field, so it
  /// survived `setState`/tool-exit and only cleared when this whole State
  /// was disposed and recreated (matching "starting a new part resolved
  /// it" exactly). Gating on this field too means an unrelated pointer's
  /// events now correctly fall through to the normal handling that
  /// maintains [_activeTouches] itself.
  int? _sectionDragPointerId;

  /// Translate-handle drag only: the fixed world-space axis direction (a
  /// snapshot of the gizmo's own basis at drag-start, so the constrained
  /// line a translate handle drags along never itself moves mid-drag even
  /// though the plane's normal - which the basis is derived from - might if
  /// a rotate handle were somehow dragged first) and the ray's own closest
  /// point on that axis line at drag-start (see [closestPointOnLineToRay]) -
  /// together let every later pointer-move compute a pure delta along the
  /// axis without needing to re-derive the start state each time.
  vm.Vector3? _sectionDragAxis;
  vm.Vector3? _sectionDragStartPointOnAxis;

  /// Rotate-handle drag only: the fixed rotation axis and the in-plane
  /// (reference, perpendicular) axis pair [angleOnRotationPlane] measures
  /// against, all frozen at drag-start for the same reason
  /// [_sectionDragAxis] is, plus the angle the drag started at - every
  /// later pointer-move's own angle minus this is the total rotation to
  /// apply to [_sectionDragStartNormal], never an incremental per-frame
  /// delta (which would accumulate floating-point drift over a long drag).
  vm.Vector3? _sectionDragRotationAxis;
  vm.Vector3? _sectionDragRefAxis;
  vm.Vector3? _sectionDragPerpAxis;
  double? _sectionDragStartAngle;

  /// Bug fix ("the red and green [rotation rings] switch colours during
  /// rotation") - [_sectionDragStartBasis] is the gizmo's whole (x, y, z)
  /// basis frozen at rotate-drag-start (same moment [_sectionDragRotationAxis]
  /// etc. are frozen, just kept whole here rather than relabeled per-handle);
  /// [_sectionDragRenderBasis] is [_updateSectionGizmoDrag]'s own live
  /// re-rotation of it (by the same incremental angle already applied to
  /// [_sectionDragStartNormal]), recomputed on every pointer-move and
  /// consumed by [_syncSectionNodes] as [buildSectionGizmoNode]'s own
  /// `basisOverride` - see that parameter's doc comment for why rendering
  /// needs this instead of letting [buildSectionGizmoNode] re-derive a basis
  /// from the live (mid-drag) normal itself every frame.
  SectionGizmoBasis? _sectionDragStartBasis;
  SectionGizmoBasis? _sectionDragRenderBasis;

  /// Assembly support Phase 5 (`docs/assembly-scope.md` §3): the selected
  /// component's own Move/Rotate gizmo Node - mirrors [_sectionGizmoNode]'s
  /// identical "single optional Node, null while nothing to show" shape.
  Node? _componentGizmoNode;

  /// Assembly support Phase 5 - the component-gizmo sibling of every
  /// `_sectionDrag*` field just above, same "null [_componentGizmoDragHandle]
  /// means no drag in progress, every other field is stale-but-unread
  /// between drags" convention. [_componentGizmoDragStartTransform] is the
  /// exact [PartViewport.selectedOccurrenceTransform] value frozen the
  /// instant the drag began - [_updateComponentGizmoDrag] always composes
  /// its own delta onto *this*, never onto the (possibly already-live-
  /// updated) current prop, for the identical "absolute delta from drag
  /// start, no per-frame accumulation" reason [_sectionDragStartNormal]
  /// itself is frozen rather than read fresh each move.
  ComponentGizmoHandleKind? _componentGizmoDragHandle;
  int? _componentGizmoDragPointerId;
  RigidTransformDto? _componentGizmoDragStartTransform;
  vm.Vector3? _componentGizmoDragStartOrigin;
  vm.Vector3? _componentGizmoDragAxis;
  vm.Vector3? _componentGizmoDragStartPointOnAxis;
  vm.Vector3? _componentGizmoDragRotationAxis;
  vm.Vector3? _componentGizmoDragRefAxis;
  vm.Vector3? _componentGizmoDragPerpAxis;
  double? _componentGizmoDragStartAngle;
  // S8: a re-pivoted rotate ring turns about the screw axis through this point; the in-plane handle's plane.
  vm.Vector3? _componentGizmoDragPivot;
  vm.Vector3? _componentGizmoDragPlaneNormal;
  vm.Vector3? _componentGizmoDragStartPlanePoint;

  /// P8/P9: unlike [_planeNodes]/[_sketchNodes]/[_createPlaneNodes], never
  /// more than one of each at a time - there's only ever one active Sketch
  /// plane in the embedded view.
  Node? _sketchPlaneSurfaceNode;
  Node? _sketchPlaneGridNode;

  /// P17: the live draw-cursor ghost preview - mirrors
  /// [_sketchPlaneGridNode]'s "single optional Node" shape, but rebuilt on
  /// every [PartViewport.drawGhostPolylines] change (i.e. every cursor
  /// move while draw-cursor mode is active), not just when the plane basis
  /// itself changes.
  Node? _drawGhostNode;

  /// P20 follow-up: mirrors [_drawGhostNode] for
  /// [PartViewport.drawGhostGuidePolylines].
  Node? _drawGhostGuideNode;

  /// Mirrors [_drawGhostGuideNode] for [PartViewport.drawAlignmentGuidePolylines].
  Node? _drawAlignmentGuideNode;

  /// P20 follow-up: mirrors [_drawGhostNode] for
  /// [PartViewport.drawIndicatorMarkers].
  Node? _drawIndicatorsNode;

  /// P31: mirrors [_drawIndicatorsNode]'s "single optional Node" shape for
  /// [PartViewport.profileFillOutlines]/[PartViewport.profileBranchMarkers].
  Node? _profileFillNode;
  Node? _profileBranchMarkersNode;

  /// Set if GPU/scene setup throws - without this, that failure would only
  /// ever reach the console (it happens inside an unawaited Future), leaving
  /// [build] stuck showing its loading spinner forever with no way for
  /// anyone looking at the screen to tell something went wrong.
  String? _error;

  /// Set when `Scene.initializeStaticResources()` fails (no usable GPU).
  String? _gpuUnavailable;

  /// Live touch pointers by id, for pinch-zoom/two-finger-pan - same
  /// approach as [SketchCanvas]'s `_activeTouches`.
  final Map<int, Offset> _activeTouches = {};

  /// The kind of the last pointer seen (down, move or hover). While it's a
  /// mouse the painted crosshairs are skipped and the system cursor shows
  /// instead (see [_viewportMouseCursor]) - otherwise the two sit on top of
  /// each other. A touch brings the painted crosshair back.
  PointerDeviceKind? _lastPointerKind;

  /// The mouse pointer currently dragging the view with the middle or
  /// right button ([isMouseNavPress]), whatever mode the viewport is in -
  /// see `mouse_navigation.dart`. Its press, moves and release never reach
  /// the select/draw/orbit handlers, so a right click never commits a
  /// selection and a middle drag orbits even in selection mode.
  int? _mouseNavPointer;

  /// Where [_mouseNavPointer] was pressed - the point a Shift+middle drag
  /// zooms toward.
  Offset? _mouseNavAnchor;

  /// Desktop input D4: whether [_mouseNavPointer] is a right-button press
  /// (the only one that can end in a context menu), and how far it has
  /// travelled - under the tap slop at release it is a click, not a pan.
  bool _mouseNavIsSecondary = false;
  bool _mouseNavIsMiddle = false;
  double _mouseNavTravel = 0;

  /// What [_mouseNavPointer]'s drag last did, for [_viewportMouseCursor].
  MouseNavAction? _mouseNavAction;

  /// Desktop input D2: the world point a middle drag orbits about - the
  /// geometry under the press (SOLIDWORKS' rotate-about-entity), or null
  /// over empty space, which orbits about the camera target as before.
  vm.Vector3? _orbitPivot;

  /// The persistent rotation pivot a tap on the model sets in orbit mode (world space; `null` = orbit about the view
  /// target as before). Separate from the per-drag [_orbitPivot] a middle mouse drag uses, which keeps priority while it
  /// is active. Cleared by a tap on empty space, Reset view / Zoom to Fit, a change of the bodies, and entering a sketch.
  vm.Vector3? _touchPivot;

  /// The body [_touchPivot] was picked on, if it was one: see [previewGone].
  String? _touchPivotBodyId;

  /// The rotation pivot, if one is set (see [_touchPivot]).
  vm.Vector3? get rotationPivot => _touchPivot;

  /// Sets the rotation pivot at [point] (a world point, [on] a body), or clears it with null.
  void setRotationPivot(vm.Vector3? point, {String? on}) => setState(() {
        _touchPivot = point;
        _touchPivotBodyId = on;
      });

  /// Clears the rotation pivot: the view orbits about its target again.
  void clearRotationPivot() => setRotationPivot(null);

  /// Whether [setRotationPivotAtGlobal] finds something at [globalPosition].
  bool hasRotationPivotAt(Offset globalPosition) {
    final box = context.findRenderObject();
    return box is RenderBox && !_viewportSize.isEmpty && _orbitPivotHitAt(box.globalToLocal(globalPosition)) != null;
  }

  /// Sets the pivot at the model point under [globalPosition] ("Rotate about here" in the context menu). False when
  /// nothing is under it.
  bool setRotationPivotAtGlobal(Offset globalPosition) {
    final box = context.findRenderObject();
    if (box is! RenderBox) return false;
    final hit = _orbitPivotHitAt(box.globalToLocal(globalPosition));
    if (hit == null) return false;
    setRotationPivot(hit.point, on: hit.bodyId);
    return true;
  }

  final Turntable _turntable = Turntable();
  Timer? _turntableTimer;

  /// Whether the turntable (a slow constant orbit about the pivot, or the view target) is running.
  bool get turntableOn => _turntable.running;

  /// Starts or stops the turntable. A touch on the viewport stops it too ([onTurntableChanged] hears either).
  void setTurntable(bool on) {
    if (on == _turntable.running) return;
    if (on) {
      _turntable.start();
      _turntableTimer = Timer.periodic(const Duration(milliseconds: 16), (_) {
        if (!mounted) return;
        setState(() {
          _noteViewMoving();
          _turntable.tick(_camera, pivot: _touchPivot);
          _resyncCameraDependentOverlays();
        });
      });
    } else {
      _turntable.stop();
      _turntableTimer?.cancel();
      _turntableTimer = null;
    }
    widget.onTurntableChanged?.call(on);
  }

  /// One orbit step of [dx] / [dy] pixels: about the rotation pivot when one is set, else about the view target.
  void _orbitBy(double dx, double dy) {
    _stopFit();
    _noteViewMoving();
    final pivot = _touchPivot;
    if (pivot == null && !_turnsAboutSpace) _turnAboutSpace();
    _turnsAboutSpace = true;
    if (pivot != null) {
      _camera.orbitAboutPointByScreenDelta(dx, dy, pivot);
    } else {
      _camera.orbitByScreenDelta(dx, dy);
    }
  }

  /// Desktop input D2: a middle double-click fits the view.
  final MiddleDoubleClickDetector _middleDoubleClick = MiddleDoubleClickDetector();

  /// Desktop input D2: a left mouse press on empty space in selection mode,
  /// waiting to see whether it drags - past the tap threshold it becomes a
  /// box select straight away (no long-press hold; that's for touch).
  Offset? _mouseMarqueeDownScreen;

  /// A left mouse press in selection mode over a sketch plane, waiting to see whether it drags an entity (see
  /// [PartViewport.onSketchGrabStart]); [_mouseGrabActive] once one is picked up.
  Offset? _mouseGrabDownScreen;
  bool _mouseGrabActive = false;

  /// Whether the active marquee was started by a mouse - only then does its
  /// direction pick window or crossing, and Ctrl add.
  bool _marqueeByMouse = false;

  bool get _marqueeCrossing {
    final anchor = _marqueeDownScreen;
    final current = _marqueeCurrentScreen;
    return _marqueeByMouse && anchor != null && current != null && current.dx < anchor.dx;
  }

  bool get _mouseDriven => _lastPointerKind == PointerDeviceKind.mouse;

  @visibleForTesting
  bool get debugMouseDriven => _mouseDriven;

  /// The viewport's current size, refreshed every build - needed by
  /// [_handleTap] to build a [PerspectiveCamera.screenPointToRay] ray, which
  /// only ever runs later, from a pointer-up callback that has no [Size] of
  /// its own.
  Size _viewportSize = Size.zero;

  /// Cumulative pointer travel (pixels) since the current gesture's first
  /// pointer-down - mirrors [SketchCanvas]'s `_singleTouchTravel`, used the
  /// same way to tell a tap (plane selection) apart from an orbit/pan drag.
  double _gestureTravel = 0;

  /// Set once a second touch has joined the current gesture, so the tail end
  /// of a pinch (fingers lifting one by one) is never mistaken for a tap.
  bool _hadMultiTouch = false;

  static const double _tapTravelThreshold = 10.0;

  /// Fix 4: cumulative pointer travel since the current gesture's
  /// pointer-down, *while in selection mode* - the selection-mode
  /// equivalent of [_gestureTravel], kept as its own field rather than
  /// reusing [_gestureTravel] so this never interacts with the orbit
  /// handlers' own tap/drag bookkeeping (which only ever runs when selection
  /// mode is off). A gesture that stays under [_tapTravelThreshold] commits
  /// the current hover via [_commitSelection]; one that exceeds it was a
  /// cursor drag, not a tap.
  double _selectionGestureTravel = 0;

  /// P16: the draw cursor's own tap/drag travel tracker - the
  /// [PartViewport.drawCursorMode] equivalent of [_selectionGestureTravel],
  /// kept separate for the same reason that field is kept separate from
  /// [_gestureTravel].
  double _drawCursorGestureTravel = 0;

  /// P25 (2D-sketcher feature parity): mirrors `sketch_canvas.dart`'s own
  /// `_longPressDuration` - how long a stationary press on empty space (see
  /// [_maybeStartMarqueeLongPress]) must hold before growing into a marquee
  /// drag, distinguishing it from an ordinary cursor-drag.
  static const Duration _marqueeLongPressDuration = Duration(milliseconds: 500);

  /// P25: the pending long-press timer, non-null only between a qualifying
  /// pointer-down and either it firing (-> [_marqueeActive]) or being
  /// cancelled (too much travel, or the pointer lifting first).
  Timer? _marqueeLongPressTimer;

  /// P25: the screen position the pending long-press (or, once it fires,
  /// the active marquee) started at - one corner of the eventual marquee
  /// rect, mirroring `sketch_canvas.dart`'s own `_longPressDownScreen`.
  Offset? _marqueeDownScreen;

  /// P25: true once the long-press has fired and the gesture has committed
  /// to being a marquee drag - [_onPointerMove]/[_onPointerEnd]'s own
  /// selectionMode branches divert entirely to marquee handling while this
  /// is true, mirroring `sketch_canvas.dart`'s own `_marqueeActive`.
  bool _marqueeActive = false;

  /// P25: the live other corner of the marquee rect while [_marqueeActive] -
  /// null only in the instant between the long-press firing and the first
  /// subsequent pointer-move.
  Offset? _marqueeCurrentScreen;

  /// Bug report ("if one body is entirely inside another body, it cannot be
  /// selected"): "Select Other" is triggered by click, then click-and-hold
  /// (a second pointer-down shortly after the first tap's pointer-up, then
  /// held rather than released) - mirrors [_marqueeLongPressDuration]'s own
  /// "hold this long to escalate a tap into something else" shape, reusing
  /// its value.
  static const Duration _selectOtherHoldDuration = _marqueeLongPressDuration;

  /// How soon after a first tap's pointer-up a second pointer-down must
  /// land to count as "the second click" of the click-then-click-and-hold
  /// gesture rather than an unrelated new tap - loosely matches typical
  /// platform double-tap timing tolerances.
  ///
  /// On-device feedback ("double tap+hold seems to trigger single
  /// tap+hold which starts a selection box"): deliberately timing-only, no
  /// screen-position check - see [_isSecondClickOfSelectOtherGesture]'s own
  /// doc comment for why comparing tap positions was the actual bug.
  static const Duration _selectOtherDoubleClickWindow = Duration(milliseconds: 350);

  /// The most recent qualifying tap's release time - null once too much
  /// time (or a non-tap gesture) has passed, so a later pointer-down is
  /// never mistaken for "the second click" of a stale tap.
  DateTime? _lastTapUpTime;

  /// Bug report ("Select Other": "the first tap in the double tap and hold
  /// sequence appears to register as a tap and selects or deselects an
  /// entity - this should not happen in case the user is building a
  /// selection stack"): rather than delaying every tap's commit to see
  /// whether a hold follows (adding latency to the overwhelmingly common
  /// case, a plain single tap), the first tap still commits immediately as
  /// before - this just remembers *what* it toggled, so [_fireSelectOther]
  /// can undo exactly that toggle if this same gesture turns out to be a
  /// click-then-hold after all. Null whenever the most recent tap didn't
  /// go through [_commitSelection]'s own toggle branch (nothing to undo),
  /// or once that undo has already happened.
  SelectionEntityRef? _lastTapToggledEntity;

  /// The pending Select Other hold timer, non-null only between a
  /// qualifying second pointer-down and either it firing or being cancelled
  /// (too much travel, or the pointer lifting first) - mirrors
  /// [_marqueeLongPressTimer]'s own lifecycle exactly.
  Timer? _selectOtherHoldTimer;
  Offset? _selectOtherDownScreen;

  /// True for the remainder of the current gesture once the hold timer has
  /// actually fired - suppresses the ordinary tap-commit in [_onPointerEnd]
  /// when that same pointer finally lifts, so opening the Select Other list
  /// never also toggles a normal selection.
  bool _selectOtherFired = false;

  /// Stage 23 Item 2: the cursor's current screen position while
  /// [PartViewport.selectionMode] is true - null whenever selection mode is
  /// off (so the crosshair overlay in [build] hides entirely) or before the
  /// first `didUpdateWidget` entry into selection mode has had a chance to
  /// set it to the viewport centre.
  ///
  /// P43/P44 bug fix (on-device feedback: toggling the drag-mode FAB, or
  /// entering any tool, made the cursor visibly jump - "the cursor should
  /// not appear to change location to the user"): this used to be two
  /// separate fields, one for [PartViewport.selectionMode] and one for
  /// [PartViewport.drawCursorMode] (P16's own `_drawCursorPosition`) - since
  /// the two modes are always mutually exclusive (never both true at once;
  /// see [PartViewport.drawCursorMode]'s own doc comment for the full
  /// mode table), a *fresh-looking* jump was unavoidable with two separate
  /// fields no matter how carefully `didUpdateWidget` tried to hand a
  /// position across between them (a fallback chain between two stale
  /// values is still a jump the moment either value goes stale) - merged
  /// into this one field instead, so there is nothing to hand across at
  /// all: whichever mode is active just keeps reading/writing the same
  /// position the other one already left it at.
  ///
  /// Bug fix (on-device feedback: "when the cursor hits the edge of the
  /// screen the user can no longer move the entity that is grabbed"): this
  /// is the *logical* position - every write below (delta-accumulating
  /// touch drag included) now leaves it unclamped, so it keeps accumulating
  /// past the viewport's edge exactly like a real, un-hidden OS cursor
  /// would if it could keep moving off-screen. [_recomputeHover]/
  /// [_recomputeDrawCursor] (and every other ray-cast/drag-math site that
  /// reads this field directly) deliberately keep using this raw value, not
  /// [_displayCursorPosition] - `Camera.screenPointToRay` is a plain NDC
  /// unprojection with no dependency on the point being inside the
  /// viewport rectangle, so a hit-test/drag delta computed from a position
  /// past the edge is exactly as valid as one from inside it. Previously
  /// this field was clamped on every write (the same clamp
  /// [_displayCursorPosition] now applies only for painting), which pinned
  /// the ray-cast to the boundary the instant the cursor reached it -
  /// freezing whatever was being dragged even as the user's pointer/finger
  /// kept moving, since a clamped position stops changing (and so produces
  /// zero further delta) the moment it saturates.
  Offset? _cursorPosition;

  /// The crosshair's own on-screen position - [_cursorPosition] clamped
  /// into the visible viewport rectangle, purely for painting
  /// [_CursorCrosshairPainter]. See [_cursorPosition]'s own doc comment for
  /// why hit-testing/drag-math must never read this instead: only the
  /// crosshair itself needs to stay visually pinned at the edge rather than
  /// travel off-screen with the logical position.
  Offset? get _displayCursorPosition {
    final position = _cursorPosition;
    return position == null ? null : _clampToViewport(position);
  }

  /// P16: the draw cursor's current resolved hit on
  /// [PartViewport.sketchPlaneBasis] (via [hitTestSketchPlane]) - null if the
  /// cursor isn't over the plane, or [PartViewport.sketchPlaneBasis] itself
  /// is unset. The [HoverHit]-equivalent ground truth [_commitDrawCursor]
  /// commits and [PartViewport.onDrawCursorMoved] streams to the caller.
  vm.Vector3? _drawCursorWorldHit;

  /// Stage 23 Item 3: the nearest face/edge/vertex to [_cursorPosition],
  /// recomputed every time the cursor moves - null if nothing in
  /// [PartViewport.mesh] is within hit range and the cursor isn't over any
  /// face either.
  HoverHit? _hoverHit;

  /// Ticks when the selection cursor moves, which repaints the crosshair alone. Rebuilding the viewport for it would render the whole 3D
  /// scene again for every pointer event, the slowest thing there is on a big assembly.
  final ValueNotifier<int> _cursorMoves = ValueNotifier<int>(0);

  /// Whether [_cursorPosition] moved since [_hoverHit] was computed ([_moveSelectionCursor]), and whether a frame is already due to do it.
  bool _hoverStale = false;
  bool _hoverRefreshScheduled = false;

  /// Whether the widget was handed anything new since [_hoverNode] was built. The highlight is made from its geometry (bodies, sketches,
  /// planes, loop groups), so the next cursor move then rebuilds it even over the same entity.
  bool _hoverNodeStale = false;

  /// When finding and lighting what is under the cursor takes longer than [_slowHover], the next time waits three times as long as it took
  /// ([_hoverPause]): on a model too big to light live the highlight lags and the cursor stays free. One quick refresh makes it live again.
  static const Duration _slowHover = Duration(milliseconds: 16);
  Duration _hoverPause = Duration.zero;
  Timer? _hoverPauseTimer;

  /// How far (logical pixels) a single pointer-move event's `delta` moves
  /// [_cursorPosition] - less than 1:1 per Item 2's "sensitivity-scaled, not
  /// 1:1" requirement, so a full-viewport drag doesn't blow straight past
  /// the model.
  static const double _cursorDragSensitivity = 0.6;

  Node? _hoverNode;

  /// C4: the nodes lighting [PartViewport.treeHover], and the hover [PartViewport.onHoverOccurrenceChanged] last reported.
  final List<Node> _treeHoverNodes = [];
  String? _reportedHoverOccurrence;

  /// C4: whether a mouse is over the viewport. A hover hit outlives the pointer (it is only cleared by moving over empty space), so the
  /// tree's row marking follows this too: leaving the viewport reports no hover.
  bool _pointerOverViewport = false;

  /// X4 (C10-4): where the pointer was when it last left the viewport (null when it never moved over it), to tell on re-entry whether the
  /// kept hover hit is still under it.
  Offset? _pointerExitedAt;
  Node? _selectedFacesNode;

  /// The ghosts of what is selected and hidden (`hidden_selection.dart`), rebuilt with the selected nodes. The polyline ones also need the
  /// painter's per-frame `updateForCamera`.
  final List<Node> _ghostNodes = [];
  final List<Node> _ghostPolylineNodes = [];

  /// Each ghosted mesh's geometry in the mesh's own space, so a hidden component dragged by the gizmo only moves nodes. Holds just the
  /// meshes ghosted now.
  Map<MeshDto, _GhostGeom> _ghostGeometry = Map.identity();
  Node? _selectedEdgesNode;
  Node? _selectedVerticesNode;
  // On-device feedback ("dynamic highlight is not showing up on sketch
  // entities behind a body"): the active-Sketch counterparts of
  // [_selectedEdgesNode]/[_selectedVerticesNode] above, built with
  // [AlwaysOnTopMaterial] (via [buildMeshEdgesNode]/[buildVertexMarkersNode]'s
  // `alwaysOnTop`) so a *selected* (not just hovered) sketch entity stays
  // visible over a Body too - see [_syncSelectedEntityNodes].
  Node? _selectedActiveSketchEdgesNode;
  Node? _selectedActiveSketchVerticesNode;

  static final vm.Vector4 _hoverColor = vector4FromHex('#FFC107', opacity: 0.55);
  static final vm.Vector4 _selectedColor = vector4FromHex('#2196F3', opacity: 0.85);

  /// On-device feedback ("when a face is selected, it isn't clear it's
  /// selected - the colour change should be higher contrast or brighter"):
  /// a selected Face used to share [_selectedColor] with a selected
  /// Vertex - kept that one unchanged (still used for vertices, see
  /// [_syncSelectedEntitiesNode]'s own vertex branch) and gave Face its
  /// own, brighter/more saturated palette instead, so this fix can't
  /// accidentally wash out vertex-selection contrast the same complaint
  /// wasn't about.
  ///
  /// P53 on-device feedback round 2 ("that's not what I meant [by 'glow'].
  /// a better description is 'lit up'. I think the problem was that the
  /// selected face colour was very similar to the body colour I had
  /// selected"): a pulsing-brightness animation (this field's own first
  /// draft) was the wrong fix entirely - the actual complaint was a plain
  /// contrast failure against whatever [PartViewport.bodyColourHex] the
  /// user has set, not a lack of motion. A single fixed highlight color
  /// (this field's very first version, `#2979FF`) can never guarantee
  /// contrast against an arbitrary user-chosen Body Colour - so this picks,
  /// fresh in [_syncSelectedEntityNodes] every time the selection changes,
  /// whichever of a small palette of mutually well-separated, highly
  /// saturated "signal" colors is furthest (by RGB distance - see
  /// [_highContrastFaceHighlightColor]) from the *current* body color,
  /// rather than a single hardcoded constant.
  vm.Vector4 _highContrastFaceHighlightColor() =>
      highContrastColorFrom(
        kFaceHighlightPalette,
        vector4FromHex(widget.appearanceOverride?.colourHex ?? widget.bodyColourHex),
      );

  /// Darker than [_selectedColor] so a selected edge reads as visually
  /// distinct from a selected face's tint - Material Blue 900.
  static final vm.Vector4 _selectedEdgeColor = vector4FromHex('#0D47A1', opacity: 0.85);

  @override
  void initState() {
    super.initState();
    widget.treeHover?.addListener(_onTreeHoverChanged);
    // A4: set initial projection mode from widget.
    _camera.isPerspective = widget.isPerspective;
    // A3: apply any initial far clip override; if null, setZoomBoundsForRadius
    // will manage it once the first mesh loads.
    if (widget.farClip != null) {
      _camera.farClip = widget.farClip!;
      _camera.nearClip = kDefaultNearClip;
    }
    // Orbit View entry fix: start facing the given plane exactly, rather
    // than OrbitCamera's own angled default - see [PartViewport.initialViewPlane]/
    // [PartViewport.initialViewBasis].
    final initialViewBasis = widget.initialViewBasis;
    if (initialViewBasis != null) {
      _camera.orientation = orientationFacingBasis(initialViewBasis);
    } else if (widget.initialViewPlane != null) {
      _camera.orientation = orientationFacingPlane(
        widget.initialViewPlane!,
        flip: widget.initialViewFlip,
        rotationQuarterTurns: widget.initialViewRotationQuarterTurns,
      );
    }
    debugPrint('[PartViewport] Scene.initializeStaticResources()...');
    Scene.initializeStaticResources().then((_) {
      debugPrint('[PartViewport] Scene.initializeStaticResources() done');
      // RenderDebug: if this device's Impeller backend can't report a real
      // combined depth+stencil format (defaultDepthStencilFormat reads as
      // PixelFormat.unknown, or MSAA support reads false where the device
      // should support it), depth testing may not actually be functioning
      // at all - which would explain a *constant* (not glancing-angle,
      // not selection-specific) failure to occlude hidden edges/faces
      // behind opaque geometry, a fundamentally different bug class from
      // everything investigated in this file's edge/highlight code so far.
      try {
        // Deliberately `print`, not `debugPrint`: this line fires once at
        // startup, but the rest of this file fires debugPrint on every
        // pointer move/frame sync, which floods debugPrint's default
        // throttled buffer (debugPrintThrottled) and can bury or indefinitely
        // delay a one-time line behind that backlog. `print` bypasses that
        // throttling entirely so this can't get lost in logcat capture.
        // ignore: avoid_print
        print(
          '[PartViewport][RenderDebug] GPU: defaultColorFormat=${gpu.gpuContext.defaultColorFormat} '
          'defaultStencilFormat=${gpu.gpuContext.defaultStencilFormat} '
          'defaultDepthStencilFormat=${gpu.gpuContext.defaultDepthStencilFormat} '
          'doesSupportOffscreenMSAA=${gpu.gpuContext.doesSupportOffscreenMSAA}',
        );
      } catch (error) {
        // ignore: avoid_print
        print('[PartViewport][RenderDebug] GPU capability query failed: $error');
      }
      if (!mounted) return;
      setState(() {
        _scene = Scene()
          // flutter_scene 0.24 defaults, switched off so the 3D view behaves as before:
          // reversedDepth stays false: the NormalDepth*Material classes hard-code
          // CompareFunction.lessEqual, which is wrong under reversed depth (Metal).
          ..reversedDepth = false
          // debugCheckCoplanarOverlaps stays false: a CAD scene is full of intended
          // coplanar surfaces (sketches on faces, reference planes), so it is noise.
          ..debugCheckCoplanarOverlaps = false
          // DIAGNOSTIC: on-device testing shows hidden edges/faces bleeding
          // through opaque bodies even after both were switched to
          // AlphaMode.opaque (see mesh_geometry.dart's doc comments on
          // buildMeshEdgesNode/buildHighlightFacesNode) - ruling out
          // "translucent pass only" as the cause, since opaque-vs-opaque
          // across separate Nodes is now failing too. MSAA's offscreen
          // depth-resolve step is a known category of Android GPU driver
          // bug for exactly this symptom (a resolved/multisampled depth
          // buffer not correctly available to later draws in the same
          // pass) - forcing it off here tests that theory directly. Revert
          // if this doesn't help; `Scene`'s default (`AntiAliasingMode.auto`)
          // already only enables MSAA when `doesSupportOffscreenMSAA` is
          // true, which this device does report.
          ..antiAliasingMode = AntiAliasingMode.none
          // Lighting/shading upgrade: a procedural, no-asset-required
          // ambient/IBL fill so a PhysicallyBasedMaterial's unlit side isn't
          // pure black - see ScenePreferences' own doc comment for why this
          // is unconditional/not a user-adjustable control.
          ..environment = EnvironmentMap.studio();
        _applyLighting();
        // See the `print` comment above: same reasoning applies here.
        // ignore: avoid_print
        print(
          '[PartViewport][RenderDebug] scene: antiAliasingMode=${_scene!.antiAliasingMode} '
          'effectiveAntiAliasingMode=${_scene!.effectiveAntiAliasingMode}',
        );
        _syncMeshNode();
        _syncAssemblyInstanceNodes();
        _syncMatePreviewNode();
        _syncComponentPatternPreviewNodes();
        _syncComponentGizmoNode();
        _syncEdgesNode();
        _syncAssemblyInstanceEdgesNode();
        _syncReferencePlaneNodes();
        _syncSketchNodes();
        _syncCreatePlaneNodes();
        _syncSectionNodes();
        _syncSketchPlaneSurfaceNode();
        _syncSketchPlaneGridNode();
        _syncDrawGhostNode();
        _syncDrawGhostGuideNode();
        _syncDrawAlignmentGuideNode();
        _syncDrawIndicatorsNode();
        _syncProfileFillNode();
        _syncProfileBranchMarkersNode();
        // C10 (C4-4): a tree row hovered while the scene was being made.
        _syncTreeHoverNodes();
      });
    }, onError: (Object error) {
      debugPrint('[PartViewport] Scene.initializeStaticResources() failed: $error');
      if (!mounted) return;
      setState(() => _gpuUnavailable = error.toString());
    }).catchError((Object error) {
      debugPrint('[PartViewport] GPU/scene setup failed: $error');
      if (!mounted) return;
      setState(() => _error = error.toString());
    });
  }

  @override
  void dispose() {
    widget.treeHover?.removeListener(_onTreeHoverChanged);
    _turntableTimer?.cancel();
    _viewMovingTimer?.cancel();
    // P25: an already-scheduled (but not yet fired) long-press timer must
    // not fire after this State is torn down - it would call setState on a
    // disposed Element.
    _marqueeLongPressTimer?.cancel();
    // Bug report ("Select Other"): same reasoning for its own hold timer.
    _selectOtherHoldTimer?.cancel();
    _hoverPauseTimer?.cancel();
    _cursorMoves.dispose();
    _stopFit();
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant PartViewport oldWidget) {
    super.didUpdateWidget(oldWidget);
    _hoverNodeStale = true;
    // Origin O4: a mate picker that closes drops the component in hand (the next one starts from its own picks).
    if (!widget.inHandOriginEnabled) _inHandOriginPath = null;
    // The rotation pivot belongs to the model it was picked on: a different set of bodies (another part opened, a body
    // deleted) or entering a sketch drops it.
    if (_touchPivot != null &&
        ((widget.sketchPlaneBasis != null && oldWidget.sketchPlaneBasis == null) ||
            !setEquals(
              {for (final b in widget.bodies) b.bodyId},
              {for (final b in oldWidget.bodies) b.bodyId},
            ) ||
            previewGone(_touchPivotBodyId, bodies: widget.bodies, previews: widget.previewExtraBodies, before: oldWidget.previewExtraBodies))) {
      _touchPivot = null;
    }
    if (widget.bodies != oldWidget.bodies ||
        widget.isPreviewMesh != oldWidget.isPreviewMesh ||
        widget.previewOverlayBodyId != oldWidget.previewOverlayBodyId ||
        widget.previewOverlayMesh != oldWidget.previewOverlayMesh ||
        widget.coarseOverlayMeshes != oldWidget.coarseOverlayMeshes ||
        widget.transientCoarsePreviewBodies != oldWidget.transientCoarsePreviewBodies ||
        widget.previewExtraBodies != oldWidget.previewExtraBodies ||
        !setEquals(widget.previewChosenBodyIds, oldWidget.previewChosenBodyIds) ||
        widget.skippedPreviewBodyIds != oldWidget.skippedPreviewBodyIds ||
        widget.renderMode != oldWidget.renderMode ||
        widget.bodyColourHex != oldWidget.bodyColourHex ||
        widget.bodyOpacity != oldWidget.bodyOpacity ||
        widget.appearanceOverride != oldWidget.appearanceOverride ||
        widget.roughness != oldWidget.roughness ||
        widget.emissiveIntensity != oldWidget.emissiveIntensity ||
        // On-device feedback ("the eye ball FAB that should hide/show all
        // bodies currently does nothing"): _syncMeshNode/_syncEdgesNode are
        // the only things that actually read bodiesHidden (see their own
        // gates) - without this, flipping the toggle updated the widget's
        // own prop but never re-ran either sync method, so the already-
        // built mesh/edge Nodes in the Scene just sat there unchanged.
        widget.bodiesHidden != oldWidget.bodiesHidden ||
        // Sectioning Tool: the clip itself (or its accurate swap-in) is
        // applied inside [_syncMeshNode]'s own per-Body loop (see
        // [_applySectionToMesh]) - any of these three changing must
        // rebuild every Body's Node exactly like a genuine mesh/render-mode
        // change already does above.
        widget.sectionPlanes != oldWidget.sectionPlanes ||
        widget.sectionPreviewMeshes != oldWidget.sectionPreviewMeshes ||
        widget.sectionPreviewCutFaceIds != oldWidget.sectionPreviewCutFaceIds ||
        // Assembly support Phase 20: [_syncMeshNode] now places [bodies] at
        // [focusWorldTransformMatrix] instead of always identity - a value
        // change here (e.g. a parent assembly's own gizmo drag composing a
        // new world position for the still-focused child) must rebuild the
        // Node the same way a `focusedOccurrencePath` change already does.
        widget.focusedOccurrencePath != oldWidget.focusedOccurrencePath ||
        widget.focusWorldTransformMatrix != oldWidget.focusWorldTransformMatrix ||
        // Colour-during-focus fix (`docs/assembly-scope.md`): the same
        // rebuild trigger [focusWorldTransformMatrix] just above already
        // gets, for the exact same reason - a change while still focused
        // (e.g. tapping the colour disc mid-focus-session) must re-tint.
        widget.focusOccurrenceColorHex != oldWidget.focusOccurrenceColorHex ||
        widget.primaryLook != oldWidget.primaryLook) {
      setState(_syncMeshNode);
    }
    // Assembly support Phase 4: [_syncAssemblyInstanceNodes]'s own three
    // inputs - kept as a separate rebuild from [_syncMeshNode] above (its
    // own, unrelated Node map) even though [focusedOccurrencePath] also
    // triggers that one, the same "each sync method owns exactly its own
    // Node map" convention every other pair of `_sync*Nodes` methods in
    // this class already follows.
    if (widget.assemblyGeometry != oldWidget.assemblyGeometry ||
        widget.assemblyInstances != oldWidget.assemblyInstances ||
        widget.focusedOccurrencePath != oldWidget.focusedOccurrencePath ||
        // Sectioning Tool (assembly-testing bug fix): mirrors [_syncMeshNode]'s
        // own identical trio above - the clip (or its accurate swap-in) is
        // applied inside this method's own per-instance-Body loop too now.
        widget.sectionPlanes != oldWidget.sectionPlanes ||
        widget.sectionPreviewMeshes != oldWidget.sectionPreviewMeshes ||
        widget.sectionPreviewCutFaceIds != oldWidget.sectionPreviewCutFaceIds ||
        widget.renderMode != oldWidget.renderMode ||
        widget.bodiesHidden != oldWidget.bodiesHidden ||
        widget.appearanceOverride != oldWidget.appearanceOverride ||
        widget.soloFocus != oldWidget.soloFocus ||
        widget.assemblyContextOnly != oldWidget.assemblyContextOnly ||
        widget.roughness != oldWidget.roughness ||
        widget.assemblyInstanceLooks != oldWidget.assemblyInstanceLooks) {
      setState(_syncAssemblyInstanceNodes);
    }
    // Test report item 3: [_syncMatePreviewNode]'s own three inputs - a
    // separate rebuild from [_syncAssemblyInstanceNodes] above (its own,
    // unrelated Node map), the same "each sync method owns exactly its own
    // Node map" convention every other pair here already follows.
    if (widget.assemblyGeometry != oldWidget.assemblyGeometry ||
        widget.assemblyInstances != oldWidget.assemblyInstances ||
        widget.focusedOccurrencePath != oldWidget.focusedOccurrencePath ||
        widget.focusWorldTransformMatrix != oldWidget.focusWorldTransformMatrix ||
        widget.matePreviewMembers != oldWidget.matePreviewMembers) {
      setState(_syncMatePreviewNode);
    }
    // Bug fix (assembly testing: pattern component ghost preview) -
    // [_syncComponentPatternPreviewNodes]' own inputs, same "each sync
    // method owns exactly its own Node list" convention as the mate preview
    // pair right above.
    if (widget.assemblyGeometry != oldWidget.assemblyGeometry ||
        widget.componentPatternPreviewInstances != oldWidget.componentPatternPreviewInstances) {
      setState(_syncComponentPatternPreviewNodes);
    }
    // Bug fix (bug report: "on child parts... edges do not appear to
    // render"): [_syncAssemblyInstanceEdgesNode]'s own inputs - the
    // [assemblyGeometry]/[assemblyInstances] pair [_syncAssemblyInstanceNodes]
    // above already keys off (unlike that method, this one doesn't need
    // [focusedOccurrencePath] - edge visibility isn't dimmed by focus the
    // way filled-face opacity is), plus [renderMode]/[bodiesHidden], the
    // same pair [_syncEdgesNode] itself keys off for the identical reason.
    if (widget.assemblyGeometry != oldWidget.assemblyGeometry ||
        widget.assemblyInstances != oldWidget.assemblyInstances ||
        widget.renderMode != oldWidget.renderMode ||
        widget.sectionPlanes != oldWidget.sectionPlanes ||
        widget.soloFocus != oldWidget.soloFocus ||
        widget.focusedOccurrencePath != oldWidget.focusedOccurrencePath ||
        widget.bodiesHidden != oldWidget.bodiesHidden) {
      setState(_syncAssemblyInstanceEdgesNode);
    }
    // Assembly support Phase 5: [_syncComponentGizmoNode]'s own single
    // input - a separate rebuild from [_syncAssemblyInstanceNodes] above
    // (its own, unrelated Node), same "each sync method owns exactly its
    // own Node(s)" convention. Live-drag updates flow back through this
    // exact path - [PartScreen] stores each [onComponentGizmoDragUpdate]
    // call as new state, which rebuilds this widget with a new
    // [selectedOccurrenceTransform], which this comparison then picks up -
    // [_updateComponentGizmoDrag] itself never calls this directly.
    if (widget.selectedOccurrenceTransform != oldWidget.selectedOccurrenceTransform ||
        // On-device feedback ("the gizmo is the wrong size"): the gizmo's
        // own size now derives from this too (see its own doc comment) -
        // without this check, selecting a differently-sized Occurrence
        // while the previous one's transform happened to match (e.g. two
        // Occurrences placed at the same identity transform) would leave
        // the old, wrong-sized gizmo Node in place.
        widget.selectedOccurrenceBoundingRadius != oldWidget.selectedOccurrenceBoundingRadius ||
        widget.componentGizmoCues != oldWidget.componentGizmoCues) {
      setState(_syncComponentGizmoNode);
    }
    if (widget.sectionPlanes != oldWidget.sectionPlanes ||
        widget.activeSectionId != oldWidget.activeSectionId ||
        widget.showSectionPlanes != oldWidget.showSectionPlanes) {
      setState(_syncSectionNodes);
    }
    // Bug fix, defense in depth: if the section tool becomes inactive or
    // switches to a different section while a gizmo drag is in progress
    // (e.g. the panel closed via a UI button, not a pointer-up), clear
    // every `_sectionDrag*` field and the touch-tracking state the pointer-
    // id fix above relies on - see [_sectionDragPointerId]'s own doc
    // comment for the stuck-touch-state bug this guards against beyond
    // just the ordinary pointer-up path.
    if (widget.activeSectionId != oldWidget.activeSectionId && _sectionDragHandle != null) {
      _sectionDragHandle = null;
      _sectionDragPointerId = null;
      _sectionDragSectionId = null;
      _sectionDragStartBasis = null;
      _sectionDragRenderBasis = null;
      _activeTouches.clear();
      _hadMultiTouch = false;
    }
    // The same for the handles of a made plane, or when the plane itself is gone.
    if (_planeResize case final drag?
        when widget.resizablePlaneFeatureId != drag.featureId || !widget.createPlanes.containsKey(drag.featureId)) {
      _clearPlaneResize();
      _activeTouches.clear();
      _hadMultiTouch = false;
      setState(_syncCreatePlaneNodes);
    }
    // Assembly support Phase 5: defensive clear if the gizmo's own target
    // disappears mid-drag (e.g. the selection was cleared elsewhere while a
    // pointer was still down) - mirrors the section-gizmo clear just above,
    // scoped to this gizmo's own drag fields only.
    if (widget.selectedOccurrenceTransform == null && _componentGizmoDragHandle != null) {
      _componentGizmoDragHandle = null;
      _componentGizmoDragPointerId = null;
    }
    if (widget.lightIntensity != oldWidget.lightIntensity) {
      setState(_applyLighting);
    }
    if (widget.bodies != oldWidget.bodies ||
        widget.previewOverlayBodyId != oldWidget.previewOverlayBodyId ||
        widget.previewOverlayMesh != oldWidget.previewOverlayMesh ||
        widget.coarseOverlayMeshes != oldWidget.coarseOverlayMeshes ||
        widget.previewExtraEdges != oldWidget.previewExtraEdges ||
        (widget.previewExtraEdges && widget.previewExtraBodies != oldWidget.previewExtraBodies) ||
        widget.renderMode != oldWidget.renderMode ||
        widget.sectionPlanes != oldWidget.sectionPlanes ||
        widget.bodiesHidden != oldWidget.bodiesHidden) {
      setState(_syncEdgesNode);
    }
    if (widget.selectedPlane != oldWidget.selectedPlane ||
        !setEquals(widget.hiddenReferencePlanes, oldWidget.hiddenReferencePlanes) ||
        widget.selectedEntities != oldWidget.selectedEntities ||
        widget.focusWorldTransformMatrix != oldWidget.focusWorldTransformMatrix) {
      setState(_syncReferencePlaneNodes);
    }
    if (widget.sketchGeometries != oldWidget.sketchGeometries ||
        widget.sketchEntityColors != oldWidget.sketchEntityColors) {
      setState(_syncSketchNodes);
    }
    // On-device feedback ("the patterned circle under the cursor is not
    // highlighted and will not select"): re-syncs the selected-instance
    // highlight if its own geometry moved while already selected (e.g. a
    // live-dragged source Point) - mirrors [sketchGeometries]'s own check
    // above, just against [_syncSelectedEntityNodes] (the lightweight
    // highlight-only resync) rather than [_syncSketchNodes]' full base-
    // geometry rebuild, since this field never feeds any base rendering of
    // its own (that's still [PartViewport.drawGhostPolylines], unchanged).
    if (widget.patternMirrorGhostSegments != oldWidget.patternMirrorGhostSegments) {
      setState(_syncSelectedEntityNodes);
    }
    if (widget.createPlanes != oldWidget.createPlanes ||
        widget.hiddenCreatePlanes != oldWidget.hiddenCreatePlanes ||
        widget.selectedCreatePlaneFeatureId != oldWidget.selectedCreatePlaneFeatureId ||
        widget.selectedEntities != oldWidget.selectedEntities ||
        widget.focusWorldTransformMatrix != oldWidget.focusWorldTransformMatrix) {
      setState(_syncCreatePlaneNodes);
    }
    final sketchPlaneChanged = !sameSketchPlaneBasis(widget.sketchPlaneBasis, oldWidget.sketchPlaneBasis);
    if (sketchPlaneChanged ||
        widget.sketchPlaneSurfaceColourHex != oldWidget.sketchPlaneSurfaceColourHex ||
        widget.sketchPlaneSurfaceOpacity != oldWidget.sketchPlaneSurfaceOpacity) {
      setState(_syncSketchPlaneSurfaceNode);
    }
    if (sketchPlaneChanged ||
        widget.sketchPlaneGridVisible != oldWidget.sketchPlaneGridVisible) {
      setState(_syncSketchPlaneGridNode);
    }
    // The grid square is part of the scene bounds (see [_sketchGridCorners]).
    if (sketchPlaneChanged) _syncZoomBounds(boundsOfBodies(widget.bodies));
    if (widget.drawGhostPolylines != oldWidget.drawGhostPolylines ||
        widget.drawGhostColor != oldWidget.drawGhostColor) {
      setState(_syncDrawGhostNode);
    }
    if (widget.drawGhostGuidePolylines != oldWidget.drawGhostGuidePolylines) {
      setState(_syncDrawGhostGuideNode);
    }
    if (widget.drawAlignmentGuidePolylines != oldWidget.drawAlignmentGuidePolylines) {
      setState(_syncDrawAlignmentGuideNode);
    }
    if (widget.drawIndicatorMarkers != oldWidget.drawIndicatorMarkers) {
      setState(_syncDrawIndicatorsNode);
    }
    if (widget.profileFillOutlines != oldWidget.profileFillOutlines ||
        widget.sketchPlaneBasis != oldWidget.sketchPlaneBasis) {
      setState(_syncProfileFillNode);
    }
    if (widget.profileBranchMarkers != oldWidget.profileBranchMarkers) {
      setState(_syncProfileBranchMarkersNode);
    }
    if (widget.selectionMode != oldWidget.selectionMode) {
      setState(() {
        if (widget.selectionMode) {
          // P34/P44 fix (on-device feedback: toggling the Orbit/Cursor FAB
          // made the cursor visibly jump): [_cursorPosition] is now the
          // single field shared with [PartViewport.drawCursorMode] (see its
          // own field doc comment for why the merge is safe - the two modes
          // are always mutually exclusive), so entering selection mode just
          // keeps reading whatever position the other mode already left it
          // at; only ever defaults to viewport centre the very first time
          // either mode is activated. Re-clamped in case the viewport was
          // resized (e.g. a rotation) while the cursor was hidden.
          _cursorPosition = _clampToViewport(_cursorPosition ?? _viewportCenter());
          _recomputeHover();
        } else {
          // Item 1: leaving selection mode still hides the crosshair
          // (gated on `widget.selectionMode` at the paint site, not on
          // `_cursorPosition` itself, so leaving the position set here is
          // enough) and clears the hover highlight.
          _hoverHit = null;
          // P25: a marquee gesture (or pending long-press) mid-flight when
          // selectionMode turns off would otherwise leave its overlay
          // stuck on-screen forever, since _onPointerMove/_onPointerEnd's
          // own marquee handling only runs from the selectionMode branch.
          _cancelMarqueeLongPress();
          _marqueeActive = false;
          _marqueeCurrentScreen = null;
          // Bug report ("Select Other"): same "don't leave it mid-flight"
          // reasoning for its own hold timer.
          _cancelSelectOtherHold();
        }
        _syncHoverNode();
      });
    }
    if (widget.drawCursorMode != oldWidget.drawCursorMode) {
      setState(() {
        if (widget.drawCursorMode) {
          // P34/P44 fix: mirrors the selectionMode block above - reads the
          // same shared `_cursorPosition` field, so entering any tool (or
          // drag mode) keeps the cursor exactly where selection mode left
          // it instead of jumping.
          _cursorPosition = _clampToViewport(_cursorPosition ?? _viewportCenter());
          _recomputeDrawCursor();
          // P46: entering a tool should show the entity hover-highlight
          // straight away, at wherever the cursor already is - not just
          // wait for the first move/hover event.
          _recomputeHover();
        } else {
          _drawCursorWorldHit = null;
          // Guarded on `!widget.selectionMode`: when a tool hands off
          // straight to Select mode (both flags flip in the same
          // didUpdateWidget pass), the selectionMode block above already
          // ran first and computed the correct hover for its own mode -
          // clearing it here unconditionally would stomp that.
          if (!widget.selectionMode) _hoverHit = null;
        }
        _syncHoverNode();
      });
    }
    // Bug fix ("highlights stay at the original location after Move/Rotate"):
    // a component highlight bakes its instance's world transform into
    // world-space triangles, so it must be rebuilt whenever the selected/
    // hovered occurrence's instance moves (or its geometry changes) - not
    // only when the selection itself changes.
    if (widget.selectedEntities == oldWidget.selectedEntities &&
        setEquals(widget.highlightedInstanceKeys, oldWidget.highlightedInstanceKeys) &&
        widget.highlightOwnBodies == oldWidget.highlightOwnBodies &&
        (widget.assemblyGeometry != oldWidget.assemblyGeometry || _highlightedOccurrenceMoved(oldWidget))) {
      setState(() {
        _syncSelectedEntityNodes();
        _syncHoverNode();
      });
    }
    // E2 (review): the own-bodies highlight is baked from the bodies, so it follows a change of them, of their hidden flags or of the focus
    // transform they are drawn at.
    final ownBodiesStale = ownBodiesHighlightStale(
      shown: widget.highlightOwnBodies,
      bodiesChanged: bodyListsDiffer(widget.bodies, oldWidget.bodies),
      bodiesHiddenChanged: widget.bodiesHidden != oldWidget.bodiesHidden,
      transformChanged: widget.focusWorldTransformMatrix != oldWidget.focusWorldTransformMatrix,
    );
    if (widget.selectedEntities != oldWidget.selectedEntities ||
        widget.highlightOwnBodies != oldWidget.highlightOwnBodies ||
        ownBodiesStale ||
        _hiddenSelectionChanged(oldWidget) ||
        !setEquals(widget.highlightedInstanceKeys, oldWidget.highlightedInstanceKeys)) {
      // Fix 2: re-adding the hover node *after* the selected nodes (rather
      // than leaving it wherever it last landed in the Scene's node list)
      // keeps the hover highlight rendering on top of a newly-selected
      // entity at the same position, per the brief's required paint order
      // (base mesh -> selected -> hover).
      setState(() {
        _syncSelectedEntityNodes();
        _syncHoverNode();
        if (widget.selectedEntities != oldWidget.selectedEntities) _syncTreeHoverNodes(); // X4 (F4): a lit entity that became selected
      });
    }
    if (widget.treeHover != oldWidget.treeHover) {
      oldWidget.treeHover?.removeListener(_onTreeHoverChanged);
      widget.treeHover?.addListener(_onTreeHoverChanged);
      setState(_syncTreeHoverNodes);
    } else if (widget.treeHover?.value case final hover? when !hover.isEmpty) {
      // A lit component that moved, or geometry that changed under it: the lit triangles are baked in world space.
      if (widget.assemblyGeometry != oldWidget.assemblyGeometry ||
          (hover.instanceKeys.isNotEmpty &&
              occurrenceInstanceTransformsDiffer(hover.instanceKeys, oldWidget.assemblyInstances, widget.assemblyInstances)) ||
          // C10 (C4-3): only the bodies the hover lights, not a new list of the same bodies (the host builds one on every rebuild).
          treeHoverBodiesChanged(hover, oldWidget.bodies, widget.bodies) ||
          widget.bodiesHidden != oldWidget.bodiesHidden ||
          // The lit bodies are drawn where the focused component sits ([_bodyAndTransformFor]).
          (hover.entities.isNotEmpty && widget.focusWorldTransformMatrix != oldWidget.focusWorldTransformMatrix) ||
          // An entity of a placed instance (by its occurrence) follows that instance's transform (the host hands over a new list often).
          occurrenceInstanceTransformsDiffer(
              {for (final e in hover.entities) if (e.occurrenceId.isNotEmpty) e.occurrenceId}, oldWidget.assemblyInstances, widget.assemblyInstances)) {
        setState(_syncTreeHoverNodes);
      }
    }
    if (widget.highlightOverride != oldWidget.highlightOverride ||
        widget.suppressHoverFallback != oldWidget.suppressHoverFallback) {
      setState(_syncTreeHoverNodes);
      // Bug report ("Select Other"): re-syncs the forced highlight as the
      // user hovers/focuses a different row in the list, and also the
      // instant the sheet opens/closes (so the stale [_hoverHit] highlight
      // is cleared/restored immediately, not just on the next real pointer
      // event).
      setState(_syncHoverNode);
    }
    if (widget.highlightOverride != oldWidget.highlightOverride) {
      // Bug fix ("Select Other" preview dimming): `_syncMeshNode`'s/
      // `_syncAssemblyInstanceNodes`'s own per-body opacity both read
      // [highlightOverride] now too (see their own doc comments) - re-run
      // them on every change so dimming updates live as the user moves
      // between candidate rows, not just the highlight overlay above.
      setState(() {
        _syncMeshNode();
        _syncAssemblyInstanceNodes();
      });
    }
    if (widget.bodies != oldWidget.bodies && widget.selectionMode) {
      // The mesh's entity ids are only stable within one response (see
      // MeshDto's doc comments) - a hover/selection computed against the
      // old mesh could point at ids that no longer exist, so both are
      // recomputed/resynced from the new mesh too.
      setState(() {
        _recomputeHover();
        _syncHoverNode();
        _syncSelectedEntityNodes();
      });
    }
    // A4: sync the perspective flag from the parent.
    if (widget.isPerspective != oldWidget.isPerspective) {
      _camera.isPerspective = widget.isPerspective;
    }
    // A3: apply a far-clip change from the View menu slider. Near clip stays
    // at kDefaultNearClip — it is never auto-adjusted by the slider.
    if (widget.farClip != null && widget.farClip != oldWidget.farClip) {
      setState(() {
        _camera.farClip = widget.farClip!;
        _camera.nearClip = kDefaultNearClip;
      });
    }
  }

  /// Sets the Scene's single directional "sun" light from
  /// [PartViewport.lightIntensity] - the "mid lighting" control. A fixed
  /// direction/colour is used (not user-adjustable - the user asked for a
  /// lighting *intensity* control, not a full light-rig editor); the
  /// default direction/colour below matches `DirectionalLight`'s own
  /// constructor defaults per the real `flutter_scene` source consulted for
  /// this upgrade.
  ///
  /// FLAGGED FOR ON-DEVICE VERIFICATION: `PhysicallyBasedMaterial`/
  /// `DirectionalLight`/`EnvironmentMap` (all three genuinely new to this
  /// codebase - every prior use of `flutter_scene` here was `UnlitMaterial`
  /// only) were confirmed to exist and confirmed their field/constructor
  /// shapes against real `flutter_scene` 0.18.1 source, but *not* confirmed
  /// to be exported from the `package:flutter_scene/scene.dart` barrel
  /// import already used throughout this file (as opposed to needing a more
  /// specific import path) - this sandbox has no Flutter SDK, so nothing in
  /// this upgrade has actually been compiled. The mesh viewer's own
  /// `PhysicallyBasedMaterial`/lighting adoption (`mesh_viewer_render.dart`)
  /// shares this exact same risk; if either fails to compile, it's very
  /// likely the same fix in both places.
  void _applyLighting() {
    final scene = _scene;
    if (scene == null) return;
    scene.directionalLight = DirectionalLight(
      direction: vm.Vector3(-0.3, -1.0, -0.2),
      color: vm.Vector3(1, 1, 1),
      intensity: widget.lightIntensity,
    );
  }

  /// Bug fix ("Select Other" long-press preview: bodies should dim to
  /// mid-level transparency, with the previewed entity's own body/instance
  /// staying fully opaque): whether [bodyId] (plus [occurrenceId] for a
  /// placed-instance Body, empty for the root Part's own) is the Body/
  /// instance that owns [override] - a `component`-kind override names the
  /// whole Occurrence ([occurrenceId] alone), every other kind names one
  /// specific Body via [SelectionEntityRef.bodyId] (already Occurrence-
  /// attributed when it comes from a placed instance, same convention
  /// [_bodyAndTransformFor] already relies on).
  bool _isHighlightOwner(SelectionEntityRef override, {required String bodyId, required String occurrenceId}) {
    if (override.kind == SelectionEntityKind.component) return override.occurrenceId == occurrenceId;
    return override.bodyId == bodyId && override.occurrenceId == occurrenceId;
  }

  void _syncMeshNode() {
    _rootFaceCache.beginPass();
    try {
      _rebuildMeshNodes();
    } finally {
      _rootFaceCache.endPass();
    }
  }

  void _rebuildMeshNodes() {
    final scene = _scene;
    if (scene == null) return;
    for (final node in _meshNodes.values) {
      scene.remove(node);
    }
    _meshNodes = {};
    // Sectioning Tool: the cut-cap Nodes ([_applySectionToMesh]'s own
    // second, distinctly-colored primitive per Body) are rebuilt in lockstep
    // with [_meshNodes] itself below - cleared here up front the same way.
    for (final node in _sectionCutCapNodes.values) {
      scene.remove(node);
    }
    _sectionCutCapNodes = {};
    // Rendered/cleared unconditionally, independent of the `bodies.isEmpty`
    // early-return just below - a not-yet-created Loft can be the very
    // first solid in an empty Part, so its coarse-preview overlay must
    // still show even though `widget.bodies` (the real, persisted Bodies)
    // is empty. Never touches camera targeting/zoom bounds (see this
    // method's own logic further down) - these are purely-visual, not-yet-
    // real Bodies, same "no camera-bounds participation" contract
    // [PartViewport.transientCoarsePreviewBodies]'s own doc comment states.
    _syncTransientPreviewNodes(scene);
    // Assembly support Phase 4 (`docs/assembly-scope.md` §3) originally
    // dimmed [bodies] to [kNonPrimaryAssemblyOpacity] whenever some other
    // Occurrence was focused, back when [bodies] always meant "the root
    // Part's own content" regardless of focus - genuinely stale context in
    // that world, so it read as de-emphasized. Phase 20 changes what
    // [bodies] means: [PartScreenState._refreshMesh] now fetches whichever
    // Part [PartScreenState._focusPartId] names, so [bodies] is always the
    // *live edit target* (root when unfocused, the focused sub-Part
    // otherwise) - never merely context - and belongs at full opacity
    // (still composed with the user's own Transparency slider, just no
    // longer with the old focus-driven dimming multiplier folded in).
    // [focusWorldTransformMatrix] (below) is what now shows *where* this
    // content actually sits once something is focused - opacity was never
    // the right signal for that, only ever a stand-in for it.
    final appearanceOverride = widget.appearanceOverride;
    final focusTransform = widget.focusWorldTransformMatrix ?? vm.Matrix4.identity();
    final bodies = widget.bodies;
    if (bodies.isEmpty) {
      debugPrint('[PartViewport] _syncMeshNode: no bodies yet');
      if (!_hasFramedCamera) {
        _camera.setTarget(vm.Vector3.zero());
      }
      // Bug fix (on-device feedback: "zoom level is clamped in the 3d
      // sketcher... user cannot see a sketch above a certain size"): this
      // used to be `_camera.setZoomBoundsForRadius(0)`, folded into the
      // `!_hasFramedCamera` branch above - but [_hasFramedCamera] is only
      // ever set true once a real Body exists (see below), so for a bare
      // Sketch with no reference Body, that branch actually ran on *every*
      // call, forcibly resetting the zoom bounds to [OrbitCamera]'s tiny
      // hardcoded defaults (and re-clamping the camera's current distance
      // into them) each time - silently undoing any manual zoom-out past
      // that default the moment the Sketch's own geometry changed. Calling
      // [_syncZoomBounds] unconditionally instead makes this the same
      // "recompute on every update" contract [_syncZoomBounds]'s own doc
      // comment already establishes for the has-a-body path below.
      _syncZoomBounds(null);
      return;
    }
    // Stage 11: in wireframe mode, the filled-faces Nodes are skipped
    // entirely (only the edges Nodes built by _syncEdgesNode are shown) -
    // but the camera target/zoom bounds below are still derived from the
    // real mesh data either way, so switching modes never moves the camera.
    // On-device feedback ("Show reference body button... should now toggle
    // visibility of all bodies on/off to show user a clear view of the
    // sketch"): skips only the Node-creation loop below, not the camera-
    // bounds computation just past it (bodies staying hidden shouldn't
    // also make the camera re-target/re-zoom) or anything `widget.bodies`
    // itself still feeds elsewhere (hitTestBodies/boundsOfBodies) - hiding
    // is purely a rendering concern, real-Body picking (Convert Entities/
    // Dimension mode's own preferEntityPick) stays fully working while
    // bodies are hidden.
    if (widget.renderMode.showsFilledFaces && !widget.bodiesHidden) {
      for (final body in bodies) {
        // On-device feedback: if this is the one Body [previewOverlayMesh]
        // targets, render *that* mesh (the operation's actual current
        // effect) instead of this stable Body's own - [bodies] itself stays
        // untouched (hit-testing/edge ids below still come from the real
        // `body.mesh`), only the rendered geometry for this one Node swaps.
        final isPreviewOverlay =
            widget.previewOverlayMesh != null && body.bodyId == widget.previewOverlayBodyId;
        // `docs/lod-strategy/01-design.md` SS5: this Body's full-detail
        // mesh hasn't arrived yet - substitute its coarse stand-in the same
        // way [isPreviewOverlay] substitutes a live-edit preview, just
        // keyed through a map instead of a single id/mesh pair. Checked
        // after [isPreviewOverlay] so a genuine live-edit overlay (rare to
        // ever coincide with a coarse-pending Body, but structurally
        // possible) still wins - an in-progress user edit is more urgent
        // to show accurately than a loading-state placeholder.
        final coarseMesh = widget.coarseOverlayMeshes[body.bodyId];
        final isCoarseOverlay = !isPreviewOverlay && coarseMesh != null;
        final isSkippedInstance = widget.skippedPreviewBodyIds.contains(body.bodyId);
        // Deliberately *not* renderMirrorCorrectedMesh (on-device feedback,
        // 2026-07-21 follow-up round): that correction was applied
        // uniformly to every Body source, but a controlled on-device test
        // (fresh Boss along +Z) showed hitTestBodies/boundsOfBodies - both
        // still reading `body.mesh` raw, unmodified - land exactly where
        // the user actually expected the body to be, while this
        // render-only correction shifted the *visible* mesh to the
        // opposite side, so a tap on the visible (wrong-side) geometry hit
        // nothing and the real hit-test highlights appeared on the empty
        // (correct-side) space instead. Since no on-device report ever
        // flagged Extrude/Revolve/Sweep rendering mirrored before today,
        // the original labeled-reference-file finding this correction was
        // built from most likely implicates Import specifically, not every
        // Body source uniformly - reverted here pending a properly
        // source-scoped re-diagnosis (see mesh_geometry.dart's
        // renderMirrorCorrectedMesh doc comment).
        final mesh = isPreviewOverlay ? widget.previewOverlayMesh! : (isCoarseOverlay ? coarseMesh : body.mesh);
        // Sectioning Tool: only ever applied to a Body's own ordinary mesh -
        // deliberately skipped for a live-edit preview/coarse/skip overlay
        // (each already has its own, unrelated, meaning for "this Body's
        // Node looks different right now"; stacking a clip on top of one of
        // those would be visually ambiguous about which state is which, and
        // none of those overlays is ever what `POST .../section-preview`'s
        // own `sectionPreviewMeshes` was fetched against anyway).
        final canSection = !isPreviewOverlay && !isCoarseOverlay && !isSkippedInstance;
        final (displayMesh, cutCapMesh) =
            canSection ? _applySectionToMesh(mesh, body.bodyId) : (mesh, null);
        if (displayMesh.vertices.isEmpty) {
          // flutter_scene's UnskinnedGeometry.uploadVertexData allocates a
          // GPU device buffer sized off the vertex/index data - a
          // zero-length buffer throws "DeviceBuffer creation failed"
          // rather than just rendering nothing, so skip this Body's Node
          // entirely rather than risk that (shouldn't happen in practice -
          // the backend only ever includes a Body in the array once it has
          // real geometry - but stays defensive, matching the pre-A3 check
          // this replaces).
          debugPrint(
            '[PartViewport] _syncMeshNode: body ${body.bodyId} has no vertices, skipping geometry',
          );
          continue;
        }
        // Sectioning Tool: a fully-clipped-away Body (every triangle on the
        // discarded side of an enabled plane) keeps its non-empty `vertices`
        // array (see [approximateClipMesh]'s own doc comment - vertices are
        // never renumbered/dropped, only the triangle list is filtered), so
        // the check above alone wouldn't catch it; skip separately here for
        // the same "don't hand flutter_scene a zero-index-count buffer"
        // reason, correctly rendering "nothing visible on this side of the
        // cut" as no Node at all rather than an empty one.
        if (displayMesh.triangleIndices.isEmpty) {
          continue;
        }
        debugPrint(
          '[PartViewport] _syncMeshNode: geometryFromMesh(${body.bodyId}, '
          '${displayMesh.vertices.length} verts)...',
        );
        // Bug fix ("Select Other" preview dimming): every Body that isn't
        // the previewed candidate's own owner dims to `kSelectOtherDimOpacity`
        // while `highlightOverride` is set - `math.min` with the existing
        // Transparency-slider opacity so this never brightens a Body the
        // slider already made more transparent, and never fights
        // `kNonPrimaryAssemblyOpacity`'s own, unrelated focus-fade signal.
        final highlightOverride = widget.highlightOverride;
        final dimmedForSelectOther = highlightOverride != null &&
            !_isHighlightOwner(highlightOverride, bodyId: body.bodyId, occurrenceId: '');
        final primaryLookForBody = widget.primaryLook;
        final resolvedPrimary = resolvePrimaryLook(
          override: appearanceOverride,
          hasLook: primaryLookForBody != null && !primaryLookForBody.isEmpty,
          focusColourHex: widget.focusOccurrenceColorHex,
          baseColourHex: widget.bodyColourHex,
          baseOpacity: widget.bodyOpacity,
          dim: dimmedForSelectOther,
        );
        final effectiveBodyOpacity = resolvedPrimary.opacity;
        // Face-culling bug fix: any translucent material below (preview
        // overlays are always translucent; a confirmed Body is translucent
        // whenever bodyOpacity < 1.0) needs double-sided-winding geometry,
        // or flutter_scene back-face-culls it regardless of the material's
        // own doubleSided flag - see geometryFromMesh's doc comment.
        final isTranslucent = widget.isPreviewMesh ||
            isPreviewOverlay ||
            isCoarseOverlay ||
            isSkippedInstance ||
            effectiveBodyOpacity < 1.0;
        // A whole body's geometry is kept; a piece of one (by look) is made anew each time.
        UnskinnedGeometry geometryOf(MeshDto piece, {required bool bothSides}) => identical(piece, displayMesh)
            ? _rootFaceCache.obtain(
                EdgeBatchKey(partId: '', bodyId: body.bodyId, instanceKey: bothSides ? 'both sides' : ''),
                displayMesh,
                () => geometryFromMesh(displayMesh, doubleSidedWinding: bothSides),
              )
            : geometryFromMesh(piece, doubleSidedWinding: bothSides);
        // Live-operation preview overlays stay a flat, translucent tint -
        // they're meant to read as a distinct "in-progress" indicator, not
        // real lit geometry, so they're deliberately left on UnlitMaterial.
        // A Pattern instance marked skip gets its own pale, mostly-see-
        // through grey instead - checked first so it wins over the ordinary
        // preview tint for that one Body. A coarse-pending Body gets its own
        // distinct pale blue - deliberately a different hue from both the
        // live-edit orange and the skip grey, so "waiting on full detail"
        // reads as its own state at a glance rather than being mistaken for
        // either.
        final material = isSkippedInstance
            ? (NormalDepthUnlitMaterial()
              ..alphaMode = AlphaMode.blend
              ..baseColorFactor = vm.Vector4(0.55, 0.55, 0.55, 0.25))
            : isCoarseOverlay
            ? (NormalDepthUnlitMaterial()
              ..alphaMode = AlphaMode.blend
              ..baseColorFactor = vm.Vector4(0.25, 0.55, 1.0, 0.45))
            : (widget.isPreviewMesh || isPreviewOverlay)
            ? (NormalDepthUnlitMaterial()
              ..alphaMode = AlphaMode.blend
              ..baseColorFactor = vm.Vector4(1.0, 0.65, 0.0, 0.45))
            // Lighting/shading upgrade: a confirmed Body now gets a real,
            // lit PBR material (see ScenePreferences/_applyLighting) instead
            // of a flat UnlitMaterial tint - metallicFactor is fixed at
            // ScenePreferences.fixedMetallic (see its own doc comment for
            // why this isn't a user-adjustable slider). doubleSided: real
            // on-device testing showed the exact same "one side opaque, the
            // other see-through" backface-culling symptom the mesh viewer
            // hit (see mesh_viewer_render.dart's buildMeshViewerMaterial) -
            // this disproves this file's own earlier assumption that real
            // OCCT-tessellated geometry's winding is always culling-safe;
            // apparently it isn't always, so the same fix applies here too.
            : (NormalDepthPhysicallyBasedMaterial()
              ..alphaMode = effectiveBodyOpacity < 1.0 ? AlphaMode.blend : AlphaMode.opaque
              // Colour-during-focus fix (`docs/assembly-scope.md`): the
              // focused Occurrence's own colour override (if any) wins over
              // the global default - mirrors [buildAssemblyInstanceNode]'s
              // own `tint ?? <neutral default>` precedent one level up.
              ..baseColorFactor = vector4FromHex(resolvedPrimary.colourHex!, opacity: effectiveBodyOpacity)
              ..roughnessFactor = widget.roughness
              ..metallicFactor = ScenePreferences.fixedMetallic
              ..emissiveFactor = vm.Vector4(
                widget.emissiveIntensity,
                widget.emissiveIntensity,
                widget.emissiveIntensity,
                1,
              )
              ..doubleSided = true);
        final primaryLook = widget.primaryLook;
        final looked = primaryLook != null &&
            resolvedPrimary.useLook &&
            !primaryLook.isEmpty &&
            !widget.isPreviewMesh &&
            !isPreviewOverlay &&
            !isCoarseOverlay &&
            !isSkippedInstance;
        // The Appearance tool (V3): painted primary content wears its look over the body colour / roughness defaults, one
        // primitive per look when its faces differ (`appearance_look.dart`).
        final node = looked
            ? Node(
                mesh: Mesh.primitives(primitives: [
                  for (final (piece, appearance) in splitMeshByLook(displayMesh, body.bodyId, primaryLook.whole, primaryLook.faces))
                    () {
                      final params = LookParams.of(
                        appearance,
                        defaultColour: vector4FromHex(resolvedPrimary.colourHex!).xyz,
                        defaultRoughness: widget.roughness,
                        defaultMetallic: ScenePreferences.fixedMetallic,
                      );
                      return MeshPrimitive(
                        geometryOf(piece, bothSides: isTranslucent || params.opacity < 1.0),
                        materialForLook(params, opacity: effectiveBodyOpacity, baseEmissive: widget.emissiveIntensity),
                      );
                    }(),
                ]),
              )
            : Node(mesh: Mesh(geometryOf(displayMesh, bothSides: isTranslucent), material));
        node.localTransform = focusTransform;
        scene.add(node);
        _meshNodes[body.bodyId] = node;

        // Sectioning Tool: the accurate backend result's own cut-cap faces
        // (standard CAD section-view convention: a visually distinct flat
        // color from the rest of the body) - a second Node, since one
        // MeshPrimitive only ever takes one Material.
        if (cutCapMesh != null && cutCapMesh.triangleIndices.isNotEmpty) {
          final capGeometry = geometryFromMesh(cutCapMesh, doubleSidedWinding: true);
          final capMaterial = NormalDepthUnlitMaterial()
            ..alphaMode = AlphaMode.opaque
            ..baseColorFactor = vm.Vector4(0.85, 0.55, 0.15, 1.0);
          final capNode = Node(mesh: Mesh(capGeometry, capMaterial))..localTransform = focusTransform;
          scene.add(capNode);
          _sectionCutCapNodes[body.bodyId] = capNode;
        }
      }
      debugPrint(
        '[PartViewport] _syncMeshNode: ${_meshNodes.length}/${bodies.length} body Node(s) '
        'added to Scene (isPreviewMesh=${widget.isPreviewMesh} bodyOpacity=${widget.bodyOpacity})',
      );
    }
    final bounds = boundsOfBodies(bodies);
    if (!_hasFramedCamera) {
      final target = bounds?.center ?? vm.Vector3.zero();
      _camera.setTarget(target);
      _hasFramedCamera = true;
      _lastAutoFramedTarget = target;
      _lastAutoFramedGeometry = target;
    }
    // Near/far clip and min/max zoom bounds still track the current
    // geometry on every update (a body that's grown significantly must not
    // get far-clipped) - only the target (see above) and, via that, the
    // camera's overall framing stay put after the first sync.
    _syncZoomBounds(bounds);
    debugPrint(
      '[PartViewport][RenderDebug] bounds: center=${bounds?.center} '
      'boundingSphereRadius=${bounds?.boundingSphereRadius} cameraDistance=${_camera.distance}',
    );
  }

  /// Assembly support Phase 4 (`docs/assembly-scope.md` §3): rebuilds
  /// [_assemblyInstanceNodes] from scratch - the same "clear, then rebuild
  /// wholesale" shape [_syncMeshNode] itself uses for [_meshNodes]. Renders
  /// every entry of [PartViewport.assemblyInstances] whose own
  /// [AssemblyOccurrenceInstanceDto.occurrencePath] is non-empty (an empty
  /// path names the requested root Part's own local content, already
  /// covered by [_syncMeshNode]'s ordinary [PartViewport.bodies] loop - a
  /// second Node for the identical geometry at the identity transform would
  /// just double-render it) using [buildAssemblyInstanceNode], placed via
  /// [matrix4FromRigidTransform] and shaded via [assemblyInstanceOpacity] -
  /// see both functions' own doc comments for the placement/opacity rules.
  /// Does not touch the camera's own target/orientation *while orbiting/
  /// panning/zooming* - once [_hasFramedCamera] is true, this never moves
  /// it again, matching this file's "lens/assembly state never moves the
  /// camera on its own" convention elsewhere (e.g. the lens toggle itself,
  /// `docs/assembly-scope.md` §2d). It does, however, call [_syncZoomBounds]
  /// (bug fix: "cannot zoom out sufficiently to view a 150mm x 200mm plate")
  /// - that only ever widens/narrows which zoom levels are *reachable*,
  /// never the camera's current position, so it doesn't conflict with that
  /// rule.
  ///
  /// Bug fix (bug report: "clipping seen when orbiting, not zoom/pan - the
  /// clip plane seems to be between the camera and the origin"): the *one-
  /// time initial frame* [_syncMeshNode] already gives root-Part-owned
  /// Bodies (see its own [_hasFramedCamera] guard just below its `bounds`
  /// computation) never had an assembly-geometry equivalent - a document
  /// that's purely an assembly container (no Bodies of its own) left
  /// [_hasFramedCamera] permanently false, so [OrbitCamera.target] stayed
  /// wherever [_syncMeshNode]'s own empty-Bodies branch kept resetting it
  /// (the world origin) forever, never the assembly's real center. Orbiting
  /// swings the camera *around* that stale target - with real geometry
  /// sitting elsewhere, some of it ends up much closer to the camera than
  /// [OrbitCamera.distance] (camera-to-*target*) would suggest at certain
  /// orbit angles, close enough to cross the near clip plane, while
  /// [OrbitCamera.distance] itself (what zoom/pan actually change) stays
  /// exactly the same - matching "not affected by zoom or pan, only seen
  /// when orbiting" exactly. Framing the target here the first time real
  /// assembly geometry exists is the same one-time, `_hasFramedCamera`-
  /// gated contract [_syncMeshNode] already uses, not a new "moves the
  /// camera during interaction" case.
  void _syncAssemblyInstanceNodes() {
    final scene = _scene;
    if (scene == null) return;
    for (final node in _assemblyInstanceNodes.values) {
      scene.remove(node);
    }
    _assemblyInstanceNodes = {};
    for (final node in _assemblyInstanceSectionCutCapNodes.values) {
      scene.remove(node);
    }
    _assemblyInstanceSectionCutCapNodes = {};
    final enabledSections = widget.sectionPlanes.where((p) => p.enabled).toList();
    // Bug fix (bug report: "cannot zoom out sufficiently to view a 150mm x
    // 200mm plate", after the assembly rollout): placed-instance geometry
    // growing (or shrinking, e.g. the last instance being removed) must
    // re-derive the zoom bounds immediately, not wait for [widget.bodies]
    // to also happen to change (which, for a document with no Bodies of its
    // own, it never will) - see [_syncZoomBounds]'s own doc comment.
    _syncZoomBounds(boundsOfBodies(widget.bodies));
    if (!_hasFramedCamera && widget.bodies.isEmpty) {
      final assemblyBounds = _assemblyInstanceBounds(forFraming: true);
      if (assemblyBounds != null) {
        _camera.setTarget(assemblyBounds.center);
        _hasFramedCamera = true;
        _lastAutoFramedTarget = assemblyBounds.center;
        _lastAutoFramedGeometry = assemblyBounds.center;
      }
    }
    if (widget.assemblyInstances.isEmpty) return;
    // Bug fix ("wireframe view doesn't apply to bodies of occurrences"):
    // mirrors [_syncMeshNode]'s own gate - placed instances get no filled
    // faces in wireframe (or while bodies are hidden); their edges are drawn
    // by [_syncAssemblyInstanceEdgesNode] instead.
    if (!assemblyInstanceFacesVisible(widget.renderMode, bodiesHidden: widget.bodiesHidden)) return;
    final focusedPath = widget.focusedOccurrencePath;
    for (final instance in widget.assemblyInstances) {
      // Assembly support Phase 20 Stage 4 (`docs/assembly-scope.md` §6
      // `[24]`/appendix item 2/`[17]`): the root's own `occurrence_path: []`
      // instance (always present - `get_assembly_mesh`'s own docstring)
      // used to be skipped here *unconditionally*, since [_syncMeshNode]
      // always covered the root's own content regardless of focus. Now that
      // [_syncMeshNode] shows the *focused* Part's content instead once
      // something is focused, skipping it unconditionally would make the
      // root's own geometry vanish entirely (not just become
      // non-interactive - a real, worse-than-before regression this stage
      // closes) rather than fading to context like every other peer/parent
      // already does via [assemblyInstanceOpacity] below. Skip it only
      // while nothing is focused, when [_syncMeshNode] genuinely does cover
      // it - the exact same condition [_syncMeshNode]'s own `focusTransform`
      // is identity for.
      if (instance.occurrencePath.isEmpty && focusedPath.isEmpty) continue;
      // Assembly support Phase 20: the currently-focused Occurrence's own
      // placed instance is now covered by [_syncMeshNode]'s own
      // focus-transform-aware render path instead (its content is what
      // [widget.bodies] fetches once focused - see that method's own
      // `effectiveBodyOpacity`/`focusTransform` doc comment) - skipping it
      // here mirrors the root's own `occurrencePath.isEmpty` skip
      // immediately above, exactly the same "already covered elsewhere"
      // reasoning, just for whichever Occurrence is focused instead of
      // always the root. An exact match only - a *nested* child instance
      // one level deeper is still a distinct, still-live placed instance
      // this loop must keep rendering normally.
      if (focusedPath.isNotEmpty && pathEquals(instance.occurrencePath, focusedPath)) continue;
      // Edit Alone: everything outside the target (siblings, ancestors, the root's own context) is not drawn.
      if (widget.soloFocus && !soloFocusShowsInstance(instance.occurrencePath, focusedPath)) continue;
      // Assembly support Phase 3b/4: an instance somewhere along its own
      // chain has been Hidden - the same "genuinely absent, not merely
      // deprioritized" contract [PartViewport.bodiesHidden] already applies
      // to a Part's own Bodies.
      if (instance.hidden) continue;
      // Fixed (§5 appendix item 4): was `instance.partId == focusedPartId`
      // (an exact target-Part match) - see [isOccurrencePathWithinFocus]'s
      // own doc comment for why that read a genuinely nested instance the
      // same as a peer/parent.
      final fade = widget.assemblyContextOnly
          ? kNonPrimaryAssemblyOpacity
          : assemblyInstanceOpacity(
              focusActive: focusedPath.isNotEmpty,
              isFocusedInstance: isOccurrencePathWithinFocus(instance.occurrencePath, focusedPath),
            );
      final transform = matrix4FromRigidTransform(instance.worldTransform);
      final occurrenceKey = instance.occurrencePath.join('/');
      // Bug report (assembly testing): "a colour disc that when tapped
      // allows user to select the colour of that part" - [instance.color]
      // (`Occurrence.color`, echoed straight from the backend) reuses
      // [buildAssemblyInstanceNode]'s own pre-existing `tint` param, until
      // now only ever fed [kMatePreviewTint] - `null` (no override) leaves
      // that builder's own neutral default tint exactly as it always was.
      for (final partGeometry in widget.assemblyGeometry) {
        if (partGeometry.partId != instance.partId) continue;
        for (final body in partGeometry.bodies) {
          if (!isRenderableAssemblyBody(body)) continue;
          if (body.mesh.vertices.isEmpty) continue;
          final sectionKey = '$occurrenceKey/${body.bodyId}';
          var displayMesh = body.mesh;
          var nodeTransform = transform;
          MeshDto? cutCapMesh;
          if (enabledSections.isNotEmpty) {
            final accurate = widget.sectionPreviewMeshes[sectionKey];
            if (accurate != null) {
              // Sectioning Tool (assembly-testing bug fix: "Section in
              // assembly doesn't section parts") - the backend already
              // places a placed-Occurrence's own trimmed Body into world
              // space (`app.document.section.compute_section_mesh`'s own
              // assembly-aware fix), so this renders it as-is, with the
              // identity transform, rather than double-applying [transform]
              // on top of an already-placed result.
              final cutFaceIds = widget.sectionPreviewCutFaceIds[sectionKey] ?? const <int>{};
              final (bodyPart, capPart) = splitMeshByCutFaces(accurate, cutFaceIds);
              displayMesh = bodyPart;
              nodeTransform = vm.Matrix4.identity();
              if (capPart.triangleIndices.isNotEmpty) cutCapMesh = capPart;
            }
            // else: the accurate result for this instance hasn't settled
            // yet (still debounced, or this Body genuinely misses every
            // enabled plane) - renders the full, unclipped instance rather
            // than attempting [_applySectionToMesh]'s own client-side
            // `approximateClipMesh` fallback, which clips in the mesh's own
            // local frame; doing the same here would need every vertex
            // pre-transformed into world space each frame during a drag, a
            // real per-frame cost this first pass defers (a short-lived gap
            // during an active drag, not a correctness issue - the accurate
            // result settles ~200ms after the gizmo is released, same as
            // the root Part's own bodies).
          }
          if (displayMesh.triangleIndices.isEmpty) continue;
          // Bug fix ("Select Other" preview dimming): same per-body
          // `kSelectOtherDimOpacity` dimming `_syncMeshNode` applies to the
          // root Part's own Bodies, applied here for a placed-instance Body -
          // `math.min` composes with the existing focus-fade `opacity`
          // (`assemblyInstanceOpacity`) above without fighting it.
          final highlightOverride = widget.highlightOverride;
          final dimmedForSelectOther = highlightOverride != null &&
              !_isHighlightOwner(highlightOverride, bodyId: body.bodyId, occurrenceId: occurrenceKey);
          // The Appearance tool (V3): a painted instance wears its whole look, split per face when its faces differ.
          // The View menu's override (when on) beats the look, the colour disc and a scene's colours, and covers sub-parts
          // and sub-assemblies alike.
          final look = widget.assemblyInstanceLooks[occurrenceKey];
          final resolved = resolveInstanceLook(
            override: widget.appearanceOverride,
            hasLook: look != null && !look.isEmpty,
            tintHex: instance.color,
            fade: fade,
            dim: dimmedForSelectOther,
          );
          final effectiveOpacity = resolved.opacity;
          final resolvedTint = resolved.colourHex == null ? null : vector4FromHex(resolved.colourHex!).xyz;
          final node = resolved.useLook
              ? buildLookedInstanceNode(
                  displayMesh,
                  bodyId: body.bodyId,
                  look: look!,
                  localTransform: nodeTransform,
                  opacity: effectiveOpacity,
                  defaultColour: resolvedTint,
                )
              : buildAssemblyInstanceNode(
                  displayMesh,
                  localTransform: nodeTransform,
                  opacity: effectiveOpacity,
                  tint: resolvedTint,
                  roughness: widget.roughness,
                  metallic: ScenePreferences.fixedMetallic,
                );
          scene.add(node);
          _assemblyInstanceNodes[sectionKey] = node;
          if (cutCapMesh != null) {
            final capGeometry = geometryFromMesh(cutCapMesh, doubleSidedWinding: true);
            final capMaterial = NormalDepthUnlitMaterial()
              ..alphaMode = AlphaMode.opaque
              ..baseColorFactor = vm.Vector4(0.85, 0.55, 0.15, 1.0);
            final capNode = Node(mesh: Mesh(capGeometry, capMaterial));
            scene.add(capNode);
            _assemblyInstanceSectionCutCapNodes[sectionKey] = capNode;
          }
        }
      }
    }
  }

  /// Test report item 3 (New Mate ghost preview): [_assemblyInstanceNodes]' own sibling for
  /// [PartViewport.matePreviewMembers] - same "clear, then rebuild wholesale" shape. One ghost per Body of every placed
  /// instance that belongs to a previewed occurrence ([matePreviewGhosts]): a sub-assembly occurrence has no bodies of its
  /// own, so its nested leaf instances are what render, and followers the solve moves are ghosted alongside the driven one.
  void _syncMatePreviewNode() {
    final scene = _scene;
    if (scene == null) return;
    for (final node in _matePreviewNodes.values) {
      scene.remove(node);
    }
    _matePreviewNodes = {};
    if (widget.matePreviewMembers.isEmpty) return;
    final ghosts = matePreviewGhosts(
      instances: widget.assemblyInstances,
      members: widget.matePreviewMembers,
      focusedPath: widget.focusedOccurrencePath,
      focusWorld: widget.focusWorldTransformMatrix,
    );
    for (final ghost in ghosts) {
      final key = ghost.instance.occurrencePath.join('/');
      for (final partGeometry in widget.assemblyGeometry) {
        if (partGeometry.partId != ghost.instance.partId) continue;
        for (final body in partGeometry.bodies) {
          if (!isRenderableAssemblyBody(body)) continue;
          if (body.mesh.vertices.isEmpty) continue;
          final node = buildAssemblyInstanceNode(
            body.mesh,
            localTransform: ghost.world,
            opacity: kMatePreviewOpacity,
            tint: kMatePreviewTint,
          );
          scene.add(node);
          _matePreviewNodes['$key/${body.bodyId}'] = node;
        }
      }
    }
  }

  /// Bug fix (assembly testing: "pattern component tool should show a ghost
  /// preview of the patterned components in their forecast positions") -
  /// [_syncMatePreviewNode]'s own sibling for [PartViewport.
  /// componentPatternPreviewInstances]: same "clear, then rebuild wholesale"
  /// shape, reusing the same [kMatePreviewOpacity]/[kMatePreviewTint] "not
  /// placed yet, only a proposal" styling, just one ghost per forecast
  /// instance instead of at most one.
  void _syncComponentPatternPreviewNodes() {
    final scene = _scene;
    if (scene == null) return;
    for (final node in _componentPatternPreviewNodes) {
      scene.remove(node);
    }
    _componentPatternPreviewNodes = [];
    for (final preview in widget.componentPatternPreviewInstances) {
      for (final partGeometry in widget.assemblyGeometry) {
        if (partGeometry.partId != preview.partId) continue;
        for (final body in partGeometry.bodies) {
          if (!isRenderableAssemblyBody(body)) continue;
          if (body.mesh.vertices.isEmpty) continue;
          final node = buildAssemblyInstanceNode(
            body.mesh,
            localTransform: preview.worldTransform,
            opacity: kMatePreviewOpacity,
            tint: kMatePreviewTint,
          );
          scene.add(node);
          _componentPatternPreviewNodes.add(node);
        }
      }
    }
  }

  /// Bug fix (bug report: "on child parts, dynamic highlight is not
  /// working on edges and edges do not appear to render"):
  /// [_syncAssemblyInstanceNodes]' own edge-polyline sibling -
  /// [_syncEdgesNode]'s identical role (gated on [ViewportRenderModeX.
  /// showsEdges]/[PartViewport.bodiesHidden], with the same shaded-with-
  /// edges towards-camera bias), just for placed-instance geometry instead
  /// of [PartViewport.bodies]. Mirrors [_syncAssemblyInstanceNodes]'s own
  /// instance/Body traversal (skip an empty `occurrencePath` - the root
  /// Part's own content, already covered by [_syncEdgesNode] - and skip a
  /// Hidden instance) rather than [previewOverlayMesh]/[coarseOverlayMeshes]
  /// substitution, neither of which has any placed-instance equivalent (a
  /// live-edit preview only ever touches this root Part's own Bodies).
  void _syncAssemblyInstanceEdgesNode() {
    final scene = _scene;
    if (scene == null) return;
    for (final node in _assemblyInstanceEdgesNodes.values) {
      scene.remove(node);
    }
    _assemblyInstanceEdgesNodes = {};
    _edgeEntries.removeWhere((e) => e.instances && !e.ghost);
    _instanceEdgeCache.beginPass();
    try {
      if (!widget.renderMode.showsEdges) return;
      if (widget.bodiesHidden) return;
      final biased = widget.renderMode == ViewportRenderMode.shadedWithEdges;
      // Assembly support Phase 20 Stage 4: mirrors [_syncAssemblyInstanceNodes]'s
      // own identical fix - the root's own `occurrence_path: []` instance
      // stays skipped only while nothing is focused (covered by
      // [_syncEdgesNode] in that case), so its edges keep rendering as
      // context rather than vanishing once something else is focused.
      final focusedPath = widget.focusedOccurrencePath;
      final sectionSig = sectionSignature(widget.sectionPlanes);
      for (final instance in widget.assemblyInstances) {
        if ((instance.occurrencePath.isEmpty && focusedPath.isEmpty) || instance.hidden) continue;
        // The focused instance's edges come from [_syncEdgesNode] (its live bodies), as its faces do in [_syncAssemblyInstanceNodes]:
        // drawing them again from the assembly mesh, fetched when the focus began, showed the old outline next to every edit made
        // under Edit Alone / Make Focus (bug report 2026-12-16).
        if (focusedPath.isNotEmpty && pathEquals(instance.occurrencePath, focusedPath)) continue;
        if (widget.soloFocus && !soloFocusShowsInstance(instance.occurrencePath, focusedPath)) continue;
        final transform = matrix4FromRigidTransform(instance.worldTransform);
        final occurrenceKey = instance.occurrencePath.join('/');
        for (final partGeometry in widget.assemblyGeometry) {
          if (partGeometry.partId != instance.partId) continue;
          for (final body in partGeometry.bodies) {
            if (!isRenderableAssemblyBody(body)) continue;
            // A2: without a section, every instance of a Part body shares one geometry in the Part's own space and
            // only its node transform differs. A section clips in world space, so the segments become
            // instance-specific: keyed by the instance and the planes, rebuilt only when the section changes.
            final sectioned = sectionSig.isNotEmpty;
            final geom = _instanceEdgeCache.obtain(
              EdgeBatchKey(
                partId: partGeometry.partId,
                bodyId: body.bodyId,
                instanceKey: sectioned ? occurrenceKey : '',
                sectionSignature: sectionSig,
              ),
              body.mesh,
              () => _edgeGeomFor(
                sectioned
                    ? clippedEdgePositions(body.mesh.edges, transform, widget.sectionPlanes)
                    : edgePositions(body.mesh.edges),
              ),
            );
            if (geom.segmentCount == 0) continue;
            final node = _addBatchedEdgesNode(
              scene,
              geom,
              sectioned ? vm.Matrix4.identity() : transform,
              biased: biased,
              instances: true,
            );
            _assemblyInstanceEdgesNodes['$occurrenceKey/${body.bodyId}'] = node;
          }
        }
      }
    } finally {
      _instanceEdgeCache.endPass();
    }
  }

  /// `docs/lod-strategy/01-design.md` SS5 chunk 5, flow 1: rebuilds
  /// [_transientMeshNodes] from scratch - removes every Node it built last
  /// time from [scene] first (same "clear, then rebuild" shape [_meshNodes]
  /// itself uses), then builds one filled-faces [Node] per [PartViewport.
  /// transientCoarsePreviewBodies] entry - always the same coarse-pending
  /// tint [_syncMeshNode]'s own `isCoarseOverlay` branch uses (these are, by
  /// definition, always coarse), always double-sided (translucent). Gated
  /// by the same [ViewportRenderModeX.showsFilledFaces]/[PartViewport.
  /// bodiesHidden] checks the real Bodies loop uses, so toggling either one
  /// off hides a not-yet-created Feature's own preview too, matching what a
  /// user would expect ("hide bodies" hides everything currently rendered,
  /// not just persisted geometry) - the clear above still runs first either
  /// way, so switching *into* that state promptly removes any nodes already
  /// in the scene rather than leaving them stranded.
  void _syncTransientPreviewNodes(Scene scene) {
    for (final node in _transientMeshNodes.values) {
      scene.remove(node);
    }
    _transientMeshNodes = {};
    _previewFaceCache.beginPass();
    try {
      _addTransientPreviewNodes(scene);
    } finally {
      _previewFaceCache.endPass();
    }
  }

  void _addTransientPreviewNodes(Scene scene) {
    if (!widget.renderMode.showsFilledFaces || widget.bodiesHidden) return;
    // Assembly support Phase 20: a not-yet-committed Feature preview is
    // still the focused Part's own local content (same reasoning as
    // [_syncMeshNode]'s own identical `focusTransform` - see that method's
    // doc comment) - placed at the same world position its eventual real
    // Body will land at once confirmed.
    final focusTransform = widget.focusWorldTransformMatrix ?? vm.Matrix4.identity();
    for (final body in widget.transientCoarsePreviewBodies) {
      final mesh = body.mesh;
      if (mesh.vertices.isEmpty) continue;
      final geometry = geometryFromMesh(mesh, doubleSidedWinding: true);
      final material = NormalDepthUnlitMaterial()
        ..alphaMode = AlphaMode.blend
        ..baseColorFactor = vm.Vector4(0.25, 0.55, 1.0, 0.45);
      final node = Node(mesh: Mesh(geometry, material))..localTransform = focusTransform;
      scene.add(node);
      _transientMeshNodes[body.bodyId] = node;
    }
    for (final body in widget.previewExtraBodies) {
      final mesh = body.mesh;
      if (mesh.vertices.isEmpty) continue;
      final material = NormalDepthUnlitMaterial()
        ..alphaMode = AlphaMode.blend
        ..baseColorFactor = widget.previewChosenBodyIds.contains(body.bodyId) ? _selectedColor : vm.Vector4(1.0, 0.65, 0.0, 0.45);
      final geometry = _previewFaceCache.obtain(
        EdgeBatchKey(partId: '', bodyId: body.bodyId, sectionSignature: ''),
        mesh,
        () => geometryFromMesh(mesh, doubleSidedWinding: true),
      );
      final node = Node(mesh: Mesh(geometry, material))..localTransform = focusTransform;
      scene.add(node);
      _transientMeshNodes['preview:${body.bodyId}'] = node;
    }
  }

  /// On-device feedback ("zoom level is clamped in the 3d sketcher... user
  /// cannot see a sketch above a certain size"): [OrbitCamera.
  /// setZoomBoundsForRadius] used to be driven only by [bodyBounds] (a
  /// reference Body's own bounding-sphere radius, or 0/defaults with no
  /// Body at all) - a Sketch drawn larger than whatever that implied never
  /// widened [OrbitCamera.maxDistance] to match, so the camera could never
  /// zoom out far enough to frame it. Combines [bodyBounds] with every
  /// currently-rendered Sketch's own drawn-geometry extent
  /// ([boundsOfPoints] over [widget.sketchGeometries]' world-space
  /// `points`), the same per-content (not one-size-fits-all) zoom floor
  /// `SketchViewport.zoomToFit`/`minZoomFor` already give the flat 2D
  /// canvas. Called from both [_syncMeshNode] (whenever [widget.bodies]
  /// changes) and [_syncSketchNodes] (whenever [widget.sketchGeometries]
  /// changes) so either growing large enough re-widens the bound, not just
  /// whichever one happens to trigger a rebuild first.
  ///
  /// Bug fix (bug report: "cannot zoom out sufficiently to view a 150mm x
  /// 200mm plate", after the assembly rollout): also folds in
  /// [_assemblyInstanceBounds] - a document that's purely an assembly
  /// *container* (every real Body living on a placed Occurrence's own Part,
  /// none on this root Part itself) left [bodyBounds] permanently null, so
  /// [OrbitCamera.maxDistance] never widened past its tiny hardcoded
  /// default (300 world units) no matter how large the actual assembly was.
  /// [_syncAssemblyInstanceNodes]'s own doc comment explains why *that*
  /// method deliberately never touches the camera's target/orientation -
  /// this doesn't either: [OrbitCamera.setZoomBoundsForRadius] only ever
  /// widens/narrows which zoom levels are *reachable*, exactly like the
  /// Sketch-bounds case above already relies on, never moving the camera's
  /// own current position on its own.
  void _syncZoomBounds(MeshBounds? bodyBounds, {bool keepSize = false}) {
    // The sketch grid's corners count as sketch content: the camera's depth
    // range is fitted to these bounds, and the grid must not be clipped.
    final sketchPoints = [
      ...widget.sketchGeometries.values.expand(_pointsAndEnds),
      ..._sketchGridCorners(),
    ];
    final sketchBounds = boundsOfPoints(sketchPoints);
    final assemblyBounds = _assemblyInstanceBounds();
    final bodyRadius = bodyBounds?.boundingSphereRadius ?? 0;
    final sketchRadius = sketchBounds?.boundingSphereRadius ?? 0;
    final assemblyRadius = assemblyBounds?.boundingSphereRadius ?? 0;
    var radius = math.max(bodyRadius, math.max(sketchRadius, assemblyRadius));
    // Center paired with whichever bound actually contributed [radius] above
    // - see [OrbitCamera.setZoomBoundsForRadius]'s own doc comment for why
    // this (not [OrbitCamera.target]) drives near-clip against the real
    // geometry's own extent.
    var center = radius <= 0
        ? null
        : (radius == assemblyRadius
            ? assemblyBounds!.center
            : (bodyRadius >= sketchRadius ? bodyBounds!.center : sketchBounds!.center));
    if (_spaceBounds case final space?) {
      final all = center == null ? space : _enclosingBounds(MeshBounds(center: center, boundingSphereRadius: radius), space)!;
      radius = all.boundingSphereRadius;
      center = all.center;
    }
    if (keepSize) {
      _camera.setZoomBoundsKeepingSize(radius, center: center);
    } else {
      _camera.setZoomBoundsForRadius(radius, center: center);
    }
    // The orbit sphere must clear the scene or the camera sits inside a long part - see
    // [OrbitCamera.keepOrbitOutsideScene] (the visible window at the target is preserved).
    _camera.keepOrbitOutsideScene();
  }

  /// [_syncZoomBounds]'s assembly-geometry input - every visible instance's
  /// own real mesh vertices, each transformed into world space by
  /// [matrix4FromRigidTransform] the same way [_syncAssemblyInstanceNodes]/
  /// [_worldTrianglesForOccurrence] already place that same geometry for
  /// rendering/hit-testing, unioned into one world-space AABB. Skips a
  /// Hidden instance exactly like [_syncAssemblyInstanceNodes] does. Returns
  /// `null` when nothing is visible, same null-when-empty contract as
  /// [boundsOfMesh]/[boundsOfBodies]/[boundsOfPoints].
  ///
  /// Bug fix ("Reset view doesn't set the correct zoom level considering
  /// the size of parts contained within the assembly"): this used to union
  /// each Body's own *bounding-sphere* radius, re-padded out to an
  /// axis-aligned cube (`worldCenter ± Vector3.all(radius)`) at every
  /// instance's own world position - deliberately rotation-safe (a rigid
  /// transform maps a sphere to a congruent sphere, so unlike transforming
  /// the local AABB's own corner points, this could never under-bound a
  /// rotated instance), but for anything elongated rather than roughly
  /// cube-shaped (a long bracket, a shaft, a plate) that same safety margin
  /// padded every axis out to the body's own *longest* dimension, not its
  /// actual width/depth - compounding across every instance in the
  /// assembly into a badly over-estimated overall radius, and so a "Reset
  /// view" zoomed out far past what the assembly's real extent needed.
  /// Transforming every real vertex directly and taking the AABB of the
  /// results is exact regardless of rotation (no corner-point
  /// approximation to under-bound in the first place) - slower per call
  /// than reusing each Body's own precomputed bounding-sphere radius, but
  /// this is only ever called from an explicit "Reset view" press or a
  /// geometry (re)load, never from a per-frame/per-drag hot path the way
  /// gizmo sizing is.
  ///
  /// [forFraming]: the bounds the camera is aimed at (the first frame, Fit / Reset, following a moved geometry). The sketcher's
  /// context is only there to look at, so it is left out of those (the camera stays on the sketch and its bodies); zoom range and
  /// clipping still count it, so it can be zoomed out to and is never cut off.
  MeshBounds? _assemblyInstanceBounds({bool forFraming = false}) {
    if (forFraming && widget.assemblyContextOnly) return null;
    vm.Vector3? min;
    vm.Vector3? max;
    for (final instance in widget.assemblyInstances) {
      if (instance.occurrencePath.isEmpty || instance.hidden) continue;
      if (widget.soloFocus && !soloFocusShowsInstance(instance.occurrencePath, widget.focusedOccurrencePath)) continue;
      final transform = matrix4FromRigidTransform(instance.worldTransform);
      for (final partGeometry in widget.assemblyGeometry) {
        if (partGeometry.partId != instance.partId) continue;
        for (final body in partGeometry.bodies) {
          if (!isRenderableAssemblyBody(body)) continue;
          for (final point in meshExtentPoints(body.mesh)) {
            final world = transform.transformed3(point);
            min = min == null
                ? world
                : vm.Vector3(math.min(min.x, world.x), math.min(min.y, world.y), math.min(min.z, world.z));
            max = max == null
                ? world
                : vm.Vector3(math.max(max.x, world.x), math.max(max.y, world.y), math.max(max.z, world.z));
          }
        }
      }
    }
    if (min == null || max == null) return null;
    return MeshBounds(center: (min + max) * 0.5, boundingSphereRadius: (max - min).length * 0.5);
  }

  /// Stage 11: rebuilds [_edgesNodes] from [PartViewport.bodies]' real OCCT
  /// edge polylines (see [edgeSegmentsFromMesh]) whenever
  /// [ViewportRenderModeX.showsEdges] is set - independent of whether the
  /// filled-faces Nodes above are also present, since `wireframe` mode shows
  /// edges at all. A1/A2: one batched geometry per Part body, cached by [_rootEdgeCache]; `shadedWithEdges` gets its
  /// towards-camera depth offset per frame ([_updateBatchedEdges], see [kEdgeDepthBias]), so nothing here depends on
  /// the camera and a camera move never calls this. Mesh, render-mode, section and visibility changes still do.
  ///
  /// Bug report (Section tool: "the triad should remain [usably sized] on
  /// screen ... normal panning, zooming, orbiting works when not dragging
  /// the triad"): the section gizmo/plane-quad's constant-on-screen-size
  /// scaling (`section_gizmo.dart`'s `_sectionGizmoWorldScale`) depends on
  /// the *current* camera position the exact same way [_syncEdgesNode]'s
  /// own towards-camera bias does - resynced alongside it, once per
  /// completed camera-moving gesture, from the same call sites, rather
  /// than duplicating each one. Skips the (comparatively pricier) full
  /// [_syncSectionNodes] rebuild whenever there's no section quad/gizmo
  /// currently on screen to rescale.
  void _resyncCameraDependentOverlays() {
    // A2: the edges are no longer here. Their depth offset is applied per frame by [_updateBatchedEdges], so a
    // camera move rebuilds nothing (it used to rebuild every edge node at each gesture end and each turntable tick).
    if (_sectionGizmoNode != null || _sectionQuadNodes.isNotEmpty) _syncSectionNodes();
  }

  void _syncEdgesNode() {
    final scene = _scene;
    if (scene == null) return;
    for (final node in _edgesNodes.values) {
      scene.remove(node);
    }
    _edgesNodes = {};
    _edgeEntries.removeWhere((e) => !e.instances && !e.ghost);
    _rootEdgeCache.beginPass();
    try {
      if (!widget.renderMode.showsEdges) return;
      // On-device feedback: see _syncMeshNode's identical bodiesHidden gate.
      if (widget.bodiesHidden) return;
      final biased = widget.renderMode == ViewportRenderMode.shadedWithEdges;
      // Assembly support Phase 20 Stage 4: found while closing appendix item
      // [17] - [widget.bodies] renders its filled faces at [focusTransform]
      // ([_syncMeshNode]) but this wireframe overlay never got the same
      // treatment, which would have misaligned it against the focused Part's
      // own real position the instant [_syncMeshNode]'s own fix (Stage 1)
      // landed. Same reasoning as that method's own `focusTransform` local.
      final focusTransform = widget.focusWorldTransformMatrix ?? vm.Matrix4.identity();
      final sectionSig = sectionSignature(widget.sectionPlanes);
      var totalSegments = 0;
      for (final body in [...widget.bodies, if (widget.previewExtraEdges) ...widget.previewExtraBodies]) {
        // See _syncMeshNode's identical substitution for why - keeps the
        // wireframe/shaded-with-edges overlay consistent with whichever mesh
        // (stable or preview) that Body's filled faces are actually showing.
        // Deliberately not renderMirrorCorrectedMesh - see _syncMeshNode's
        // identical reversion for why.
        final mesh = (widget.previewOverlayMesh != null && body.bodyId == widget.previewOverlayBodyId)
            ? widget.previewOverlayMesh!
            : widget.coarseOverlayMeshes[body.bodyId] ?? body.mesh;
        final geom = _rootEdgeCache.obtain(
          EdgeBatchKey(partId: '', bodyId: body.bodyId, sectionSignature: sectionSig),
          mesh,
          () => _edgeGeomFor(clippedEdgePositions(mesh.edges, null, widget.sectionPlanes)),
        );
        if (geom.segmentCount == 0) continue;
        final node = _addBatchedEdgesNode(scene, geom, focusTransform, biased: biased, instances: false);
        _edgesNodes[body.bodyId] = node;
        totalSegments += geom.segmentCount;
      }
      debugPrint(
        '[PartViewport][RenderDebug] edges: renderMode=${widget.renderMode} biased=$biased '
        'kEdgeDepthBias=$kEdgeDepthBias segments=$totalSegments bodies=${_edgesNodes.length} '
        'cameraPosition=${_camera.position} cameraDistance=${_camera.distance}',
      );
    } finally {
      _rootEdgeCache.endPass();
    }
  }

  /// A2: the cached value for one body's edges: the batched geometry plus its centre and segment count.
  _EdgeGeom _edgeGeomFor(Float32List positions) => _EdgeGeom(
        geometry: positions.isEmpty ? null : buildBatchedEdgesGeometry(positions),
        localCentre: edgePositionsCentre(positions),
        segmentCount: positions.length ~/ 6,
      );

  /// A1: adds one batched edge [Node] for [positions] (six floats per segment, in the space [base] places) and
  /// records it for the per-frame update. The depth bias of `shadedWithEdges` is a per-frame node offset towards the
  /// camera ([_updateBatchedEdges]), no longer baked into the points.
  Node _addBatchedEdgesNode(
    Scene scene,
    _EdgeGeom geom,
    vm.Matrix4 base, {
    required bool biased,
    required bool instances,
  }) {
    final geometry = geom.geometry!;
    final node = buildBatchedEdgesNode(geometry, color: widget.renderMode.edgeColor)..localTransform = base;
    scene.add(node);
    _edgeEntries.add(
      _EdgeEntry(
        node: node,
        geometry: geometry,
        base: base,
        worldCentre: base.transformed3(geom.localCentre),
        segmentCount: geom.segmentCount,
        biased: biased,
        instances: instances,
      ),
    );
    return node;
  }

  /// A1: runs before every [Scene.render] (from [_ScenePainter.paint]): sets each batched edge geometry's world-space
  /// width so the line draws [kEdgeStrokeWidth] pixels wide (orthographic: exact; perspective: exact at the node's
  /// distance, see [worldUnitsPerPixel]) and offsets `shadedWithEdges` nodes towards the camera. Nothing is rebuilt.
  void _updateBatchedEdges(Size canvasSize) {
    if (_edgeEntries.isEmpty) {
      ControlsPreferences.visibleEdgeSegments = 0;
      return;
    }
    final totalSegments = _edgeEntries.fold<int>(0, (sum, e) => sum + e.segmentCount);
    ControlsPreferences.visibleEdgeSegments = totalSegments;
    final hide = shouldHideEdges(
      enabled: ControlsPreferences.hideEdgesWhileMoving,
      moving: _viewMoving,
      segmentCount: totalSegments,
      limit: ControlsPreferences.edgeLimit,
    );
    final camera = _camera;
    final cameraPosition = camera.position;
    final perspective = camera.isPerspective;
    final orthoUnits = worldUnitsPerPixel(
      perspective: false,
      viewportHeight: canvasSize.height,
      halfHeight: camera.halfHeight,
    );
    // A geometry shared by several nodes (A2) has one width: in perspective, taken at the mean distance of the nodes
    // that share it, so it neither flip-flops between them nor favours one.
    final distanceSums = <LineSegmentsGeometry, (double, int)>{};
    if (perspective) {
      for (final entry in _edgeEntries) {
        final (sum, count) = distanceSums[entry.geometry] ?? (0.0, 0);
        distanceSums[entry.geometry] = (sum + (entry.worldCentre - cameraPosition).length, count + 1);
      }
    }
    for (final entry in _edgeEntries) {
      entry.node.visible = !hide;
      if (hide) continue;
      final units = perspective
          ? worldUnitsPerPixel(
              perspective: true,
              viewportHeight: canvasSize.height,
              fovRadiansY: camera.fovRadiansY,
              distance: distanceSums[entry.geometry]!.$1 / distanceSums[entry.geometry]!.$2,
            )
          : orthoUnits;
      final next = nextEdgeWidth(entry.geometry.width, edgeWorldWidth(kEdgeStrokeWidth, units));
      if (next != null) entry.geometry.width = next;
      if (entry.biased) {
        entry.node.localTransform = offsetTransform(
          entry.base,
          edgeDepthOffset(entry.worldCentre, cameraPosition, kEdgeDepthBias),
        );
      }
    }
  }

  /// C5: true if [plane] is highlighted - either the single "just tapped,
  /// its context sheet is open" plane ([PartViewport.selectedPlane], the
  /// pre-C5 controlled-widget flow), or a `referencePlane` entry in
  /// [PartViewport.selectedEntities] (the Selection-mode multi-select flow -
  /// see [PartScreen._onPlaneTap]'s own doc comment for which of the two
  /// applies when).
  bool _isPlaneSelected(ReferencePlaneKind plane) =>
      plane == widget.selectedPlane ||
      widget.selectedEntities.any(
        // Origin O3a: another part's plane (picked from its tree row for Measure) is not the drawn one.
        (e) => e.kind == SelectionEntityKind.referencePlane && e.referencePlaneKind == plane && e.occurrenceId.isEmpty,
      );

  /// C5: mirrors [_isPlaneSelected] for a created Plane's own Feature id.
  bool _isCreatePlaneSelected(String featureId) =>
      featureId == widget.selectedCreatePlaneFeatureId ||
      widget.selectedEntities.any(
        (e) => e.kind == SelectionEntityKind.createPlane && e.planeFeatureId == featureId,
      );

  double _lastReferencePlaneHalfSize = referencePlaneSize / 2;

  /// Half the side of the default planes in world units, for the view as it is now ([OrbitCamera.referencePlaneHalfSizeAt]); as it last was
  /// while the origin is behind the camera.
  double get _referencePlaneHalfSize {
    final now = _viewportSize.isEmpty
        ? null
        : _camera.referencePlaneHalfSizeAt(originWorldPoint(widget.focusWorldTransformMatrix), _viewportSize);
    return _lastReferencePlaneHalfSize = now ?? _lastReferencePlaneHalfSize;
  }

  /// Before every render: the default planes, and a highlight on one, get their size for the view as it is now.
  void _updateReferencePlanes(Size canvasSize) {
    final focus = widget.focusWorldTransformMatrix, half = _referencePlaneHalfSize, camera = _camera.cameraFor(canvasSize);
    for (final MapEntry(key: plane, value: node) in _planeNodes.entries) {
      final transform = referencePlaneTransform(plane, half, focus: focus);
      node.localTransform = transform;
      for (final primitive in node.mesh?.primitives ?? const <MeshPrimitive>[]) {
        if (primitive.geometry case final PolylineGeometry border) border.updateForCamera(CameraInNode(camera, transform), canvasSize);
      }
    }
    for (final node in [if (_hoverNode case final hover?) hover, ..._treeHoverNodes]) {
      for (final plane in ReferencePlaneKind.values) {
        if (node.name == _referencePlaneHighlightName(plane)) node.localTransform = referencePlaneTransform(plane, half, focus: focus);
      }
    }
  }

  static String _referencePlaneHighlightName(ReferencePlaneKind plane) => 'reference-plane-highlight-${plane.apiValue}';

  /// Rebuilds all three reference-plane nodes from scratch - cheap enough
  /// (three small rectangles) to redo wholesale on every selection change,
  /// rather than reaching into [UnlitMaterial] to mutate an existing node's
  /// tint in place.
  void _syncReferencePlaneNodes() {
    _camera.referencePlanesAt = ReferencePlaneKind.values.any((plane) => !widget.hiddenReferencePlanes.contains(plane) || _isPlaneSelected(plane))
        ? originWorldPoint(widget.focusWorldTransformMatrix)
        : null;
    final scene = _scene;
    if (scene == null) return;
    for (final node in _planeNodes.values) {
      scene.remove(node);
    }
    // Origin O3a (code review): under Make Focus the default planes are the focused part's, placed by the focus transform as its
    // Origin point and axes ([originScreenGeometry]) and its created planes ([_syncCreatePlaneNodes]) are: Measure sends them as
    // that part's `origin_item`.
    final focusTransform = widget.focusWorldTransformMatrix;
    _planeNodes = {
      for (final plane in ReferencePlaneKind.values)
        if (!widget.hiddenReferencePlanes.contains(plane) || _isPlaneSelected(plane))
          plane: buildReferencePlaneNode(
            plane,
            selected: _isPlaneSelected(plane),
            ghost: widget.hiddenReferencePlanes.contains(plane),
          )
            ..localTransform = referencePlaneTransform(plane, _referencePlaneHalfSize, focus: focusTransform),
    };
    for (final node in _planeNodes.values) {
      scene.add(node);
    }
  }

  /// Mirrors [_syncReferencePlaneNodes]: rebuilds every Sketch's geometry
  /// node from scratch from [PartViewport.sketchGeometries] - relies on the
  /// widget's own contract (see its doc comment) that a new `Map` instance
  /// only arrives when content genuinely changed, so this never runs more
  /// often than that.
  void _syncSketchNodes() {
    final scene = _scene;
    if (scene == null) return;
    for (final node in _sketchNodes.values) {
      scene.remove(node);
    }
    // Assembly support Phase 20 Stage 4: [widget.sketchGeometries] is the
    // focused Part's own local data (same reasoning as [_syncMeshNode]'s
    // own `focusTransform`) - without this, a Sketch's drawn geometry
    // would keep rendering at identity while the Bodies it's anchored to
    // moved to their real focused-Part position.
    final focusTransform = widget.focusWorldTransformMatrix ?? vm.Matrix4.identity();
    _sketchNodes = {
      for (final entry in widget.sketchGeometries.entries)
        if (!entry.value.isEmpty)
          entry.key: buildSketchGeometryNode(
            entry.key,
            entry.value,
            entityColors: widget.sketchEntityColors,
          )..localTransform = _sketchGeometryTransform(focusTransform),
    };
    _sketchLiftSide = _currentSketchPlaneSide();
    for (final node in _sketchNodes.values) {
      scene.add(node);
    }
    // Bug fix ("zoom level is clamped in the 3d sketcher"): a Sketch's own
    // drawn geometry growing large enough to need a wider zoom-out bound
    // must re-widen it immediately, not wait for [widget.bodies] to also
    // happen to change (which, for a bare Sketch with no reference Body, it
    // never will) - see [_syncZoomBounds]'s own doc comment.
    _syncZoomBounds(boundsOfBodies(widget.bodies));
  }

  /// Which side of the active sketch plane the camera was on when the sketch nodes were last placed - see
  /// [kSketchGeometryLift]. Null while not sketching.
  double? _sketchLiftSide;

  double? _currentSketchPlaneSide() {
    final basis = widget.sketchPlaneBasis;
    return basis == null ? null : sketchPlaneCameraSide(basis, _camera.position);
  }

  /// The Sketch geometry's node transform: [focusTransform], plus a small lift toward the camera along the active
  /// sketch plane's normal so the lines/points/fill never share depth with a Body face lying in that plane (see
  /// [kSketchGeometryLift]). Not applied while an Occurrence is focused: the basis' frame relative to the focus
  /// transform isn't established there, and a wrong-way lift would be worse than none.
  vm.Matrix4 _sketchGeometryTransform(vm.Matrix4 focusTransform) {
    final basis = widget.sketchPlaneBasis;
    if (basis == null || widget.focusWorldTransformMatrix != null) return focusTransform;
    final side = sketchPlaneCameraSide(basis, _camera.position);
    return focusTransform * vm.Matrix4.translation(basis.normal * (kSketchGeometryLift * side));
  }

  /// C2: mirrors [_syncSketchNodes] for [PartViewport.createPlanes] - one
  /// [Node] per resolvable CreatePlaneFeature, rebuilt wholesale on every
  /// genuine content change per the widget's own contract.
  void _syncCreatePlaneNodes() {
    final focus = widget.focusWorldTransformMatrix;
    _camera.madePlaneCorners = [
      for (final MapEntry(:key, :value) in widget.createPlanes.entries)
        for (final corner in _planeAsDrawn(key, value).corners) focus == null ? corner : focus.transformed3(corner),
    ];
    final scene = _scene;
    if (scene == null) return;
    for (final node in _createPlaneNodes.values) {
      scene.remove(node);
    }
    // Assembly support Phase 20: [buildCreatePlaneNode]'s own
    // `localTransform` is purely local (derived only from the plane's own
    // origin/axes/normal, same as every other Create-Plane math in this
    // file) - composing [focusTransform] on top places it at the focused
    // Part's real world position, mirroring [_syncMeshNode]'s identical
    // reasoning for its own Bodies.
    final focusTransform = widget.focusWorldTransformMatrix ?? vm.Matrix4.identity();
    _createPlaneNodes = {
      for (final entry in [
        ...widget.createPlanes.entries,
        ...widget.hiddenCreatePlanes.entries.where((e) => _isCreatePlaneSelected(e.key)),
      ])
        entry.key: (buildCreatePlaneNode(
          entry.key,
          _planeAsDrawn(entry.key, entry.value),
          selected: _isCreatePlaneSelected(entry.key),
          ghost: !widget.createPlanes.containsKey(entry.key),
        )..localTransform = focusTransform * _createPlaneNodeLocalTransform(entry.value)),
    };
    for (final node in _createPlaneNodes.values) {
      scene.add(node);
    }
  }

  /// [_syncCreatePlaneNodes]'s own helper: [buildCreatePlaneNode]'s
  /// `localTransform` is a pure function of a plane's origin/axes/normal
  /// (`createPlaneTransform`) - recomputed directly here rather than
  /// re-reading it off a freshly-built [Node], since the composition above
  /// needs the *pre*-[focusTransform] local value as an input, not an
  /// already-built Node to mutate twice.
  vm.Matrix4 _createPlaneNodeLocalTransform(ResolvedPlaneGeometry plane) =>
      createPlaneTransform(plane.origin, plane.xAxis, plane.yAxis, plane.normal);

  /// Sectioning Tool: mirrors [_syncCreatePlaneNodes]'s own "remove
  /// everything, rebuild wholesale" shape for [PartViewport.sectionPlanes]'
  /// bounded quads, plus the single active section's own gizmo (see
  /// `section_gizmo.dart`'s `buildSectionPlaneQuadNode`/`buildSectionGizmoNode`).
  /// A disabled section still renders its quad (dimmer - see
  /// `buildSectionPlaneQuadNode`'s own `active` flag, reused here for
  /// "currently being edited" rather than "enabled") so the user can still
  /// see and re-enable it; only [PartViewport.activeSectionId]'s own plane
  /// ever gets a gizmo, and only while it's actually present in
  /// [PartViewport.sectionPlanes] (it can briefly be absent for one frame
  /// right after Add Section, before [PartScreen]'s own state settles).
  void _syncSectionNodes() {
    final scene = _scene;
    if (scene == null) return;
    for (final node in _sectionQuadNodes.values) {
      scene.remove(node);
    }
    final gizmoNode = _sectionGizmoNode;
    if (gizmoNode != null) scene.remove(gizmoNode);

    _sectionQuadNodes = {
      for (final plane in widget.showSectionPlanes ? widget.sectionPlanes : const <SectionPlane>[])
        plane.id: buildSectionPlaneQuadNode(
          plane,
          active: plane.id == widget.activeSectionId,
          cameraPosition: _camera.position,
          viewportSize: _viewportSize,
          fovRadiansY: _camera.fovRadiansY,
        ),
    };
    for (final node in _sectionQuadNodes.values) {
      scene.add(node);
    }

    SectionPlane? activePlane;
    for (final plane in widget.sectionPlanes) {
      if (plane.id == widget.activeSectionId) {
        activePlane = plane;
        break;
      }
    }
    _sectionGizmoNode = activePlane == null
        ? null
        : buildSectionGizmoNode(
            activePlane,
            highlightedHandle: _sectionDragHandle,
            cameraPosition: _camera.position,
            viewportSize: _viewportSize,
            fovRadiansY: _camera.fovRadiansY,
            basisOverride: activePlane.id == _sectionDragSectionId ? _sectionDragRenderBasis : null,
          );
    if (_sectionGizmoNode != null) scene.add(_sectionGizmoNode!);
  }

  /// Sectioning Tool: applies the active clip to one Body's [mesh] for
  /// rendering - see `docs/live-preview-pattern.md`'s debounce shape and
  /// this tool's own brief ("cheap approximate clip... during drag; the
  /// accurate, capped result swaps in once settled"). Returns `(displayMesh,
  /// cutCapMesh)`: [cutCapMesh] is only ever non-null once the accurate
  /// backend result for [bodyId] has arrived *and* it actually produced cut
  /// faces (an enabled section that misses this Body's own geometry
  /// entirely produces none). No enabled section at all is the overwhelming
  /// common case (the tool is off) - returns [mesh] completely untouched
  /// then, not even a copy, so this never costs anything when the feature
  /// isn't in use.
  (MeshDto, MeshDto?) _applySectionToMesh(MeshDto mesh, String bodyId) {
    final enabled = widget.sectionPlanes.where((p) => p.enabled).toList();
    if (enabled.isEmpty) return (mesh, null);
    final accurate = widget.sectionPreviewMeshes[bodyId];
    if (accurate != null) {
      final cutFaceIds = widget.sectionPreviewCutFaceIds[bodyId] ?? const <int>{};
      final (bodyPart, capPart) = splitMeshByCutFaces(accurate, cutFaceIds);
      return (bodyPart, capPart.triangleIndices.isEmpty ? null : capPart);
    }
    return (approximateClipMesh(mesh, enabled), null);
  }

  /// Sectioning Tool: hit-tests [screenPosition] against the active
  /// section's own gizmo (see [hitTestSectionGizmo]) and, on a hit, snapshots
  /// every piece of frozen drag-start state a translate or rotate handle's
  /// own math needs (see the `_sectionDrag*` fields' own doc comments) and
  /// enters drag mode. Returns whether a drag actually began - the caller
  /// (`_onPointerDown`) uses this to decide whether to consume the gesture
  /// entirely (no orbit/selection/draw-cursor behavior for the rest of this
  /// pointer's lifetime) or fall through to its own ordinary handling.
  bool _tryBeginSectionGizmoDrag(Offset screenPosition, int pointerId) {
    final activeId = widget.activeSectionId;
    if (activeId == null) return false;
    // Bug fix: never let a second pointer hijack an already-in-progress
    // drag - see [_sectionDragPointerId]'s own doc comment.
    if (_sectionDragHandle != null) return false;
    // Bug fix ("two-finger drag/pinch-zoom doesn't work in certain
    // circumstances"): a pointer landing on a gizmo handle while another
    // finger is *already* down is part of an already-in-progress multi-
    // finger gesture (an orbit in progress, or the first half of a pinch),
    // not a fresh single-finger grab - starting a drag for it would leave
    // that other finger's own two-finger gesture never recognised as such,
    // since this new drag would then own the pointer whose *move* events
    // [_onPointerMove] otherwise routes into the ordinary [_activeTouches]/
    // [_applyPinchPan] path (see [_onPointerDown]'s own doc comment on this
    // bug's companion half, for the opposite ordering). Only ever the
    // *first* touch of a gesture may grab a handle; [_activeTouches] is
    // empty exactly when there is no other touch currently down (mouse
    // pointers never populate it at all - see [_handlePointerDown] - so
    // this never blocks a mouse-driven grab).
    if (_activeTouches.isNotEmpty) return false;
    SectionPlane? foundPlane;
    for (final p in widget.sectionPlanes) {
      if (p.id == activeId) {
        foundPlane = p;
        break;
      }
    }
    if (foundPlane == null) return false;
    // Effectively-final local (never reassigned after this point) so the
    // `setState` closure below can read it without a null-check on every
    // single access - `foundPlane` itself stays nullable-typed since a
    // `for` loop's own break-early assignment isn't promotable.
    final plane = foundPlane;

    final camera = _camera.cameraFor(_viewportSize);
    final ray = camera.screenPointToRay(screenPosition, _viewportSize);
    final hit = hitTestSectionGizmo(
      ray,
      plane,
      _viewportSize,
      cameraPosition: _camera.position,
      fovRadiansY: _camera.fovRadiansY,
    );
    if (hit == null) return false;

    final basis = sectionGizmoBasis(plane.normal);
    vm.Vector3? axis;
    vm.Vector3? rotationAxis, refAxis, perpAxis;
    double? startAngle;
    switch (hit.kind) {
      case SectionGizmoHandleKind.translateZ:
        axis = basis.zAxis;
        break;
      case SectionGizmoHandleKind.rotateX:
        rotationAxis = basis.xAxis;
        refAxis = basis.yAxis;
        perpAxis = basis.zAxis;
        startAngle = angleOnRotationPlane(ray, plane.origin, rotationAxis, refAxis, perpAxis);
        break;
      case SectionGizmoHandleKind.rotateY:
        rotationAxis = basis.yAxis;
        refAxis = basis.zAxis;
        perpAxis = basis.xAxis;
        startAngle = angleOnRotationPlane(ray, plane.origin, rotationAxis, refAxis, perpAxis);
        break;
    }
    // A rotate handle grabbed at exactly the degenerate look-down-the-axis
    // angle (see [angleOnRotationPlane]'s own null case) has no well-defined
    // start angle to measure a delta from - abandon the drag rather than
    // enter a broken one; the user can simply orbit slightly and try again.
    if ((rotationAxis != null) && startAngle == null) return false;

    setState(() {
      _sectionDragHandle = hit.kind;
      _sectionDragPointerId = pointerId;
      _sectionDragSectionId = plane.id;
      _sectionDragStartOrigin = plane.origin;
      _sectionDragStartNormal = plane.normal;
      _sectionDragAxis = axis;
      _sectionDragStartPointOnAxis = axis == null ? null : closestPointOnLineToRay(ray, plane.origin, axis);
      _sectionDragRotationAxis = rotationAxis;
      _sectionDragRefAxis = refAxis;
      _sectionDragPerpAxis = perpAxis;
      _sectionDragStartAngle = startAngle;
      _sectionDragStartBasis = rotationAxis == null ? null : basis;
      _sectionDragRenderBasis = rotationAxis == null ? null : basis;
      _syncSectionNodes();
    });
    return true;
  }

  /// Sectioning Tool: the live per-pointer-move drag math - see this tool's
  /// own brief for the two cases. A translate handle projects [screenPosition]'s
  /// own ray onto the frozen world-space axis line ([closestPointOnLineToRay])
  /// and applies the delta from drag-start directly to the origin (a pure
  /// translation - the plane's normal never changes). A rotate handle
  /// re-measures the in-plane angle ([angleOnRotationPlane]) and applies the
  /// *total* delta from drag-start to the drag-start normal via
  /// [rotateAroundAxis] (never an incremental per-frame delta, which would
  /// accumulate floating-point drift over a long drag) - the origin never
  /// changes. Either way, the result is then handed to [PartScreen] via
  /// [PartViewport.onSectionGizmoDragUpdate] - this method never mutates
  /// [PartViewport.sectionPlanes] itself (it's the parent's own state).
  void _updateSectionGizmoDrag(Offset screenPosition) {
    final handle = _sectionDragHandle;
    final sectionId = _sectionDragSectionId;
    final startOrigin = _sectionDragStartOrigin;
    final startNormal = _sectionDragStartNormal;
    if (handle == null || sectionId == null || startOrigin == null || startNormal == null) return;

    final camera = _camera.cameraFor(_viewportSize);
    final ray = camera.screenPointToRay(screenPosition, _viewportSize);

    switch (handle) {
      case SectionGizmoHandleKind.translateZ:
        final axis = _sectionDragAxis;
        final startPoint = _sectionDragStartPointOnAxis;
        if (axis == null || startPoint == null) return;
        final currentPoint = closestPointOnLineToRay(ray, startOrigin, axis);
        final newOrigin = startOrigin + (currentPoint - startPoint);
        widget.onSectionGizmoDragUpdate?.call(sectionId, newOrigin, startNormal);
        break;
      case SectionGizmoHandleKind.rotateX:
      case SectionGizmoHandleKind.rotateY:
        final rotationAxis = _sectionDragRotationAxis;
        final refAxis = _sectionDragRefAxis;
        final perpAxis = _sectionDragPerpAxis;
        final startAngle = _sectionDragStartAngle;
        if (rotationAxis == null || refAxis == null || perpAxis == null || startAngle == null) return;
        final currentAngle = angleOnRotationPlane(ray, startOrigin, rotationAxis, refAxis, perpAxis);
        if (currentAngle == null) return; // Momentarily looking edge-on - hold the last good value.
        final delta = currentAngle - startAngle;
        final newNormal = rotateAroundAxis(startNormal, rotationAxis, delta).normalized();
        // Bug fix ("the red and green [rotation rings] switch colours during
        // rotation") - continuously re-rotates the frozen drag-start basis by
        // the exact same [rotationAxis]/[delta] just applied to the normal,
        // instead of letting [_syncSectionNodes] re-derive a fresh basis from
        // [newNormal] via [arbitraryPerpendicularBasis] (which has a
        // discontinuity - see [buildSectionGizmoNode]'s own `basisOverride`
        // doc comment). No `setState` needed here: [onSectionGizmoDragUpdate]
        // just below already triggers [PartScreen]'s own `setState`, which
        // hands this widget a new [PartViewport.sectionPlanes] and rebuilds
        // via [didUpdateWidget] -> [_syncSectionNodes], by which point this
        // field is already set.
        final startBasis = _sectionDragStartBasis;
        if (startBasis != null) {
          _sectionDragRenderBasis = SectionGizmoBasis(
            xAxis: rotateAroundAxis(startBasis.xAxis, rotationAxis, delta).normalized(),
            yAxis: rotateAroundAxis(startBasis.yAxis, rotationAxis, delta).normalized(),
            zAxis: newNormal,
          );
        }
        widget.onSectionGizmoDragUpdate?.call(sectionId, startOrigin, newNormal);
        break;
    }
  }

  /// The drag of a made plane's handle, the pointer that owns it, and the size it has come to. Owned as the section gizmo's drag is, with
  /// its fixes: see [_sectionDragPointerId] and [_tryBeginSectionGizmoDrag].
  PlaneResizeDrag? _planeResize;
  int? _planeResizePointerId;
  PlaneExtent? _planeResizeExtent;

  /// The made plane that can be sized now, as it is drawn.
  ResolvedPlaneGeometry? get _resizablePlane {
    if (widget.sketchPlaneBasis != null || _activeSpaceCursor != null) return null;
    final id = widget.resizablePlaneFeatureId;
    final plane = id == null ? null : widget.createPlanes[id];
    return plane == null ? null : _planeAsDrawn(id!, plane);
  }

  /// [plane] at the size a drag has given it.
  ResolvedPlaneGeometry _planeAsDrawn(String featureId, ResolvedPlaneGeometry plane) {
    final extent = _planeResizeExtent;
    return extent != null && _planeResize?.featureId == featureId ? plane.withExtent(extent) : plane;
  }

  Map<PlaneHandle, Offset> _planeHandlePlaces(Size size) {
    final plane = _resizablePlane;
    return plane == null ? const {} : planeHandlePlaces(_camera.cameraFor(size), size, plane, focus: widget.focusWorldTransformMatrix);
  }

  /// Takes the handle under a press, if any: the press is then no orbit, no tap and no box. Only the first finger of a gesture does, as for the
  /// section gizmo ([_tryBeginSectionGizmoDrag]), so that two fingers still zoom.
  bool _tryBeginPlaneResize(Offset at, PointerDownEvent event) {
    if (_planeResize != null || _activeTouches.isNotEmpty) return false;
    final plane = _resizablePlane;
    if (plane == null) return false;
    final precise = event.kind == PointerDeviceKind.mouse || event.kind == PointerDeviceKind.trackpad;
    final handle = hitTestPlaneHandles(_planeHandlePlaces(_viewportSize), at, touch: !precise);
    if (handle == null) return false;
    final camera = _camera.cameraFor(_viewportSize);
    final drag = PlaneResizeDrag.begin(
      widget.resizablePlaneFeatureId!,
      handle,
      plane,
      ray: _toLocalRay(camera.screenPointToRay(at, _viewportSize)),
      camera: camera,
      viewSize: _viewportSize,
      focus: widget.focusWorldTransformMatrix,
    );
    if (drag == null) return false;
    setState(() {
      _planeResize = drag;
      _planeResizePointerId = event.pointer;
      _planeResizeExtent = plane.extent;
    });
    return true;
  }

  void _updatePlaneResize(Offset at) {
    final ray = _toLocalRay(_camera.cameraFor(_viewportSize).screenPointToRay(at, _viewportSize));
    final extent = _planeResize?.extentAt(ray);
    if (extent == null || extent == _planeResizeExtent) return;
    setState(() {
      _planeResizeExtent = extent;
      _syncCreatePlaneNodes();
    });
  }

  void _clearPlaneResize() {
    _planeResize = null;
    _planeResizePointerId = null;
    _planeResizeExtent = null;
  }

  /// Assembly support Phase 5: [_tryBeginSectionGizmoDrag]'s component-gizmo
  /// sibling - hit-tests [screenPosition] against
  /// [PartViewport.selectedOccurrenceTransform]'s own gizmo and, on a hit,
  /// freezes every piece of drag-start state [_updateComponentGizmoDrag]
  /// needs. Same "returns whether a drag actually began, so the caller can
  /// decide whether to consume the gesture entirely" contract
  /// [_tryBeginSectionGizmoDrag] already has.
  bool _tryBeginComponentGizmoDrag(Offset screenPosition, int pointerId) {
    final transform = widget.selectedOccurrenceTransform;
    if (transform == null) return false;
    // Bug fix precedent (see [_sectionDragPointerId]'s own doc comment):
    // never let a second pointer hijack an already-in-progress drag.
    if (_componentGizmoDragHandle != null) return false;
    // Bug fix ("two-finger drag/pinch-zoom doesn't work in certain
    // circumstances" while Move/Rotate is active): see
    // [_tryBeginSectionGizmoDrag]'s identical guard for the full failure
    // chain this prevents - only the *first* touch of a gesture may grab a
    // handle.
    if (_activeTouches.isNotEmpty) return false;

    final basis = ComponentGizmoBasis.fromMatrix(matrix4FromRigidTransform(transform));
    final camera = _camera.cameraFor(_viewportSize);
    final ray = camera.screenPointToRay(screenPosition, _viewportSize);
    final hit = hitTestComponentGizmo(
      ray,
      basis,
      _viewportSize,
      fovRadiansY: _camera.fovRadiansY,
      targetBoundingRadius: widget.selectedOccurrenceBoundingRadius,
      cues: widget.componentGizmoCues,
    );
    if (hit == null) return false;

    vm.Vector3? axis;
    vm.Vector3? rotationAxis, refAxis, perpAxis;
    vm.Vector3? pivot, planeNormal, planeStart;
    double? startAngle;
    final cues = widget.componentGizmoCues;
    // Re-pivoted ring: the rotation axis and measuring centre come from the mates' screw axis, not the gizmo's own.
    void repivot(ComponentGizmoHandleKind kind) {
      final cue = cues?[kind];
      if (cue?.pivot == null || cue?.pivotAxis == null) return;
      pivot = cue!.pivot;
      final ra = cue.pivotAxis!.normalized();
      final (ref, perp) = perpendicularPair(ra);
      rotationAxis = ra;
      refAxis = ref;
      perpAxis = perp;
      startAngle = angleOnRotationPlane(ray, pivot!, ra, ref, perp);
    }
    switch (hit.kind) {
      case ComponentGizmoHandleKind.translateX:
        axis = basis.xAxis;
      case ComponentGizmoHandleKind.translateY:
        axis = basis.yAxis;
      case ComponentGizmoHandleKind.translateZ:
        axis = basis.zAxis;
      case ComponentGizmoHandleKind.rotateX:
        rotationAxis = basis.xAxis;
        refAxis = basis.yAxis;
        perpAxis = basis.zAxis;
        startAngle = angleOnRotationPlane(ray, basis.origin, rotationAxis!, refAxis!, perpAxis!);
        repivot(hit.kind);
      case ComponentGizmoHandleKind.rotateY:
        rotationAxis = basis.yAxis;
        refAxis = basis.zAxis;
        perpAxis = basis.xAxis;
        startAngle = angleOnRotationPlane(ray, basis.origin, rotationAxis!, refAxis!, perpAxis!);
        repivot(hit.kind);
      case ComponentGizmoHandleKind.rotateZ:
        rotationAxis = basis.zAxis;
        refAxis = basis.xAxis;
        perpAxis = basis.yAxis;
        startAngle = angleOnRotationPlane(ray, basis.origin, rotationAxis!, refAxis!, perpAxis!);
        repivot(hit.kind);
      case ComponentGizmoHandleKind.translatePlane:
        planeNormal = cues?.planeNormal?.normalized();
        final planeHit = planeNormal == null ? null : rayPlaneHit(ray, basis.origin, planeNormal);
        if (planeHit == null) return false; // edge-on: no well-defined point to measure from
        planeStart = planeHit.$2;
    }
    // Same degenerate-look-down-the-axis abandon [_tryBeginSectionGizmoDrag]
    // already uses - no well-defined start angle to measure a delta from.
    if (rotationAxis != null && startAngle == null) return false;

    setState(() {
      _componentGizmoDragHandle = hit.kind;
      _componentGizmoDragPointerId = pointerId;
      _componentGizmoDragStartTransform = transform;
      _componentGizmoDragStartOrigin = basis.origin;
      _componentGizmoDragAxis = axis;
      _componentGizmoDragStartPointOnAxis = axis == null ? null : closestPointOnLineToRay(ray, basis.origin, axis);
      _componentGizmoDragRotationAxis = rotationAxis;
      _componentGizmoDragRefAxis = refAxis;
      _componentGizmoDragPerpAxis = perpAxis;
      _componentGizmoDragStartAngle = startAngle;
      _componentGizmoDragPivot = pivot;
      _componentGizmoDragPlaneNormal = planeNormal;
      _componentGizmoDragStartPlanePoint = planeStart;
      _syncComponentGizmoNode();
      _syncSelectedEntityNodes();
      _syncHoverNode();
    });
    widget.onComponentGizmoDragStart?.call();
    return true;
  }

  /// Assembly support Phase 5: [_updateSectionGizmoDrag]'s component-gizmo
  /// sibling - a translate handle projects [screenPosition]'s own ray onto
  /// the frozen world-space axis line and applies the delta from drag-start
  /// via [composeTranslation]; a rotate handle re-measures the in-plane
  /// angle and applies the *total* delta from drag-start via
  /// [composeRotation] (never an incremental per-frame delta - see that
  /// function's own doc comment for why). Either way the result is a brand
  /// new [RigidTransformDto] handed to [PartScreen] via
  /// [PartViewport.onComponentGizmoDragUpdate] - this method never mutates
  /// [PartViewport.selectedOccurrenceTransform] itself.
  void _updateComponentGizmoDrag(Offset screenPosition) {
    final handle = _componentGizmoDragHandle;
    final startTransform = _componentGizmoDragStartTransform;
    final startOrigin = _componentGizmoDragStartOrigin;
    if (handle == null || startTransform == null || startOrigin == null) return;

    final camera = _camera.cameraFor(_viewportSize);
    final ray = camera.screenPointToRay(screenPosition, _viewportSize);

    switch (handle) {
      case ComponentGizmoHandleKind.translateX:
      case ComponentGizmoHandleKind.translateY:
      case ComponentGizmoHandleKind.translateZ:
        final axis = _componentGizmoDragAxis;
        final startPoint = _componentGizmoDragStartPointOnAxis;
        if (axis == null || startPoint == null) return;
        final currentPoint = closestPointOnLineToRay(ray, startOrigin, axis);
        final newTranslation = composeTranslation(
          vm.Vector3(startTransform.translation[0], startTransform.translation[1], startTransform.translation[2]),
          currentPoint - startPoint,
        );
        widget.onComponentGizmoDragUpdate?.call(RigidTransformDto(
          translation: [newTranslation.x, newTranslation.y, newTranslation.z],
          rotationAxis: startTransform.rotationAxis,
          rotationAngleDegrees: startTransform.rotationAngleDegrees,
        ));
      case ComponentGizmoHandleKind.rotateX:
      case ComponentGizmoHandleKind.rotateY:
      case ComponentGizmoHandleKind.rotateZ:
        final rotationAxis = _componentGizmoDragRotationAxis;
        final refAxis = _componentGizmoDragRefAxis;
        final perpAxis = _componentGizmoDragPerpAxis;
        final startAngle = _componentGizmoDragStartAngle;
        if (rotationAxis == null || refAxis == null || perpAxis == null || startAngle == null) return;
        final pivot = _componentGizmoDragPivot;
        final currentAngle = angleOnRotationPlane(ray, pivot ?? startOrigin, rotationAxis, refAxis, perpAxis);
        if (currentAngle == null) return; // Momentarily looking edge-on - hold the last good value.
        final (newAxis, newAngleDegrees) = composeRotation(
          currentAxis: vm.Vector3(
            startTransform.rotationAxis[0],
            startTransform.rotationAxis[1],
            startTransform.rotationAxis[2],
          ),
          currentAngleDegrees: startTransform.rotationAngleDegrees,
          deltaAxis: rotationAxis,
          deltaAngleRadians: currentAngle - startAngle,
        );
        var translation = startTransform.translation;
        if (pivot != null) {
          // Turning about an axis through `pivot` also moves the origin: t' = pivot + R(Δ)·(t0 − pivot).
          final t0 = vm.Vector3(translation[0], translation[1], translation[2]);
          final moved = rotatePointAboutPivot(t0, pivot, rotationAxis, currentAngle - startAngle);
          translation = [moved.x, moved.y, moved.z];
        }
        widget.onComponentGizmoDragUpdate?.call(RigidTransformDto(
          translation: translation,
          rotationAxis: [newAxis.x, newAxis.y, newAxis.z],
          rotationAngleDegrees: newAngleDegrees,
        ));
      case ComponentGizmoHandleKind.translatePlane:
        final normal = _componentGizmoDragPlaneNormal;
        final planeStart = _componentGizmoDragStartPlanePoint;
        if (normal == null || planeStart == null) return;
        final planeHit = rayPlaneHit(ray, startOrigin, normal);
        if (planeHit == null) return; // edge-on this frame: hold the last value
        final newTranslation = composeTranslation(
          vm.Vector3(startTransform.translation[0], startTransform.translation[1], startTransform.translation[2]),
          planeHit.$2 - planeStart,
        );
        widget.onComponentGizmoDragUpdate?.call(RigidTransformDto(
          translation: [newTranslation.x, newTranslation.y, newTranslation.z],
          rotationAxis: startTransform.rotationAxis,
          rotationAngleDegrees: startTransform.rotationAngleDegrees,
        ));
    }
  }

  /// Assembly support Phase 5: rebuilds [_componentGizmoNode] - mirrors
  /// whichever `_sync*Nodes` method rebuilds [_sectionGizmoNode] (a single
  /// optional Node, remove-then-rebuild). Null
  /// [PartViewport.selectedOccurrenceTransform] means no Node at all - same
  /// "null is hidden" convention that field's own doc comment establishes.
  void _syncComponentGizmoNode() {
    final scene = _scene;
    if (scene == null) return;
    final oldNode = _componentGizmoNode;
    if (oldNode != null) scene.remove(oldNode);
    _componentGizmoNode = null;
    final transform = widget.selectedOccurrenceTransform;
    if (transform == null) return;
    final basis = ComponentGizmoBasis.fromMatrix(matrix4FromRigidTransform(transform));
    final node = buildComponentGizmoNode(
      basis,
      highlightedHandle: _componentGizmoDragHandle,
      targetBoundingRadius: widget.selectedOccurrenceBoundingRadius,
      cues: widget.componentGizmoCues,
    );
    scene.add(node);
    _componentGizmoNode = node;
  }

  /// P8: mirrors [_syncReferencePlaneNodes]'s remove-then-rebuild shape for
  /// the single active-Sketch-plane surface - null [PartViewport.sketchPlaneBasis]
  /// (not embedded-sketching) means no node at all, same "null is hidden"
  /// convention [sketchPlaneBasis] itself already uses.
  void _syncSketchPlaneSurfaceNode() {
    final scene = _scene;
    if (scene == null) return;
    final oldNode = _sketchPlaneSurfaceNode;
    if (oldNode != null) scene.remove(oldNode);
    final basis = widget.sketchPlaneBasis;
    if (basis == null) {
      _sketchPlaneSurfaceNode = null;
      return;
    }
    final node = buildSketchPlaneSurfaceNode(
      basis,
      color: vector4FromHex(widget.sketchPlaneSurfaceColourHex, opacity: widget.sketchPlaneSurfaceOpacity),
      // The fill is the same fixed square as the grid, shown or not.
      halfExtent: _sketchSurfaceHalfExtent = _sketchGridHalfExtent(),
      cameraSide: sketchPlaneCameraSide(basis, _camera.position),
    );
    _sketchPlaneSurfaceNode = node;
    scene.add(node);
  }

  /// The half-width the current plane fill was built with.
  double? _sketchSurfaceHalfExtent;

  /// The sketch grid's half-width (see [sketchGridHalfExtentFor]): 50 mm,
  /// grown in 50 mm steps to cover the active sketch. Cached against the
  /// inputs, since [_syncZoomBounds] and both plane nodes all ask for it.
  double _sketchGridHalfExtent() {
    final basis = widget.sketchPlaneBasis;
    if (basis == null) return sketchGridBaseHalfExtent;
    final cache = _sketchGridHalfExtentCache;
    if (cache != null &&
        identical(cache.geometries, widget.sketchGeometries) &&
        cache.sketchId == widget.activeSketchFeatureId &&
        sameSketchPlaneBasis(cache.basis, basis)) {
      return cache.halfExtent;
    }
    final geometry = widget.sketchGeometries[widget.activeSketchFeatureId];
    final halfExtent = sketchGridHalfExtentFor(
      basis,
      geometry == null ? const <vm.Vector3>[] : sketchGeometryExtentPoints(geometry),
    );
    _sketchGridHalfExtentCache = (
      geometries: widget.sketchGeometries,
      sketchId: widget.activeSketchFeatureId,
      basis: basis,
      halfExtent: halfExtent,
    );
    return halfExtent;
  }

  ({Map<String, SketchGeometry3D> geometries, String sketchId, SketchPlaneBasis basis, double halfExtent})?
      _sketchGridHalfExtentCache;

  /// The corners of the sketch grid's square, in the same frame as the
  /// bodies and sketch geometry, for [_syncZoomBounds]: the camera's depth
  /// range must span the grid or orbiting clips it (desktop sketcher
  /// feedback 2026-10-28, item 4). Empty while not sketching.
  List<vm.Vector3> _sketchGridCorners() {
    final basis = widget.sketchPlaneBasis;
    if (basis == null) return const [];
    final h = _sketchGridHalfExtent();
    return [
      for (final (x, y) in [(-h, -h), (h, -h), (h, h), (-h, h)]) sketchPointToWorld(basis, x, y),
    ];
  }

  /// mm per screen pixel on the grid at the view centre, for
  /// [sketchGridSpacingFor]; NaN when the plane isn't under the centre
  /// in perspective. Where the centre is beside the grid's square, or the
  /// plane is seen so flat that it is far behind it, the nearest place of the
  /// square counts.
  double _sketchGridUnitsPerPixel(SketchPlaneBasis basis, double halfExtent) {
    if (!_camera.isPerspective) return 2 * _camera.halfHeight / _viewportSize.height;
    final ray = _toLocalRay(_camera.cameraFor(_viewportSize).screenPointToRay(_viewportCenter(), _viewportSize));
    // Normalised, so the hit's t is a distance - see [pointAtRayDistance].
    final direction = ray.direction.normalized();
    final hit = hitTestSketchPlane(vm.Ray.originDirection(ray.origin, direction), basis);
    if (hit == null) return double.nan;
    final depth = (sketchGridNearestPoint(basis, hit.$1, halfExtent) - ray.origin).dot(direction);
    return depth <= 0 ? double.nan : 2 * depth * math.tan(_camera.fovRadiansY / 2) / _viewportSize.height;
  }

  /// P9: mirrors [_syncSketchPlaneSurfaceNode] for the grid - additionally
  /// gated on [PartViewport.sketchPlaneGridVisible]. The grid is fixed to
  /// the sketch plane (see [buildSketchGridNode]); only how far apart its
  /// lines are and its size depend on anything else.
  void _syncSketchPlaneGridNode() {
    final scene = _scene;
    if (scene == null) return;
    final oldNode = _sketchPlaneGridNode;
    if (oldNode != null) scene.remove(oldNode);
    final basis = widget.sketchPlaneBasis;
    if (basis == null || !widget.sketchPlaneGridVisible) {
      _sketchPlaneGridNode = null;
      _sketchGridKey = null;
      return;
    }
    final halfExtent = _sketchGridHalfExtent();
    final spacing = _sketchGridSpacing(basis, halfExtent);
    _sketchGridKey = (halfExtent, spacing);
    final node = buildSketchGridNode(
      basis,
      halfExtent: halfExtent,
      spacing: spacing,
      cameraSide: sketchPlaneCameraSide(basis, _camera.position),
    );
    _sketchPlaneGridNode = node;
    scene.add(node);
  }

  /// `(halfExtent, spacing)` the current grid node was built for -
  /// [_refreshSketchGridForCamera] rebuilds it only when this changes.
  (double, double)? _sketchGridKey;

  /// How far apart the grid's lines are at this zoom. Where that can't be told (the plane isn't under the centre of the view) it stays as it is.
  double _sketchGridSpacing(SketchPlaneBasis basis, double halfExtent) => sketchGridSpacingFor(
        _viewportSize.isEmpty ? double.nan : _sketchGridUnitsPerPixel(basis, halfExtent),
        halfExtent,
        otherwise: _sketchGridKey?.$2 ?? 10,
      );

  /// Rebuilds the sketch grid when a zoom calls for another line spacing
  /// or the sketch outgrew the grid, and the plane fill with it when its size
  /// changed. Called every build, so it must stay cheap when nothing changed.
  void _refreshSketchGridForCamera() {
    if (_scene == null || _viewportSize.isEmpty) return;
    final basis = widget.sketchPlaneBasis;
    if (basis == null) return;
    final halfExtent = _sketchGridHalfExtent();
    if (_sketchPlaneSurfaceNode != null && _sketchSurfaceHalfExtent != halfExtent) _syncSketchPlaneSurfaceNode();
    if (_sketchPlaneGridNode != null) {
      final key = (halfExtent, _sketchGridSpacing(basis, halfExtent));
      if (_sketchGridKey != key) _syncSketchPlaneGridNode();
    }
    // The camera crossed the sketch plane (Orbit View): the layers must follow it to the other side or they would
    // end up behind the plane, hidden by whatever lies there.
    final side = _currentSketchPlaneSide();
    if (side != null && _sketchLiftSide != null && side != _sketchLiftSide) {
      _syncSketchPlaneSurfaceNode();
      _syncSketchPlaneGridNode();
      _syncSketchNodes();
    }
  }

  /// P17: mirrors [_syncSketchPlaneGridNode]'s remove-then-rebuild shape,
  /// but keyed on [PartViewport.drawGhostPolylines] directly rather than
  /// the plane basis - [buildSketchGhostNode] already returns null for an
  /// empty list, so an inactive/absent ghost renders no node, same "null is
  /// hidden" convention every other optional node here uses.
  void _syncDrawGhostNode() {
    final scene = _scene;
    if (scene == null) return;
    final oldNode = _drawGhostNode;
    if (oldNode != null) scene.remove(oldNode);
    final node = buildSketchGhostNode(widget.drawGhostPolylines, color: widget.drawGhostColor);
    _drawGhostNode = node;
    if (node != null) scene.add(node);
  }

  /// P20 follow-up: mirrors [_syncDrawGhostNode] for
  /// [PartViewport.drawGhostGuidePolylines] - styled with
  /// `sketchGhostGuideColor` (fainter than the primary ghost) rather than
  /// [PartViewport.drawGhostColor], which is Line-snap-specific and doesn't
  /// apply to guide geometry.
  void _syncDrawGhostGuideNode() {
    final scene = _scene;
    if (scene == null) return;
    final oldNode = _drawGhostGuideNode;
    if (oldNode != null) scene.remove(oldNode);
    final node = buildSketchGhostNode(widget.drawGhostGuidePolylines, color: sketchGhostGuideColor);
    _drawGhostGuideNode = node;
    if (node != null) scene.add(node);
  }

  /// Mirrors [_syncDrawGhostGuideNode] for [PartViewport.drawAlignmentGuidePolylines], in the snap colour.
  void _syncDrawAlignmentGuideNode() {
    final scene = _scene;
    if (scene == null) return;
    final oldNode = _drawAlignmentGuideNode;
    if (oldNode != null) scene.remove(oldNode);
    final node = buildSketchGhostNode(widget.drawAlignmentGuidePolylines, color: sketchIndicatorSnapColor);
    _drawAlignmentGuideNode = node;
    if (node != null) scene.add(node);
  }

  /// P20 follow-up: mirrors [_syncDrawGhostNode] for
  /// [PartViewport.drawIndicatorMarkers].
  void _syncDrawIndicatorsNode() {
    final scene = _scene;
    if (scene == null) return;
    final oldNode = _drawIndicatorsNode;
    if (oldNode != null) scene.remove(oldNode);
    final node = buildDrawIndicatorsNode(widget.drawIndicatorMarkers);
    _drawIndicatorsNode = node;
    if (node != null) scene.add(node);
  }

  /// P31: mirrors [_syncDrawGhostNode]'s shape for
  /// [PartViewport.profileFillOutlines] - null [PartViewport.sketchPlaneBasis]
  /// (needed to resolve sketch-local outlines to world space) means no node,
  /// same "null is hidden" convention every other basis-gated node here uses.
  void _syncProfileFillNode() {
    final scene = _scene;
    if (scene == null) return;
    final oldNode = _profileFillNode;
    if (oldNode != null) scene.remove(oldNode);
    final basis = widget.sketchPlaneBasis;
    if (basis == null) {
      _profileFillNode = null;
      return;
    }
    final node = buildProfileFillNode(basis, widget.profileFillOutlines);
    _profileFillNode = node;
    if (node != null) scene.add(node);
  }

  /// P31: mirrors [_syncDrawIndicatorsNode] for
  /// [PartViewport.profileBranchMarkers].
  void _syncProfileBranchMarkersNode() {
    final scene = _scene;
    if (scene == null) return;
    final oldNode = _profileBranchMarkersNode;
    if (oldNode != null) scene.remove(oldNode);
    final node = buildDrawIndicatorsNode(widget.profileBranchMarkers);
    _profileBranchMarkersNode = node;
    if (node != null) scene.add(node);
  }

  /// Animates the camera to look straight down at [plane], per the brief's
  /// camera-animation-into-Sketch feature - smoothly interpolating
  /// [OrbitCamera.orientation] via quaternion `slerp` (never Euler angles, so
  /// there's no risk of gimbal-lock artifacts mid-animation) over
  /// [duration]. Callers (see `PartScreen`) await this and only navigate to
  /// the 2D canvas once it completes.
  ///
  /// 400ms with [Curves.easeInOut] is this implementation's own judgment
  /// call, within the brief's specified 300-500ms range - worth confirming
  /// on a real device that it doesn't feel too slow/fast.
  ///
  /// Needs [TickerProviderStateMixin], not [SingleTickerProviderStateMixin]:
  /// this is called once per "enter a Sketch" action over this State's
  /// whole lifetime, and `SingleTickerProviderStateMixin` only permits
  /// `createTicker` to succeed once ever (even after the prior
  /// `AnimationController` is disposed) - every call past the first would
  /// throw on `AnimationController(vsync: this, ...)` below, silently
  /// rejecting this method's Future before `_openSketch` ever runs.
  /// Bug fix: [flip]/[rotationQuarterTurns] default to the identity - a
  /// caller entering a Sketch that has its own non-default orientation
  /// (see `SketchDto.flip`/`SketchDto.rotationQuarterTurns`) should pass it
  /// through, or the camera frames the plane's raw/unoriented basis while
  /// the Sketch's own geometry - and its Extrude - is actually embedded via
  /// the oriented one, a real mismatch, not just a cosmetic one.
  Future<void> animateToPlane(
    ReferencePlaneKind plane, {
    Duration duration = const Duration(milliseconds: 400),
    bool flip = false,
    int rotationQuarterTurns = 0,
  }) {
    final basis = SketchPlaneBasis.oriented(plane, flip: flip, rotationQuarterTurns: rotationQuarterTurns);
    return _animateOrientationTo(orientationFacingBasis(basis), toTarget: basis.origin, duration: duration);
  }

  /// On-device feedback (new sketch-start camera sequence): animates to the
  /// plane-independent isometric preset ([OrbitCamera.isometricOrientation])
  /// - used for the sketch-orientation-definition step, before the user has
  /// confirmed which plane/flip/rotation they're actually defining, so
  /// there's no single "facing" view yet the way [animateToPlane] has.
  /// Scenes (`docs/scenes-scope.md`): where the camera looks from now, as a scene viewpoint in the model's frame (mm):
  /// `{eye, target, up}`.
  Map<String, dynamic> currentViewpoint() {
    final eye = _camera.position;
    final target = _camera.target;
    final up = _camera.up;
    return {
      'eye': [eye.x, eye.y, eye.z],
      'target': [target.x, target.y, target.z],
      'up': [up.x, up.y, up.z],
    };
  }

  /// Scenes: turns the camera to look from a scene viewpoint's `eye` towards its `target` (the flat app sets its camera
  /// from it; the distance is the eye's).
  Future<void> animateToViewpoint(Map<String, dynamic> viewpoint, {Duration duration = const Duration(milliseconds: 400)}) async {
    vm.Vector3 v(Object? raw) {
      final l = raw as List;
      return vm.Vector3((l[0] as num).toDouble(), (l[1] as num).toDouble(), (l[2] as num).toDouble());
    }

    final eye = v(viewpoint['eye']);
    final target = v(viewpoint['target']);
    final up = viewpoint['up'] == null ? vm.Vector3(0, 1, 0) : v(viewpoint['up']);
    if ((eye - target).length < 1e-9) return;
    await _animateOrientationTo(OrbitCamera.orientationLookingFrom(eye, target, up), toTarget: target, duration: duration);
    if (mounted) setState(() => _camera.distance = (eye - target).length);
  }

  /// Desktop input D3: zoom to fit (F, a middle double-click) - frames
  /// everything without turning the view.
  void zoomToFit() => setState(() => _doRecentre(keepOrientation: true));

  AnimationController? _fitting;

  /// What the 3D sketch reaches to, for the zoom and depth range: its lines are painted over the scene and are not in it.
  MeshBounds? _spaceBounds;

  /// Whether this drag has had [_turnAboutSpace].
  bool _turnsAboutSpace = false;

  static vm.Vector3 _narrow(Vector3 v) => vm.Vector3(v.x, v.y, v.z);

  /// Before a drag turns the view of a 3D sketch: about what is seen of it ([OrbitCamera.slideTargetToWhatIsSeen]).
  void _turnAboutSpace() {
    final space = widget.spaceCursor;
    if (space == null || _viewportSize.isEmpty) return;
    final bodies = boundsOfBodies(widget.bodies);
    _camera.slideTargetToWhatIsSeen(
      [
        for (final (a, b) in space.drawn) (_narrow(a), _narrow(b)),
        for (final sketch in widget.sketchGeometries.values) ...sketch.lineSegments,
      ],
      _viewportSize.aspectRatio,
      balls: [if (bodies != null && !widget.bodiesHidden) (bodies.center, bodies.boundingSphereRadius)],
    );
    _forgetFarSpace();
  }

  /// [_spaceBounds] grows with every fit. After one to something enormous, a length typed wrongly, the zoom limits and the depth range would
  /// stay as wide for as long as the sketch is open: once the sketch and the view are both much smaller again, they follow.
  void _forgetFarSpace() {
    final space = widget.spaceCursor, was = _spaceBounds;
    if (space == null || was == null || _viewportSize.isEmpty) return;
    final drawn = boundsOfPoints([for (final (a, b) in space.drawn) ...[_narrow(a), _narrow(b)]]);
    final reach = _camera.visibleHalfHeight * math.max(1, _viewportSize.aspectRatio);
    final now = _enclosingBounds(drawn, MeshBounds(center: _camera.target, boundingSphereRadius: reach))!;
    if (now.boundingSphereRadius * 4 > was.boundingSphereRadius) return;
    _spaceBounds = now;
    _syncZoomBounds(boundsOfBodies(widget.bodies), keepSize: true);
  }

  /// [byHand]: because the user moves or zooms the view, not because it is going somewhere else or turning.
  void _stopFit({bool byHand = false}) {
    _fitting?.dispose();
    _fitting = null;
    if (byHand) widget.spaceCursor?.viewMovedByHand();
  }

  /// Takes the view to [to] without turning it (`DrawingPointer.fit` says where). The user moving the view, or a next fit, takes over.
  void animateToFit(ViewFit to, {Duration duration = const Duration(milliseconds: 300)}) {
    _stopFit();
    if (_viewportSize.isEmpty) return;
    _hasFramedCamera = true;
    final from = CameraSketchView(_camera, _viewportSize), middle = vm.Vector3(to.middle.x, to.middle.y, to.middle.z);
    final reach = to.mmPerPixel * math.max(_viewportSize.width, _viewportSize.height) / 2;
    _spaceBounds = _enclosingBounds(_spaceBounds, MeshBounds(center: middle, boundingSphereRadius: reach));
    void show(double share) {
      final now = to.from(from, share);
      _camera.lookAtMiddle(vm.Vector3(now.middle.x, now.middle.y, now.middle.z), now.mmPerPixel, _viewportSize.height);
    }

    if (duration == Duration.zero) {
      setState(() {
        _syncZoomBounds(boundsOfBodies(widget.bodies));
        show(1);
        _resyncCameraDependentOverlays();
      });
      return;
    }
    _syncZoomBounds(boundsOfBodies(widget.bodies));
    final fitting = _fitting = AnimationController(vsync: this, duration: duration);
    fitting.addListener(() {
      _noteViewMoving();
      setState(() => show(Curves.easeInOut.transform(fitting.value)));
    });
    fitting.forward().then((_) {
      if (_fitting != fitting) return;
      _stopFit();
      if (mounted) setState(_resyncCameraDependentOverlays);
    });
  }

  /// Desktop input D5: the last place a pointer was over this viewport
  /// (local), so the view cube can open under the cursor. Null until one
  /// has been seen.
  Offset? _lastPointerLocal;

  /// Desktop input D5: where the view cube opens - the last pointer position
  /// (global), else the middle of the viewport.
  Offset viewCubeAnchor() {
    final box = context.findRenderObject();
    if (box is! RenderBox) return Offset.zero;
    return box.localToGlobal(_lastPointerLocal ?? Offset(box.size.width / 2, box.size.height / 2));
  }

  /// Desktop input D5: the camera's axes for drawing the view cube.
  ViewCubeBasis viewCubeBasis() => ViewCubeBasis(
        right: _camera.right.clone(),
        up: _camera.up.clone(),
        back: (_camera.position - _camera.target).normalized(),
      );

  /// Desktop input D5: turns the view to look from [direction] (a view
  /// cube target - see [viewCubeEyeAndUp]) at the origin, as the standard
  /// views do.
  Future<void> animateToViewCubeTarget(vm.Vector3 direction, {Duration duration = const Duration(milliseconds: 400)}) {
    final (eye, up) = viewCubeEyeAndUp(direction);
    return _animateOrientationTo(OrbitCamera.orientationLookingFrom(eye, vm.Vector3.zero(), up), duration: duration)
        .then((_) {
      if (mounted) setState(_resyncCameraDependentOverlays);
    });
  }

  /// Desktop input D4: the Reset view button's action (everything in frame,
  /// turned back to isometric) for the viewport's right-click menu.
  void resetView() => setState(_doRecentre);

  /// Desktop input D4: world-space points on the geometry of [entities] -
  /// face triangles, edge segments, vertices, a body's or component's whole
  /// mesh. Sketch entities add nothing (they have no mesh to frame).
  List<vm.Vector3> _worldPointsOf(Iterable<SelectionEntityRef> entities) {
    final points = <vm.Vector3>[];
    for (final entity in entities) {
      if (entity.kind == SelectionEntityKind.component) {
        for (final t in _worldTrianglesForOccurrence(entity.occurrenceId)) {
          points..add(t.$1)..add(t.$2)..add(t.$3);
        }
        continue;
      }
      final resolved = _bodyAndTransformFor(entity);
      if (resolved == null) continue;
      final (body, transform) = resolved;
      switch (entity.kind) {
        case SelectionEntityKind.face:
          for (final t in faceTrianglesForId(body.mesh, entity.id)) {
            points..add(transform.transformed3(t.$1))..add(transform.transformed3(t.$2))..add(transform.transformed3(t.$3));
          }
        case SelectionEntityKind.edge:
          for (final s in edgeSegmentsForId(body.mesh, entity.id)) {
            points..add(transform.transformed3(s.$1))..add(transform.transformed3(s.$2));
          }
        case SelectionEntityKind.curveFeature:
          for (final s in edgeSegmentsFromMesh(body.mesh)) {
            points..add(transform.transformed3(s.$1))..add(transform.transformed3(s.$2));
          }
        case SelectionEntityKind.vertex:
          final position = vertexPositionForId(body.mesh, entity.id);
          if (position != null) points.add(transform.transformed3(position));
        case SelectionEntityKind.body:
          for (final t in trianglesFromMesh(body.mesh)) {
            points..add(transform.transformed3(t.$1))..add(transform.transformed3(t.$2))..add(transform.transformed3(t.$3));
          }
        default:
          break;
      }
    }
    return points;
  }

  /// Desktop input D4: Zoom to selection - centres on [entities]' geometry
  /// and frames it, the view direction kept (as [zoomToFit] keeps it).
  /// Returns false when none of them has geometry to frame.
  bool zoomToEntities(Iterable<SelectionEntityRef> entities) => zoomToBounds(boundsOfPoints(_worldPointsOf(entities)));

  /// Centres on [bounds] and frames it, the view direction kept; false (and nothing moves) for null bounds. The tree's Zoom to selection
  /// computes the bounds of the selected row's placed parts itself and comes here.
  bool zoomToBounds(MeshBounds? bounds) {
    if (bounds == null) return false;
    // A lone vertex has no extent: frame a small patch of the model instead.
    final model = _framingBounds();
    final radius = math.max(bounds.boundingSphereRadius, (model?.boundingSphereRadius ?? 100) * 0.02);
    setState(() {
      _camera.target = bounds.center;
      _camera.frameRadius(radius, _viewportSize);
      _resyncCameraDependentOverlays();
    });
    return true;
  }

  /// Desktop input D4: the unit normal of [face] in world space when it is
  /// planar (every triangle's normal within about 1 degree of the first),
  /// pointing towards the side the camera is on; null for a curved face or
  /// one that cannot be resolved. Normal to (here and, in D5, Ctrl+8) turns
  /// the view to look along the opposite of this.
  vm.Vector3? planarFaceNormal(SelectionEntityRef face) {
    if (face.kind != SelectionEntityKind.face) return null;
    final resolved = _bodyAndTransformFor(face);
    if (resolved == null) return null;
    final (body, transform) = resolved;
    // The backend says which faces are flat; without it (older data) the triangles decide.
    final flags = body.mesh.faceIsPlanar;
    final flaggedPlanar = face.id >= 0 && face.id < flags.length ? flags[face.id] : null;
    if (flaggedPlanar == false) return null;
    vm.Vector3? normal;
    for (final t in faceTrianglesForId(body.mesh, face.id)) {
      final a = transform.transformed3(t.$1);
      final n = (transform.transformed3(t.$2) - a).cross(transform.transformed3(t.$3) - a);
      if (n.length < 1e-12) continue;
      n.normalize();
      if (normal == null) {
        normal = n;
      } else if (flaggedPlanar != true && (normal.dot(n).abs() < 0.9998 || normal.dot(n) < 0)) {
        return null;
      }
    }
    if (normal == null) return null;
    return normal.dot(_camera.position - _camera.target) < 0 ? -normal : normal;
  }

  /// Desktop input D4: turns the view to look straight at planar [face],
  /// centred on it, keeping the camera's up as near to where it was as the
  /// new direction allows. False for a curved face.
  Future<bool> animateToFaceNormal(SelectionEntityRef face, {Duration duration = const Duration(milliseconds: 400)}) async {
    final normal = planarFaceNormal(face);
    final bounds = boundsOfPoints(_worldPointsOf([face]));
    if (normal == null || bounds == null) return false;
    final orientation = OrbitCamera.orientationLookingFrom(bounds.center + normal, bounds.center, normalToUp(normal, _camera.up));
    await _animateOrientationTo(orientation, toTarget: bounds.center, duration: duration);
    return true;
  }

  /// Desktop input D3: SOLIDWORKS' standard views (Ctrl+1 ... Ctrl+7). This
  /// app is Y-up with its isometric eye at (+1, +1, +1), as SOLIDWORKS is,
  /// so Front looks along -Z with Y up, Top down -Y with -Z up, and so on.
  Future<void> animateToStandardView(StandardView view, {Duration duration = const Duration(milliseconds: 400)}) {
    final orientation = switch (view) {
      StandardView.isometric => OrbitCamera.isometricOrientation(),
      _ => OrbitCamera.orientationLookingFrom(view.eye, vm.Vector3.zero(), view.up),
    };
    return _animateOrientationTo(orientation, duration: duration).then((_) {
      if (mounted) setState(_resyncCameraDependentOverlays);
    });
  }

  /// Desktop input D3: the keyboard's view nudges - arrows orbit by
  /// [yawDegrees]/[pitchDegrees] (as a drag would, about the target),
  /// Ctrl+arrows pan by screen pixels, Z / Shift+Z zoom about the centre.
  void orbitByDegrees(double yawDegrees, double pitchDegrees) {
    const perPixel = OrbitCamera.orbitSensitivity;
    setState(() {
      _turnAboutSpace();
      _camera.orbitByScreenDelta(yawDegrees * math.pi / 180 / perPixel, pitchDegrees * math.pi / 180 / perPixel);
      _resyncCameraDependentOverlays();
    });
  }

  void panByPixels(double dx, double dy) => setState(() {
        _camera.panByScreenDeltaUnderCursor(dx, dy, _viewportSize.height); // the model moves that many pixels on screen
        _resyncCameraDependentOverlays();
      });

  /// [scaleFactor] above 1 zooms out, as the wheel's does.
  void zoomByStep(double scaleFactor) => setState(() {
        _zoomCameraToward(scaleFactor, _viewportCenter());
        _resyncCameraDependentOverlays();
      });

  Future<void> animateToIsometric({Duration duration = const Duration(milliseconds: 400)}) {
    return _animateOrientationTo(OrbitCamera.isometricOrientation(), duration: duration);
  }

  /// On-device feedback (bug fix): [animateToPlane]'s own generalization to
  /// a custom (Feature-anchored) Plane, mirroring [PartViewport.
  /// initialViewBasis]'s relationship to [PartViewport.initialViewPlane] -
  /// [basis] already carries whatever flip/rotation the Sketch itself is
  /// oriented with (see [SketchPlaneBasis.oriented]/[SketchPlaneBasis.
  /// withOrientation]), so there's no separate flip/rotationQuarterTurns
  /// parameter here the way [animateToPlane] has.
  Future<void> animateToBasis(
    SketchPlaneBasis basis, {
    Duration duration = const Duration(milliseconds: 400),
  }) {
    return _animateOrientationTo(orientationFacingBasis(basis), toTarget: basis.origin, duration: duration);
  }

  /// Shared slerp-tween machinery [animateToPlane]/[animateToIsometric] both
  /// drive - factored out so the "swings through the back of the target
  /// mid-transition" double-cover fix (see the comment on the hemisphere
  /// check below) and the edge-overlay resync only need to exist once.
  ///
  /// On-device feedback (bug fix): [toTarget], when given, also animates
  /// [OrbitCamera.target] back to the plane's own origin alongside the
  /// orientation slerp - this used to only ever touch orientation, so
  /// "face the plane" was only true about *which way* the camera looked,
  /// not *where* it was actually centered. Nothing else in this class ever
  /// resets [OrbitCamera.target] on its own (only an explicit pan/
  /// [OrbitCamera.setTarget]/[OrbitCamera.reset] does), so if the user had
  /// panned at all before calling [animateToPlane]/[animateToBasis] - e.g.
  /// while exploring the part before confirming a new Sketch's orientation,
  /// or while orbiting a Sketch's own Orbit View before "Return to Default
  /// View" - the orientation alone would resolve to the mathematically
  /// correct facing direction while still being centered on wherever the
  /// user last panned to, which reads as "doesn't align to the sketch
  /// plane" even though the underlying quaternion math was never wrong.
  /// [animateToIsometric] passes no target - during orientation-definition
  /// the user is still free-orbiting to get their bearings, with no single
  /// "correct" center yet the way a resolved plane already has one.
  Future<void> _animateOrientationTo(
    vm.Quaternion to, {
    vm.Vector3? toTarget,
    required Duration duration,
  }) async {
    final from = _camera.orientation;
    // On-device feedback: the camera-into-sketch animation sometimes swung
    // through the *back* of the target plane mid-transition, even though the
    // final resting orientation (checked statically by
    // test/orientation_facing_plane_test.dart) was correct - a quaternion
    // and its negation represent the exact same static rotation (mathematically
    // indistinguishable, which is exactly why that test couldn't catch this),
    // but slerp-ing *towards* the "wrong-signed" copy of an otherwise-correct
    // target takes the long way around instead of the short one. Forcing
    // `to` onto the same hemisphere as `from` (equivalent to negating - a
    // quaternion and its negation are the same rotation, so this changes
    // nothing about where the animation ends, only the path it takes) is the
    // standard fix for this "double cover" quaternion interpolation pitfall.
    if (from.x * to.x + from.y * to.y + from.z * to.z + from.w * to.w < 0) {
      to = vm.Quaternion(-to.x, -to.y, -to.z, -to.w);
    }
    final fromTarget = _camera.target;
    final controller = AnimationController(vsync: this, duration: duration);
    final curved = CurvedAnimation(parent: controller, curve: Curves.easeInOut);
    void tick() {
      if (!mounted) return;
      _noteViewMoving();
      setState(() {
        _camera.orientation = from.slerp(to, curved.value);
        if (toTarget != null) {
          _camera.target = fromTarget + (toTarget - fromTarget) * curved.value;
        }
      });
    }

    controller.addListener(tick);
    try {
      await controller.forward();
    } finally {
      controller.removeListener(tick);
      controller.dispose();
      // C3: the camera orientation just changed - resync the edge overlay's
      // towards-camera bias (see [_syncEdgesNode]) for the new view.
      if (mounted) setState(_resyncCameraDependentOverlays);
    }
  }

  /// On-device feedback: matches this camera's target/distance to exactly
  /// what a 2D `SketchViewport` is currently showing, so a locked,
  /// non-interactive backdrop (`SketchScreen`'s shaded-body backdrop) stays
  /// visually in sync with the flat 2D canvas above it as it's panned/
  /// zoomed - unlike [animateToPlane], this only ever makes sense for a
  /// [PartViewport] built with a fixed [PartViewport.initialViewPlane], and
  /// jumps immediately rather than animating (called continuously as the
  /// 2D canvas moves, so an animated tween here would always be chasing a
  /// moving target).
  ///
  /// [pixelsPerUnit]/[panOffsetPx] mirror `SketchViewport`'s own
  /// `basePixelsPerUnit * zoom`/`panOffset` fields exactly; [canvasSize] is
  /// that same canvas's current render size. The math: the sketch-space
  /// point currently at the *centre* of the 2D canvas is derived by
  /// inverting `ViewTransform.sketchToScreen` at the canvas's own centre,
  /// then mapped into world space via [plane]'s basis (`sketchPointToWorld`,
  /// the same projection every other 3D-sketch-geometry consumer already
  /// uses) to become the new camera target; the distance is solved so the
  /// camera's vertical field of view exactly spans `canvasSize.height /
  /// pixelsPerUnit` world units at that target, matching flutter_scene's
  /// fixed `kCameraVerticalFovRadians` perspective FOV. This specific
  /// backdrop-sync computation assumes a perspective FOV match and hasn't
  /// been revisited for [OrbitCamera.isPerspective]'s now-real orthographic
  /// case (Phase 2 of the sketcher restructure) - flagged, not fixed, since
  /// this method is a locked-camera-sync special case, not the general
  /// [OrbitCamera.cameraFor] path every other caller goes through.
  /// Bug fix: [flip]/[rotationQuarterTurns] default to the identity - a
  /// caller syncing an oriented Sketch's own backdrop should pass the real
  /// values (see `SketchDto.flip`/`SketchDto.rotationQuarterTurns`), or the
  /// backdrop's camera target is derived from the plane's raw/unoriented
  /// basis while the ghost-outline overlay drawn on top of it (and the
  /// Sketch's own eventual Extrude) both use the oriented one - the two
  /// visibly drift out of registration with each other whenever orientation
  /// isn't the default.
  /// Item 6: this computation assumes [OrbitCamera.fovRadiansY] sits at its
  /// fixed [kCameraVerticalFovRadians] default (see this method's own doc
  /// comment above) - live-verified (grepping every call site in this repo)
  /// that this method has no caller at all, live or in tests: the
  /// "shaded-body backdrop" it targets predates Orbit View, which embeds
  /// its own independent [PartViewport] (`sketch_screen.dart`'s
  /// `_orbitViewportKey`) rather than driving a shared camera through this
  /// method. So there is currently no path by which scroll-wheel zoom's new
  /// live [OrbitCamera.fovRadiansY] (Item 6) could reach this method's
  /// camera already non-default - no reset-before-sync guard was added here
  /// for that reason. If a future caller revives this method, it should
  /// reset `_camera.fovRadiansY`/`_camera.halfHeight` to their defaults
  /// first, exactly like [OrbitCamera.reset] does, since this formula's
  /// `distance` solve only makes sense against that fixed default FOV.
  void syncToSketchViewport({
    required ReferencePlaneKind plane,
    required double pixelsPerUnit,
    required Offset panOffsetPx,
    required Size canvasSize,
    bool flip = false,
    int rotationQuarterTurns = 0,
  }) {
    if (pixelsPerUnit <= 0 || canvasSize.isEmpty) return;
    final basis = SketchPlaneBasis.oriented(plane, flip: flip, rotationQuarterTurns: rotationQuarterTurns);
    // Inverse of ViewTransform.sketchToScreen at screen-centre (originScreen
    // = screenCentre + panOffsetPx): the sketch-space point currently
    // rendered at the canvas's own centre.
    //
    // On-device feedback (round 3): reverted round 2's un-negated sketchX -
    // that was an unverified compensating guess made before
    // `test/orientation_facing_plane_test.dart` existed. That test now
    // proves `orientationFacingPlane`'s right/up/direction already matched
    // `SketchPlaneBasis` exactly for XZ at the time of round 2 (YZ was the
    // one genuinely wrong - see that function's own doc comment), so
    // negating sketchX here (the direct, provable inverse of
    // ViewTransform.sketchToScreen) was correct all along; the round-2 flip
    // introduced a real static mismatch between this backdrop and its own
    // (unrelated, always-correct) ghost-outline projection instead of
    // fixing anything.
    final sketchX = -panOffsetPx.dx / pixelsPerUnit;
    final sketchY = panOffsetPx.dy / pixelsPerUnit;
    final target = sketchPointToWorld(basis, sketchX, sketchY);
    final visibleWorldHeight = canvasSize.height / pixelsPerUnit;
    final distance = visibleWorldHeight / (2 * math.tan(kCameraVerticalFovRadians / 2));
    // No "did this actually change" guard here (vector_math's Vector3
    // doesn't override ==, so a same-value check would just always be
    // false) - the caller (SketchCanvas's onViewportChanged) already only
    // fires when its own pan/zoom/size genuinely changed, so this is
    // already called no more often than necessary.
    setState(() {
      _camera.target = target;
      _camera.distance = distance;
    });
  }

  void _handlePointerDown(PointerDownEvent event) {
    _gestureTravel = 0;
    if (event.kind == PointerDeviceKind.mouse) return;
    _activeTouches[event.pointer] = event.localPosition;
    _hadMultiTouch = _activeTouches.length > 1;
  }

  void _handlePointerMove(PointerMoveEvent event) {
    _gestureTravel += event.delta.distance;
    if (event.kind == PointerDeviceKind.mouse) {
      // Right and middle drags never get here - see [_mouseNavPointer].
      if (event.buttons & kPrimaryMouseButton != 0) {
        setState(() => _orbitBy(event.delta.dx, event.delta.dy));
      }
      return;
    }

    if (_activeTouches.length < 2) {
      setState(() => _orbitBy(event.delta.dx, event.delta.dy));
      return;
    }

    _hadMultiTouch = true;
    final before = Map<int, Offset>.from(_activeTouches);
    _activeTouches[event.pointer] = event.localPosition;
    _applyPinchPan(before, _activeTouches);
  }

  void _handlePointerEnd(PointerEvent event) {
    final wasTap = event is PointerUpEvent && !_hadMultiTouch && _gestureTravel < _tapTravelThreshold;
    if (event.kind != PointerDeviceKind.mouse) {
      _activeTouches.remove(event.pointer);
      if (_activeTouches.isEmpty) _hadMultiTouch = false;
    }
    if (wasTap) {
      _handleTap(event.localPosition);
    }
  }

  /// Bug fix (on-device feedback: "when in orthographic view looking
  /// directly at the canvas, picking an arc picks its chord instead;
  /// picking a circle errors - rotating the camera away fixes it"): every
  /// [hitTestBodies] call site below needs this to pass its own
  /// `orthographicHalfHeight` - see that function's own private
  /// `_worldUnitsPerPixelAtDepth` helper (`selection_hit_test.dart`) for
  /// why a straight-on orthographic ray needs it and a perspective one
  /// (this returns `null` for) doesn't.
  double? _orthographicHalfHeightOf(Camera camera) => camera is OrthographicCamera ? camera.halfHeight : null;

  /// Item 6's own counterpart to [_orthographicHalfHeightOf] - every
  /// [hitTestBodies]/[hitTestAllCandidates] call site below needs this too,
  /// for the same reason: [_worldUnitsPerPixelAtDepth]'s perspective branch
  /// (`selection_hit_test.dart`) now reads its FOV live off the camera it's
  /// hit-testing against, rather than assuming the fixed
  /// [kCameraVerticalFovRadians] constant every camera used to render at -
  /// see [OrbitCamera.fovRadiansY]'s own doc comment. Falls back to that
  /// same constant for an [OrthographicCamera] (where it's unused - the
  /// [_orthographicHalfHeightOf] branch takes over instead) purely to keep
  /// this a total function without an unreachable-`camera is`-branch
  /// assertion.
  double _perspectiveFovOf(Camera camera) =>
      camera is FixedPerspectiveCamera ? camera.fovRadiansY : kCameraVerticalFovRadians;

  /// Sectioning Tool: the world-space unit normal of one of the three fixed,
  /// origin-centered reference planes - the zeroed axis
  /// [ReferencePlaneKindX._zeroAxis] names, as a unit vector. That field is
  /// private to `reference_planes.dart`, so this is a small, deliberate
  /// duplication (this codebase's own documented preference for a tiny
  /// per-consumer helper over widening another file's public surface - see
  /// `section_gizmo.dart`'s own small duplicated helpers) rather than an
  /// import-visibility change.
  vm.Vector3 _referencePlaneNormal(ReferencePlaneKind plane) => switch (plane) {
        ReferencePlaneKind.xy => vm.Vector3(0, 0, 1),
        ReferencePlaneKind.xz => vm.Vector3(0, 1, 0),
        ReferencePlaneKind.yz => vm.Vector3(1, 0, 0),
      };

  /// Sectioning Tool: [bodyId]'s own face [faceId]'s unit normal, or null if
  /// that face isn't planar (see [MeshDto.faceIsPlanar] - permissive/`true`
  /// when the flag is missing entirely, same "not known, not known to be
  /// curved" contract `PartScreen._isFacePlanar`'s own doc comment
  /// documents, mirrored here since this file has no access to that
  /// PartScreen-private method) or the Body/face can't be found at all.
  /// Every backend [MeshDto] triangle owns its own 3 unique vertices with a
  /// per-vertex normal (see `mesh_geometry.dart`'s own `meshBuffersFromMesh`
  /// doc comment) - since a genuinely planar face's vertex normals are all
  /// identical, reading any one triangle belonging to [faceId] is exact, not
  /// an approximation.
  vm.Vector3? _bodyFaceNormal(String bodyId, int faceId) {
    for (final body in widget.bodies) {
      if (body.bodyId != bodyId) continue;
      final mesh = body.mesh;
      if (faceId >= 0 && faceId < mesh.faceIsPlanar.length && !mesh.faceIsPlanar[faceId]) {
        return null; // Curved face - not a valid section-plane anchor.
      }
      for (var i = 0; i < mesh.triangleIndices.length && i < mesh.faceIds.length; i++) {
        if (mesh.faceIds[i] != faceId) continue;
        final vertexIndex = mesh.triangleIndices[i][0];
        final n = mesh.normals[vertexIndex];
        return vm.Vector3(n[0], n[1], n[2]).normalized();
      }
      return null;
    }
    return null;
  }

  /// Assembly support Phase 20 Stage 2 (`docs/assembly-scope.md` §6 `[24]`):
  /// [ray] expressed in the focused Part's own local frame instead of the
  /// camera's world one - the inverse of [PartViewport.focusWorldTransformMatrix]
  /// applied to [Ray.origin] (a point - needs the full inverse, rotation
  /// *and* translation) and [Ray.direction] (a direction - needs only the
  /// inverse's rotation component, via [vm.Matrix4.rotated3]; translating a
  /// direction makes no sense). Every Body/sketch-plane/created-Plane
  /// hit-test this file calls (`hitTestBodies`/`hitTestSketchPlane`/
  /// `hitTestCreatePlanes`) operates on the focused Part's own **local**
  /// geometry - unaffected by focus, this is what those calls need instead
  /// of the raw camera ray; the three fixed reference planes
  /// (`hitTestReferencePlanes`) are a viewport convention, never Part-owned,
  /// and stay on the plain world [ray]. Identity
  /// [PartViewport.focusWorldTransformMatrix] (nothing focused, or focused
  /// exactly at the document root) makes this the exact same ray as [ray]
  /// itself - zero behavior change for every existing non-assembly or
  /// root-focused scenario.
  ///
  /// Correctness note, load-bearing for every caller below: `RigidTransform`
  /// (`docs/assembly-scope.md` §1) is a pure rotation+translation, never a
  /// scale - its inverse is therefore also a rigid isometry, so a
  /// `HoverHit.rayT`/similar computed against the *local* ray this returns
  /// stays numerically equal to the same physical point's distance along
  /// the original *world* [ray] (both parametrizations trace the same line
  /// at the same "speed"). `ray.at(t)` and `_toLocalRay(ray).at(t)` name the
  /// same physical point in their own respective frames for any shared `t`
  /// - what lets [_recomputeHover]'s "compete candidates by `rayT`" logic,
  /// and a caller like [_handleTap]'s own section-placement branch (which
  /// hit-tests against the local ray but then reads the resulting `rayT`
  /// back against the *world* [ray] to get a real on-screen 3D point),
  /// mix local- and world-space candidates with no renormalization.
  vm.Ray _toLocalRay(vm.Ray ray) {
    final focusTransform = widget.focusWorldTransformMatrix;
    if (focusTransform == null) return ray;
    return localRayFromWorldRay(focusTransform, ray);
  }

  /// Converts a confirmed tap into a [ReferencePlaneKind] hit-test, via the
  /// same [PerspectiveCamera.screenPointToRay] `flutter_scene` already
  /// builds for its own picking/`raycast.dart` - reused here rather than
  /// reimplementing screen-to-world unprojection by hand.
  void _handleTap(Offset localPosition) {
    final camera = _camera.cameraFor(_viewportSize);
    final ray = camera.screenPointToRay(localPosition, _viewportSize);
    final localRay = _toLocalRay(ray);
    // Sectioning Tool: while [SectionPanel] is open and awaiting a fresh
    // placement, a tap re-anchors the active section instead of doing
    // whatever it would ordinarily do (selecting a reference plane, opening
    // a created Plane's context sheet, picking a sketch entity) - checked
    // first, ahead of every other tap target below, same "this panel is
    // live for the whole time it's open" precedence [MoveBodyPanel]'s own
    // rotation-axis pick already has. Tries, in order: a fixed reference
    // plane, an existing created Plane in front of the model, then a planar Body face (a curved
    // face is silently rejected - falls through to whatever this tap would
    // ordinarily hit instead, mirroring how a curved-face tap already has
    // no effect for Create Plane's own `offsetFace` mode).
    if (widget.sectionPlacementActive && widget.onSectionPlacementTap != null) {
      // Origin O3a (code review): the default planes are drawn in the focused part's frame under Make Focus; a section plane is world.
      final referenceHit = hitTestReferencePlanes(localRay, halfSize: _referencePlaneHalfSize, hidden: widget.hiddenReferencePlanes);
      if (referenceHit != null) {
        final focusTransform = widget.focusWorldTransformMatrix;
        final normal = _referencePlaneNormal(referenceHit.plane);
        widget.onSectionPlacementTap!(
          focusTransform == null ? vm.Vector3.zero() : focusTransform.transformed3(vm.Vector3.zero()),
          focusTransform == null ? normal : focusTransform.rotated3(normal).normalized(),
        );
        return;
      }
      final faceHit = hitTestBodies(
        ray: localRay,
        viewportSize: _viewportSize,
        bodies: widget.bodies,
        filter: const SelectionFilterState(vertex: false, edge: false, face: true, body: false),
        facesOccludeOtherHits: widget.renderMode.showsFilledFaces && !widget.bodiesHidden,
        orthographicHalfHeight: _orthographicHalfHeightOf(camera),
        fovRadiansY: _perspectiveFovOf(camera),
      );
      // A created Plane may be as large as the part, so it is picked over the model as everywhere, and never through it.
      final hidesPlane = faceHit != null && !widget.bodiesHidden;
      final createHit = _createPlaneHit(localRay, overModel: hidesPlane);
      if (createHit != null && (!hidesPlane || createHit.rayT * ray.direction.length <= faceHit.rayT)) {
        final geometry = widget.createPlanes[createHit.featureId];
        if (geometry != null) {
          widget.onSectionPlacementTap!(geometry.origin, geometry.normal);
          return;
        }
      }
      if (faceHit != null && faceHit.entity.kind == SelectionEntityKind.face) {
        final normal = _bodyFaceNormal(faceHit.entity.bodyId, faceHit.entity.id);
        if (normal != null) {
          // Assembly support Phase 20 Stage 4: [_bodyFaceNormal] reads the
          // focused Part's own *local* mesh data - a direction, not a
          // point, so it needs the focus transform's rotation component
          // only ([vm.Matrix4.rotated3]) to become a real world-space
          // normal consistent with the hit point (already
          // world-space, per [_toLocalRay]'s own rayT-invariance doc
          // comment) - passing the raw local normal alongside a world
          // point would otherwise anchor a new section plane facing the
          // wrong way the instant the focused Part is actually rotated.
          final worldNormal =
              (widget.focusWorldTransformMatrix ?? vm.Matrix4.identity()).rotated3(normal).normalized();
          widget.onSectionPlacementTap!(pointAtRayDistance(ray, faceHit.rayT), worldNormal);
          return;
        }
      }
      // A curved face with a Plane behind it: not that Plane's ordinary tap either, which would open its menu.
      if (createHit != null) return;
      // Missed every valid placement target - falls through to this tap's
      // ordinary meaning below, same as every other picking flow in this
      // app when a tap lands on empty space or an ineligible target.
    }
    final pivotHit = widget.sketchPlaneBasis == null ? _orbitPivotHitAt(localPosition) : null;
    // The plane hits' rayT is along the raw (non-unit) picking ray; the pivot's is a distance.
    final scale = ray.direction.length;
    var hit = _referencePlaneHit(localRay, overModel: pivotHit != null); // the focused part's planes (Origin O3a)
    // The model in front of a plane hides it, unless a plane is what is wanted.
    if (!widget.planesFirst && hit != null && pivotHit != null && pivotHit.distance < hit.rayT * scale) hit = null;
    // Orbit mode on the part / assembly screens (not the sketcher, where a tap means sketch): a tap on the model sets
    // the rotation pivot there, unless a plane is nearer on the same ray, which keeps its own meaning.
    // F-2: a touch feature. With a mouse the click falls through to its ordinary meaning (plane tap, background tap).
    final setsPivot = orbitTapSetsPivot(
      mouseDriven: _mouseDriven,
      selectionMode: widget.selectionMode,
      drawCursorMode: widget.drawCursorMode,
      hasSketchPlane: widget.sketchPlaneBasis != null,
    );
    var createPlaneHit = _createPlaneHit(localRay, overModel: pivotHit != null);
    if (!widget.planesFirst && createPlaneHit != null && pivotHit != null && pivotHit.distance < createPlaneHit.rayT * scale) createPlaneHit = null;
    if (setsPivot) {
      final planeDistances = [
        if (hit != null) hit.rayT * scale,
        if (createPlaneHit != null) createPlaneHit.rayT * scale,
      ];
      final outcome = resolveOrbitTap(
        pivotDistance: pivotHit?.distance,
        planeDistance: planeDistances.isEmpty ? null : planeDistances.reduce(math.min),
      );
      if (outcome == OrbitTapOutcome.setPivot) {
        setRotationPivot(pivotHit!.point, on: pivotHit.bodyId);
        return;
      }
    }
    if (hit != null) {
      widget.onPlaneTap(hit.plane);
      return;
    }
    // C3: checked after the three fixed reference planes so those keep
    // first claim on a tap (see [PartViewport.onCreatePlaneTap]'s own doc
    // comment).
    if (createPlaneHit != null) {
      widget.onCreatePlaneTap?.call(createPlaneHit.featureId);
      return;
    }
    // Sketcher restructure Phase 2: the embedded 3D sketcher's own plane -
    // see [PartViewport.sketchPlaneBasis]'s own doc comment for why this is
    // checked last but is, in practice, mutually exclusive with the checks
    // above.
    final sketchPlaneBasis = widget.sketchPlaneBasis;
    if (sketchPlaneBasis != null) {
      final sketchHit = hitTestSketchPlane(localRay, sketchPlaneBasis);
      if (sketchHit != null) {
        if (widget.preferEntityPick) {
          final (localX, localY) = worldPointToSketch(sketchPlaneBasis, sketchHit.$1);
          final nearExisting = widget.hasEntityNearSketchTap?.call(localX, localY) ?? false;
          if (!nearExisting) {
            // vertex/edge only by default - a face isn't a valid dimension
            // target (no `pickReferenceGhostFace`-equivalent exists there),
            // and leaving `filter.face` at its default `true` would
            // otherwise swallow the tap silently (onSketchEntityTap fired
            // with a `.face` kind widget.onSketchEntityTap has no case for)
            // instead of correctly falling through to the ordinary
            // plane-tap miss behavior below. On-device feedback: Convert
            // Entities widens this via [preferEntityPickIncludesFace].
            final bodyHit = hitTestBodies(
              ray: localRay,
              viewportSize: _viewportSize,
              bodies: widget.bodies,
              sketchGeometries: _otherSketchPickGeometries,
              filter: _preferEntityPickFilter,
              occludeOtherSketches: true,
              facesOccludeOtherHits: widget.renderMode.showsFilledFaces && !widget.bodiesHidden,
              orthographicHalfHeight: _orthographicHalfHeightOf(camera),
              fovRadiansY: _perspectiveFovOf(camera),
            );
            if (bodyHit != null) {
              widget.onSketchEntityTap?.call(bodyHit.entity);
              return;
            }
          }
        }
        widget.onSketchPlaneTap?.call(sketchHit.$1, _localPixelsPerSketchUnit(sketchHit.$1, sketchPlaneBasis));
        return;
      }
    }
    // Empty space: also puts the rotation pivot back to the view target.
    if (setsPivot && _touchPivot != null) setState(() => _touchPivot = null);
    widget.onBackgroundTap();
  }

  /// What [PartViewport.preferEntityPick]'s hit test takes: Body corners, edges and faces as asked, and every kind of sketch entity or only Points.
  SelectionFilterState get _preferEntityPickFilter {
    final curves = !widget.preferEntityPickOtherSketchPointsOnly;
    return SelectionFilterState(
      vertex: widget.preferEntityPickIncludesVertex,
      edge: widget.preferEntityPickIncludesEdge,
      face: widget.preferEntityPickIncludesFace,
      body: false,
      sketchLine: curves,
      sketchCircle: curves,
      sketchArc: curves,
      sketchEllipse: curves,
      sketchEllipseArc: curves,
      sketchSpline: curves,
      sketchText: curves,
    );
  }

  /// [PartViewport.preferEntityPickIncludesOtherSketches]'s geometry: every sketch but the one being edited (which the controller picks itself).
  Map<String, SketchGeometry3D> get _otherSketchPickGeometries => !widget.preferEntityPickIncludesOtherSketches
      ? const {}
      : {
          for (final entry in widget.sketchGeometries.entries)
            if (entry.key != widget.activeSketchFeatureId) entry.key: entry.value,
        };

  void _handlePointerSignal(PointerSignalEvent event) {
    if (event is PointerScrollEvent) {
      // Scrolling "down" (positive dy) zooms out - same convention as
      // SketchCanvas. Under the old distance-based dolly zoom a bigger
      // `distance` meant more zoomed out; under Item 6's FOV/halfHeight lens
      // zoom a bigger `fovRadiansY`/`halfHeight` means the same thing (a
      // wider-angle lens sees more of the scene, reading as "further away"),
      // so the same [scaleFactor] convention carries over unchanged.
      // Desktop input D1: scaled by the scroll distance (one notch keeps the
      // old 10 %) so a trackpad's stream of small deltas doesn't zoom a full
      // notch per event - see [wheelZoomFactor].
      final scaleFactor = wheelZoomFactor(event.scrollDelta.dy, invert: ControlsPreferences.invertWheel);
      // Item 6 (on-device feedback, repeated across several rounds:
      // zooming in on a Body's corner lost it from view far too soon): a
      // prior fix (zoomTowardScreenPoint) only anchored *which* point a
      // distance-based dolly moved toward - it never stopped being a dolly,
      // so an off-axis point still swept toward the frame edge under
      // ordinary perspective foreshortening. This now zooms the camera's
      // lens instead of moving the camera - see [OrbitCamera.fovRadiansY]'s
      // own doc comment - branching on [OrbitCamera.isPerspective] since
      // the two projections track independent live zoom state
      // ([OrbitCamera.fovRadiansY] vs. [OrbitCamera.halfHeight]).
      setState(() => _zoomCameraToward(scaleFactor, event.localPosition));
    }
  }

  /// The lens zoom shared by the wheel and a Shift+middle drag: a
  /// [scaleFactor] above 1 zooms out, anchored on [screenPoint].
  void _zoomCameraToward(double scaleFactor, Offset screenPoint) {
    _stopFit(byHand: true);
    _noteViewMoving();
    _forgetFarSpace();
    if (_camera.isPerspective) {
      _camera.zoomFovTowardScreenPoint(scaleFactor, screenPoint, _viewportSize);
    } else {
      _camera.zoomHalfHeightTowardScreenPoint(scaleFactor, screenPoint, _viewportSize);
    }
  }

  /// Bug fix (on-device feedback, immediately following Item 6: "pinch to
  /// zoom does not function at all"): this used to call [_camera.
  /// zoomByFactor], which only ever changes [OrbitCamera.distance] - Item 6
  /// deliberately left that call alone as a documented fast-follow (the
  /// plan's own "distance should now only change via reset()/frameRadius()
  /// (and optionally pinch-zoom as a fast-follow)"), not realizing the
  /// consequence under [OrbitCamera.isPerspective] `false`: [distance] no
  /// longer has *any* visual effect at all once [orthographicCameraFor]
  /// reads [OrbitCamera.halfHeight] directly instead of deriving it from
  /// [distance] (see that function's own doc comment) - so on the app's
  /// default orthographic startup view, a pinch gesture moved [distance]
  /// exactly as before yet produced literally zero on-screen change,
  /// reading as "does not function at all". Mirrors [_handlePointerSignal]'s
  /// identical [OrbitCamera.isPerspective] branch onto
  /// [OrbitCamera.zoomFovTowardScreenPoint]/[OrbitCamera.
  /// zoomHalfHeightTowardScreenPoint] instead, anchored at [afterCentroid]
  /// (the pinch gesture's own natural "point under the fingers", the same
  /// role [event.localPosition] plays for a scroll tick) - a pinch now zooms
  /// the camera's lens exactly like scroll-wheel zoom does, rather than a
  /// distance-based dolly that (in orthographic mode) no longer does
  /// anything visible at all.
  void _applyPinchPan(Map<int, Offset> before, Map<int, Offset> after) {
    _stopFit(byHand: true);
    final beforeCentroid = _centroidOf(before.values);
    final afterCentroid = _centroidOf(after.values);
    final beforeSpread = _averageSpread(before.values, beforeCentroid);
    final afterSpread = _averageSpread(after.values, afterCentroid);
    final panDelta = afterCentroid - beforeCentroid;
    _noteViewMoving();

    setState(() {
      _forgetFarSpace();
      _camera.panByScreenDelta(panDelta.dx, panDelta.dy);
      if (beforeSpread > 1e-6) {
        final scaleFactor = beforeSpread / afterSpread;
        if (_camera.isPerspective) {
          _camera.zoomFovTowardScreenPoint(scaleFactor, afterCentroid, _viewportSize);
        } else {
          _camera.zoomHalfHeightTowardScreenPoint(scaleFactor, afterCentroid, _viewportSize);
        }
      }
    });
  }

  Offset _centroidOf(Iterable<Offset> points) {
    var sum = Offset.zero;
    for (final point in points) {
      sum += point;
    }
    return sum / points.length.toDouble();
  }

  double _averageSpread(Iterable<Offset> points, Offset centroid) {
    if (points.length < 2) return 0;
    var total = 0.0;
    for (final point in points) {
      total += (point - centroid).distance;
    }
    return total / points.length;
  }

  // --- Stage 23 Items 2/3: selection-mode cursor/hover dispatch -----------
  //
  // Everything below is purely additive on top of the existing
  // orbit/pan/zoom/tap gesture handlers above - none of those methods are
  // modified by a single line, per Item 7's "do not touch the existing
  // orbit logic in any way". These wrappers only decide, per pointer event,
  // whether to forward to the existing orbit handler (selection mode off)
  // or to the new selection-mode cursor logic (selection mode on); orbit
  // mode's own behaviour is unreachable from here.

  Offset _viewportCenter() => Offset(_viewportSize.width / 2, _viewportSize.height / 2);

  void _onPointerDown(PointerDownEvent event) {
    if (_turntable.running) setTurntable(false);
    _turnsAboutSpace = false;
    _lastPointerLocal = event.localPosition;
    _noteDeviceKind(event.kind);
    InputDebug.note('down', event, navPointer: _mouseNavPointer);
    // Desktop input D1: a middle or right press drags the view in every
    // mode, ahead of gizmos, marquee and select - see [_mouseNavPointer].
    final middleDoubleClick = _middleDoubleClick.registerPress(event);
    if (isMouseNavPress(event)) {
      // Desktop input D2: a middle double-click fits the view (the Reset
      // view button) and starts no drag.
      if (middleDoubleClick) {
        widget.spaceCursor == null ? zoomToFit() : widget.spaceCursor!.fitAsked();
        return;
      }
      _mouseNavPointer = event.pointer;
      _mouseNavAnchor = event.localPosition;
      _mouseNavIsSecondary = event.buttons == kSecondaryMouseButton;
      _mouseNavIsMiddle = event.buttons == kMiddleMouseButton;
      _mouseNavTravel = 0;
      _orbitPivot = event.buttons & kMiddleMouseButton != 0 ? _orbitPivotAt(event.localPosition) : null;
      return;
    }
    if (_activeSpaceCursor case final space?) {
      _drawCursorGestureTravel = 0;
      _handlePointerDown(event);
      if (event.kind == PointerDeviceKind.mouse) {
        space.mouseAt(event.localPosition.dx, event.localPosition.dy);
        space.mouseDown(event.localPosition.dx, event.localPosition.dy);
      } else if (_activeTouches.length == 1) {
        space.fingerDown(event.localPosition.dx, event.localPosition.dy);
      } else {
        space.interrupted();
      }
      return;
    }
    // Sectioning Tool: a gizmo-handle grab takes top priority over every
    // other pointer behavior (orbit, marquee-select, draw-cursor) - the
    // same "checked first, ahead of everything else" precedence
    // `hitTestSectionGizmo` is documented to need in `part_viewport.dart`'s
    // own hit-test chain per this tool's own brief. Only armed while
    // [PartViewport.activeSectionId] actually names one of
    // [PartViewport.sectionPlanes] - i.e. only while [SectionPanel] is open
    // and editing a specific section.
    if (_tryBeginSectionGizmoDrag(event.localPosition, event.pointer)) {
      // Bug fix ("two-finger drag/pinch-zoom doesn't work in certain
      // circumstances" while a gizmo handle is being dragged): this
      // drag-owning pointer used to never reach [_handlePointerDown] at all
      // (this method returned right here) - the only place that populates
      // [_activeTouches] - so a genuine second finger's own down/move saw
      // exactly *one* active touch, routing its move into a single-finger
      // orbit instead of [_applyPinchPan]. Feeding it through here too
      // (pure bookkeeping - a no-op for a mouse pointer, no camera effect)
      // lets that second finger be correctly recognised as forming a
      // two-touch gesture. [_tryBeginSectionGizmoDrag] itself now also
      // refuses to start a fresh drag at all once another touch is already
      // down (see its own doc comment) - the companion half of this fix,
      // for the opposite ordering.
      _handlePointerDown(event);
      return;
    }
    // A made plane's handles: as the section gizmo's.
    if (_tryBeginPlaneResize(event.localPosition, event)) {
      _handlePointerDown(event);
      return;
    }
    // Assembly support Phase 5: the Move/Rotate gizmo's own handle grab -
    // same "checked first, ahead of everything else" precedence as the
    // section gizmo just above (a manipulator grab always wins over
    // orbit/select/draw-cursor). Only armed while
    // [PartViewport.selectedOccurrenceTransform] is non-null - i.e. only
    // while a top-level Occurrence is selected in Assembly lens (see that
    // field's own doc comment for the full gating).
    if (_tryBeginComponentGizmoDrag(event.localPosition, event.pointer)) {
      // Bug fix: same [_activeTouches] bookkeeping as the section gizmo's
      // own grab just above - see that branch's own doc comment.
      _handlePointerDown(event);
      return;
    }
    if (widget.selectionMode) {
      _refreshHover();
      // P25: mirrors sketch_canvas.dart's own "the marquee gesture only
      // ever tracks one pointer - a second finger touching down mid-drag
      // is ignored outright" - never reaches _handlePointerDown at all
      // while a marquee is already active.
      if (_marqueeActive) return;
      // Fix 4: starts the tap/drag disambiguation for this gesture, mirroring
      // the orbit handler's own _gestureTravel reset in _handlePointerDown.
      _selectionGestureTravel = 0;
      // Bug-fix round: also feeds this pointer into the same _activeTouches
      // bookkeeping orbit mode uses, by calling _handlePointerDown itself
      // (unmodified - it's pure bookkeeping, no camera side effect) rather
      // than duplicating it - so a second finger touching down while
      // selecting is recognised for pinch-zoom/two-finger-pan below,
      // exactly like orbit mode already gets for free.
      _handlePointerDown(event);
      _selectOtherFired = false;
      // P25: a second finger joining cancels any pending long-press -
      // becomes a pinch/pan gesture instead, never a marquee.
      if (_activeTouches.length > 1) {
        _cancelMarqueeLongPress();
        _cancelSelectOtherHold();
      } else if (_isSecondClickOfSelectOtherGesture() && _hoverHit != null) {
        // Bug report ("Select Other"): the second click of a
        // click-then-click-and-hold, with the cursor already over existing
        // geometry ([_hoverHit], not a fresh hit-test at the tap's own
        // position - see [_isSecondClickOfSelectOtherGesture]'s own doc
        // comment for why) - arm the hold timer instead of the marquee's
        // (which only ever arms over empty space, so the two can never
        // both fire for the same gesture).
        _maybeStartSelectOtherHold(event.localPosition);
      } else if (event.kind == PointerDeviceKind.mouse) {
        // Desktop input D2: a mouse box select starts on drag, not after a
        // hold - see [_mouseMarqueeDownScreen].
        // Only where a box selects anything: the embedded sketch (part
        // and assembly box select is not built yet).
        _mouseGrabDownScreen =
            widget.sketchPlaneBasis != null && widget.onSketchGrabStart != null ? event.localPosition : null;
        final boxSelects = widget.sketchPlaneBasis != null ? widget.onMarqueeSelect != null : widget.onBoxSelect != null;
        _mouseMarqueeDownScreen =
            boxSelects && !_hasEntityNearScreenPoint(event.localPosition) ? event.localPosition : null;
      } else {
        _maybeStartMarqueeLongPress(event.localPosition);
      }
      return;
    }
    if (widget.drawCursorMode) {
      // P16: same tap/drag disambiguation reset as the selectionMode branch
      // above, for the draw cursor's own gesture.
      _drawCursorGestureTravel = 0;
      _handlePointerDown(event);
      return;
    }
    _handlePointerDown(event);
  }

  /// [PartViewport.spaceCursor] when it has the pointer: null also while it leaves turning the view to this widget.
  SpaceCursor? get _activeSpaceCursor {
    final space = widget.spaceCursor;
    return space == null || space.turns ? null : space;
  }

  void _onPointerMove(PointerMoveEvent event) {
    InputDebug.note('move', event, navPointer: _mouseNavPointer);
    if (event.pointer == _mouseNavPointer) {
      _applyMouseNavigation(event);
      return;
    }
    _noteDeviceKind(event.kind);
    if (_activeSpaceCursor case final space?) {
      _drawCursorGestureTravel += event.delta.distance;
      if (event.kind == PointerDeviceKind.mouse) {
        space.mouseAt(event.localPosition.dx, event.localPosition.dy);
      } else if (_activeTouches.length < 2) {
        // Where a second finger's pinch starts from.
        _activeTouches[event.pointer] = event.localPosition;
        final by = event.delta * _cursorDragSensitivity;
        space.swiped(by.dx, by.dy, event.localPosition.dx, event.localPosition.dy);
      } else {
        _hadMultiTouch = true;
        final before = Map<int, Offset>.from(_activeTouches);
        _activeTouches[event.pointer] = event.localPosition;
        _applyPinchPan(before, _activeTouches);
      }
      return;
    }
    // Bug fix: only the pointer that started this drag continues it - see
    // [_sectionDragPointerId]'s own doc comment. Any other pointer's move
    // falls through to the normal handling below, which keeps
    // [_activeTouches] correctly up to date.
    if (_sectionDragHandle != null && event.pointer == _sectionDragPointerId) {
      // Bug fix ("two-finger drag/pinch-zoom doesn't work in certain
      // circumstances"): keeps this pointer's own entry in [_activeTouches]
      // (added when the drag began - see [_onPointerDown]'s own doc
      // comment) live rather than frozen at its down position, so a second,
      // genuinely independent finger's own [_applyPinchPan] math measures
      // this one's real motion too, not a stale anchor point.
      if (event.kind != PointerDeviceKind.mouse) _activeTouches[event.pointer] = event.localPosition;
      _updateSectionGizmoDrag(event.localPosition);
      return;
    }
    if (_planeResize != null && event.pointer == _planeResizePointerId) {
      if (event.kind != PointerDeviceKind.mouse) _activeTouches[event.pointer] = event.localPosition;
      _updatePlaneResize(event.localPosition);
      return;
    }
    // Assembly support Phase 5: same pointer-ownership gating as the
    // section gizmo just above, applied to the component gizmo's own drag
    // - see [_sectionDragPointerId]'s own doc comment for the stuck-touch-
    // state bug class this guards against.
    if (_componentGizmoDragHandle != null && event.pointer == _componentGizmoDragPointerId) {
      // Bug fix: same live [_activeTouches] update as the section gizmo's
      // own drag just above.
      if (event.kind != PointerDeviceKind.mouse) _activeTouches[event.pointer] = event.localPosition;
      _updateComponentGizmoDrag(event.localPosition);
      return;
    }
    if (widget.selectionMode) {
      if (_marqueeActive) {
        setState(() => _marqueeCurrentScreen = event.localPosition);
        return;
      }
      if (_mouseGrabActive) {
        _updateMouseGrab(event.localPosition);
        return;
      }
      final mouseGrabDown = _mouseGrabDownScreen;
      if (mouseGrabDown != null &&
          event.kind == PointerDeviceKind.mouse &&
          (event.localPosition - mouseGrabDown).distance > _tapTravelThreshold) {
        _mouseGrabDownScreen = null;
        if (_beginMouseGrab(mouseGrabDown)) {
          _mouseMarqueeDownScreen = null;
          _cancelSelectOtherHold();
          _mouseGrabActive = true;
          _updateMouseGrab(event.localPosition);
          return;
        }
      }
      final mouseMarqueeDown = _mouseMarqueeDownScreen;
      if (mouseMarqueeDown != null &&
          event.kind == PointerDeviceKind.mouse &&
          (event.localPosition - mouseMarqueeDown).distance > _tapTravelThreshold) {
        _mouseMarqueeDownScreen = null;
        _cancelSelectOtherHold();
        _startMarquee(mouseMarqueeDown, byMouse: true);
        setState(() => _marqueeCurrentScreen = event.localPosition);
        return;
      }
      if (_marqueeLongPressTimer != null) {
        final down = _marqueeDownScreen;
        if (down != null && (event.localPosition - down).distance > _tapTravelThreshold) {
          _cancelMarqueeLongPress();
        }
      }
      if (_selectOtherHoldTimer != null) {
        final down = _selectOtherDownScreen;
        if (down != null && (event.localPosition - down).distance > _tapTravelThreshold) {
          _cancelSelectOtherHold();
        }
      }
      _selectionGestureTravel += event.delta.distance;
      if (event.kind == PointerDeviceKind.mouse) {
        _handleSelectionPointerHover(event.localPosition);
        return;
      }
      if (_activeTouches.length < 2) {
        _handleSelectionPointerMove(event.delta);
        return;
      }
      // Bug-fix round: pinch-zoom/two-finger-pan must still work while
      // selecting - reuses _applyPinchPan (the same method orbit mode's own
      // _handlePointerMove calls) directly, without editing that method or
      // _handlePointerMove's body at all.
      _hadMultiTouch = true;
      final before = Map<int, Offset>.from(_activeTouches);
      _activeTouches[event.pointer] = event.localPosition;
      _applyPinchPan(before, _activeTouches);
      return;
    }
    if (widget.drawCursorMode) {
      // P16: mirrors the selectionMode branch above exactly, retargeted to
      // the draw cursor's own move/hover handlers.
      _drawCursorGestureTravel += event.delta.distance;
      if (event.kind == PointerDeviceKind.mouse) {
        _handleDrawCursorHover(event.localPosition);
        return;
      }
      if (_activeTouches.length < 2) {
        _handleDrawCursorMove(event.delta);
        return;
      }
      _hadMultiTouch = true;
      final before = Map<int, Offset>.from(_activeTouches);
      _activeTouches[event.pointer] = event.localPosition;
      _applyPinchPan(before, _activeTouches);
      return;
    }
    _handlePointerMove(event);
  }

  void _onPointerEnd(PointerEvent event) {
    InputDebug.note(event is PointerCancelEvent ? 'cancel' : 'up', event, navPointer: _mouseNavPointer);
    if (event.pointer == _mouseNavPointer) {
      _endMouseNavigation(event);
      return;
    }
    if (_activeSpaceCursor case final space?) {
      final wasTap = event is PointerUpEvent && !_hadMultiTouch && _drawCursorGestureTravel < _tapTravelThreshold;
      if (event.kind != PointerDeviceKind.mouse) {
        _activeTouches.remove(event.pointer);
        if (_activeTouches.isEmpty) _hadMultiTouch = false;
      }
      if (wasTap) {
        space.tapped(event.localPosition.dx, event.localPosition.dy);
      } else if (event is PointerUpEvent) {
        space.released();
      } else {
        space.interrupted();
      }
      setState(_resyncCameraDependentOverlays);
      return;
    }
    // Bug fix: only the pointer that started this drag can end it - see
    // [_sectionDragPointerId]'s own doc comment. Any other pointer's
    // up/cancel event falls through to the normal handling below, which
    // correctly removes it from [_activeTouches] instead of leaving an
    // orphaned entry that never gets removed.
    if (_sectionDragHandle != null && event.pointer == _sectionDragPointerId) {
      // Bug fix ("two-finger drag/pinch-zoom doesn't work in certain
      // circumstances"): this pointer was added to [_activeTouches] when
      // its drag began (see [_onPointerDown]'s own doc comment) - remove it
      // now, same as every other gesture's own pointer-up handling, so it
      // doesn't linger as a stale/orphaned entry that would poison a later
      // touch's own [_activeTouches.length] check.
      if (event.kind != PointerDeviceKind.mouse) {
        _activeTouches.remove(event.pointer);
        if (_activeTouches.isEmpty) _hadMultiTouch = false;
      }
      setState(() {
        _sectionDragHandle = null;
        _sectionDragPointerId = null;
        _sectionDragSectionId = null;
        _sectionDragStartBasis = null;
        _sectionDragRenderBasis = null;
        _syncSectionNodes();
      });
      widget.onSectionGizmoDragEnd?.call();
      return;
    }
    if (_planeResize case final drag? when event.pointer == _planeResizePointerId) {
      if (event.kind != PointerDeviceKind.mouse) {
        _activeTouches.remove(event.pointer);
        if (_activeTouches.isEmpty) _hadMultiTouch = false;
      }
      final extent = _planeResizeExtent;
      setState(_clearPlaneResize);
      // Whoever owns the plane gives it the new size in the same frame.
      if (extent != null && extent != drag.plane.extent) widget.onPlaneResized?.call(drag.featureId, extent);
      setState(_syncCreatePlaneNodes);
      return;
    }
    // Assembly support Phase 5: same pointer-ownership gating as the
    // section gizmo just above.
    if (_componentGizmoDragHandle != null && event.pointer == _componentGizmoDragPointerId) {
      // Bug fix: same [_activeTouches] cleanup as the section gizmo's own
      // drag-end just above.
      if (event.kind != PointerDeviceKind.mouse) {
        _activeTouches.remove(event.pointer);
        if (_activeTouches.isEmpty) _hadMultiTouch = false;
      }
      setState(_clearComponentGizmoDragState);
      widget.onComponentGizmoDragEnd?.call();
      return;
    }
    if (widget.selectionMode) {
      if (_marqueeActive) {
        if (event.kind != PointerDeviceKind.mouse) {
          _activeTouches.remove(event.pointer);
          if (_activeTouches.isEmpty) _hadMultiTouch = false;
        }
        setState(() {
          _endMarquee();
        });
        return;
      }
      // A mouse drag that picked up a sketch entity ends with the button: it drops, and the release is not a tap.
      if (_mouseGrabActive) {
        _mouseGrabActive = false;
        _mouseGrabDownScreen = null;
        widget.onSketchGrabEnd?.call();
        return;
      }
      _mouseGrabDownScreen = null;
      // A pending (not yet fired) long-press timer never gets the chance to
      // fire if its pointer lifts first - mirrors sketch_canvas.dart's own
      // _cancelLongPress call at the same point.
      _cancelMarqueeLongPress();
      _mouseMarqueeDownScreen = null;
      // Bug report ("Select Other"): same "lifting first cancels the
      // pending hold" rule as the marquee's own long-press just above.
      _cancelSelectOtherHold();
      // Fix 4: tap-to-select - a pointer-up that stayed within the tap
      // travel threshold commits the current hover, the same logic the
      // removed "Select" button used to call. A drag that moved the cursor
      // (PointerCancel, or PointerUp past the threshold) commits nothing -
      // nor does the tail end of a pinch (fingers lifting one at a time),
      // per [_hadMultiTouch] below, mirroring orbit mode's own
      // _handlePointerEnd exactly.
      //
      // Bug report ("Select Other"): also suppressed once [_selectOtherFired]
      // - this same still-down pointer already opened the Select Other list
      // mid-gesture, so its eventual lift must not also toggle a normal
      // selection.
      final wasTap = event is PointerUpEvent &&
          !_hadMultiTouch &&
          !_selectOtherFired &&
          _selectionGestureTravel < _tapTravelThreshold;
      if (event.kind != PointerDeviceKind.mouse) {
        _activeTouches.remove(event.pointer);
        if (_activeTouches.isEmpty) _hadMultiTouch = false;
      }
      if (wasTap) {
        // Bug report ("Select Other"): remembers what this tap toggled (if
        // anything) so a click-then-hold that grows out of it can undo the
        // toggle instead - see [_lastTapToggledEntity]'s own doc comment.
        if (widget.tapDismissesOverlay) {
          widget.onClearSelection?.call();
          _lastTapToggledEntity = null;
        } else if (_tappedDot(event.localPosition, event.kind) case final dot?) {
          widget.onDotTap!(dot.id);
          _lastTapToggledEntity = null;
        } else {
          _lastTapToggledEntity = _commitSelection();
        }
        // Bug report ("Select Other"): records this tap's own release time
        // as a candidate "first click" for the *next* gesture's
        // click-then-hold check - see
        // [_isSecondClickOfSelectOtherGesture]'s own doc comment for why
        // this is timing-only, with no screen position recorded alongside
        // it.
        _lastTapUpTime = DateTime.now();
      } else {
        _lastTapUpTime = null;
        _lastTapToggledEntity = null;
      }
      _selectOtherFired = false;
      // C3: a two-finger pinch-zoom/pan (_applyPinchPan) can still move the
      // camera while selecting - resync the edge overlay's towards-camera
      // bias the same as the orbit-mode path below does.
      setState(_resyncCameraDependentOverlays);
      return;
    }
    if (widget.drawCursorMode) {
      // P16: same tap-vs-drag commit logic as the selectionMode branch
      // above, firing onDrawCursorCommit instead of onSelectionToggle.
      final wasTap = event is PointerUpEvent &&
          !_hadMultiTouch &&
          _drawCursorGestureTravel < _tapTravelThreshold;
      if (event.kind != PointerDeviceKind.mouse) {
        _activeTouches.remove(event.pointer);
        if (_activeTouches.isEmpty) _hadMultiTouch = false;
      }
      if (wasTap) _commitDrawCursor();
      setState(_resyncCameraDependentOverlays);
      return;
    }
    _handlePointerEnd(event);
    // C3: the orbit/pan/zoom gesture that just ended may have moved the
    // camera - resync the edge overlay's towards-camera bias (see
    // [_syncEdgesNode]) once per completed gesture, not on every
    // intermediate pointer-move delta.
    setState(_resyncCameraDependentOverlays);
  }

  void _onPointerHover(PointerHoverEvent event) {
    InputDebug.note('hover', event, navPointer: _mouseNavPointer);
    _lastPointerLocal = event.localPosition;
    _noteDeviceKind(event.kind);
    if (widget.spaceCursor != null) {
      _activeSpaceCursor?.mouseAt(event.localPosition.dx, event.localPosition.dy);
      return;
    }
    if (widget.selectionMode) {
      _handleSelectionPointerHover(event.localPosition);
      return;
    }
    if (widget.drawCursorMode) {
      _handleDrawCursorHover(event.localPosition);
      return;
    }
    // No orbit-mode hover handling exists.
  }

  void _noteDeviceKind(PointerDeviceKind kind) {
    if (_lastPointerKind == kind) return;
    setState(() {
      _lastPointerKind = kind;
      // F-2: a pivot a finger tap set must not keep steering a mouse orbit with no way to see why. (The marker is drawn from
      // [_touchPivot], so it goes with it; "Rotate about here" in the menu sets one again on purpose.)
      if (kind == PointerDeviceKind.mouse) _touchPivot = null;
    });
  }

  /// Desktop input D1: one move of a middle/right drag - see
  /// `mouse_navigation.dart` for the bindings. The modifiers are read live,
  /// so pressing Ctrl or Shift mid-drag switches to pan or zoom.
  void _applyMouseNavigation(PointerMoveEvent event) {
    _mouseNavTravel += event.delta.distance;
    final action = mouseNavActionForEvent(event);
    if (action == null) return;
    setState(() {
      _mouseNavAction = action;
      _stopFit(byHand: action == MouseNavAction.pan);
      switch (action) {
        case MouseNavAction.orbit:
          // Desktop input D5: the Controls setting scales a mouse orbit's speed.
          final delta = event.delta * ControlsPreferences.orbitSpeed;
          final pivot = _orbitPivot;
          if (pivot != null) {
            _camera.orbitAboutPointByScreenDelta(delta.dx, delta.dy, pivot);
          } else {
            if (!_turnsAboutSpace) _turnAboutSpace();
            _turnsAboutSpace = true;
            _camera.orbitByScreenDelta(delta.dx, delta.dy);
          }
        case MouseNavAction.pan:
          _noteViewMoving();
          // A mouse pan keeps the model under the cursor (device checks, 3 Dec).
          _camera.panByScreenDeltaUnderCursor(event.delta.dx, event.delta.dy, _viewportSize.height);
        case MouseNavAction.zoom:
          _zoomCameraToward(dragZoomFactor(event.delta.dy), _mouseNavAnchor ?? event.localPosition);
      }
    });
  }

  /// Ends a middle/right drag: no tap, no selection commit. The camera
  /// moved, so the camera-dependent overlays resync, and the hover under
  /// the cursor is recomputed where it now is. Desktop input D4: a right
  /// click that did not drag asks for a context menu ([_hitAt] finds what
  /// is under it).
  void _endMouseNavigation(PointerEvent event) {
    final isClick = event is PointerUpEvent && _mouseNavIsSecondary && _mouseNavTravel <= kTouchSlop;
    final isMiddleClick = event is PointerUpEvent && _mouseNavIsMiddle && _mouseNavTravel <= kTouchSlop;
    _mouseNavIsMiddle = false;
    _mouseNavPointer = null;
    _mouseNavAnchor = null;
    _orbitPivot = null;
    _mouseNavIsSecondary = false;
    setState(() {
      _mouseNavAction = null;
      _resyncCameraDependentOverlays();
    });
    if (event is! PointerUpEvent) return;
    if (isClick) {
      final labelId = widget.onConstraintOverlayContextMenu == null ? null : _constraintOverlayItemAtScreen(event.localPosition);
      if (labelId == null || !widget.onConstraintOverlayContextMenu!(labelId, event.position)) {
        widget.onContextMenuRequested?.call(_hitAt(event.localPosition), event.position);
      }
    }
    if (isMiddleClick) widget.onMouseMiddleClick?.call();
    _activeSpaceCursor?.mouseAt(event.localPosition.dx, event.localPosition.dy);
    if (widget.selectionMode) {
      _handleSelectionPointerHover(event.localPosition);
    } else if (widget.drawCursorMode) {
      _handleDrawCursorHover(event.localPosition);
    }
  }

  /// The system cursor over the viewport: what a view drag is doing, a hand
  /// while a gizmo handle is held, a crosshair for the draw cursor (which
  /// is no longer painted for a mouse - see [_lastPointerKind]), else the
  /// arrow.
  MouseCursor get _viewportMouseCursor {
    final navAction = _mouseNavAction;
    if (navAction != null) return mouseNavCursor(navAction);
    if (_sectionDragHandle != null || _componentGizmoDragHandle != null || _planeResize != null) return SystemMouseCursors.grabbing;
    if (_activeSpaceCursor != null || widget.drawCursorMode && !widget.suppressDrawCursor) return SystemMouseCursors.precise;
    if (_dotUnderCursor != null && widget.onDotTap != null) return SystemMouseCursors.click;
    return SystemMouseCursors.basic;
  }

  /// Desktop input D4: what the selection hit-test finds under
  /// [screenPosition] - the same candidates, filter and priorities hover
  /// uses ([_recomputeHover]) - without disturbing the hover state.
  HoverHit? _hitAt(Offset screenPosition) {
    final savedCursor = _cursorPosition;
    final savedHit = _hoverHit;
    final savedInHand = _inHandOriginPath;
    final savedStale = _hoverStale;
    _cursorPosition = screenPosition;
    _recomputeHover();
    final hit = _hoverHit;
    _cursorPosition = savedCursor;
    _hoverHit = savedHit;
    _inHandOriginPath = savedInHand;
    _hoverStale = savedStale;
    return hit;
  }

  /// Desktop input D2: the world point under [screenPosition] for a middle
  /// drag to orbit about - the nearest body (an open tool's preview
  /// bodies too), component or component edge/vertex hit, whatever the selection filter (navigation isn't
  /// selection), or null over empty space. Reference planes are skipped:
  /// they're large and mostly empty, so pivoting on one would feel random.
  /// While sketching ([PartViewport.sketchPlaneBasis] set), the sketch plane
  /// under the cursor is the pivot when nothing else is hit, so a middle
  /// drag over the sketch turns about the point under the mouse too.
  vm.Vector3? _orbitPivotAt(Offset screenPosition) => _orbitPivotHitAt(screenPosition)?.point;

  /// [_orbitPivotAt] with the distance along the picking ray the point was found at, so a tap can compare it with a
  /// plane hit ([resolveOrbitTap]).
  PivotHit? _orbitPivotHitAt(Offset screenPosition) {
    final camera = _camera.cameraFor(_viewportSize);
    final ray = camera.screenPointToRay(screenPosition, _viewportSize);
    final targets = orbitTargets(bodies: widget.bodies, bodiesHidden: widget.bodiesHidden, previews: widget.previewExtraBodies);
    final meshHit = targets.isEmpty
        ? null
        : hitTestBodies(
            ray: _toLocalRay(ray),
            viewportSize: _viewportSize,
            bodies: targets,
            facesOccludeOtherHits: widget.renderMode.showsFilledFaces,
            orthographicHalfHeight: _orthographicHalfHeightOf(camera),
            fovRadiansY: _perspectiveFovOf(camera),
          );
    final hits = [meshHit, _hoverHitTestComponents(ray), _hoverHitTestComponentEntities(ray, camera)].whereType<HoverHit>();
    if (hits.isEmpty) {
      final basis = widget.sketchPlaneBasis;
      if (basis == null) return null;
      final localRay = _toLocalRay(ray);
      final planeHit = hitTestSketchPlane(vm.Ray.originDirection(localRay.origin, localRay.direction.normalized()), basis);
      return planeHit == null ? null : (point: pointAtRayDistance(ray, planeHit.$2), distance: planeHit.$2, bodyId: null);
    }
    // The local and world rays trace the same line at the same speed (see
    // [_toLocalRay]), so every hit's rayT is read along the world ray. rayT
    // is a distance, so not `ray.at` - see [pointAtRayDistance].
    final pivot = nearestPivotHit(ray, hits.map((h) => h.rayT));
    return pivot == null || meshHit == null || meshHit.rayT != pivot.distance
        ? pivot
        : (point: pivot.point, distance: pivot.distance, bodyId: meshHit.entity.bodyId);
  }

  /// Item 2: "Drag moves cursor relatively (sensitivity-scaled, not 1:1);
  /// lifting/re-touching doesn't jump cursor" - reusing Flutter's own
  /// per-event [delta] (rather than tracking a touch-start position the way
  /// the orbit handlers do) means a finger lifting and a different finger
  /// touching back down never causes a jump, since neither event carries a
  /// delta of its own.
  void _handleSelectionPointerMove(Offset delta) {
    // Bug fix ("cursor hits the edge of the screen... can no longer move
    // the entity that is grabbed"): unclamped - see [_cursorPosition]'s
    // own doc comment for why.
    _moveSelectionCursor((_cursorPosition ?? _viewportCenter()) + delta * _cursorDragSensitivity);
  }

  /// Puts the selection cursor at [position]. The crosshair follows at once; what is under it is found once per frame, however many
  /// pointer events arrive in between (a touch screen reports several), or sooner if something needs it ([_refreshHover]).
  void _moveSelectionCursor(Offset position) {
    final firstPosition = _cursorPosition == null;
    _cursorPosition = position;
    final dot = dotAt(_placedDots, position, kDotPointerReach)?.id;
    if (dot != _dotUnderCursor) setState(() => _dotUnderCursor = dot);
    _cursorMoves.value++;
    _hoverStale = true;
    if (firstPosition) setState(() {}); // the crosshair is not in the tree yet
    if (_hoverRefreshScheduled || (_hoverPauseTimer?.isActive ?? false)) return;
    if (_hoverPause > Duration.zero) {
      _hoverPauseTimer = Timer(_hoverPause, _refreshHover);
      return;
    }
    _hoverRefreshScheduled = true;
    SchedulerBinding.instance.scheduleFrameCallback((_) {
      _hoverRefreshScheduled = false;
      if (mounted) _refreshHover();
    });
  }

  /// [PartViewport.dots] as they were drawn last.
  List<PlacedDot> _placedDots = const [];
  String? _dotUnderCursor;

  /// The dot a tap at [at] is on: under the finger, or under the crosshair.
  ViewportDot? _tappedDot(Offset at, PointerDeviceKind kind) {
    if (widget.onDotTap == null) return null;
    final cursor = _cursorPosition;
    return dotAt(_placedDots, at, kind == PointerDeviceKind.mouse ? kDotPointerReach : kDotFingerReach) ??
        (cursor == null ? null : dotAt(_placedDots, cursor, kDotPointerReach));
  }

  vm.Quaternion? _turnedTold;

  void _tellTurned() {
    final told = widget.onTurned;
    if (told == null) return;
    final now = _camera.orientation, before = _turnedTold;
    if (before != null && (now - before).length < 1e-6) return;
    _turnedTold = now.clone();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.onTurned?.call(viewCubeBasis());
    });
  }

  /// Brings [_hoverHit] up to date with the selection cursor. The highlight is rebuilt, and the scene drawn again, only when something else
  /// is under it or it may have been made from old geometry ([_hoverNodeStale]).
  void _refreshHover() {
    if (!_hoverStale || !widget.selectionMode) return;
    final entity = _hoverHit?.entity;
    final inHand = _inHandOriginPath;
    final watch = Stopwatch()..start();
    _recomputeHover();
    if (_hoverNodeStale || _hoverHit?.entity != entity || _inHandOriginPath != inHand) setState(_syncHoverNode);
    _hoverPause = watch.elapsed > _slowHover ? watch.elapsed * 3 : Duration.zero;
  }

  /// Item 2: "Desktop mouse move drives cursor" - absolute, not delta-based,
  /// since a real mouse's position is meaningful on its own.
  void _handleSelectionPointerHover(Offset localPosition) {
    // Bug fix: unclamped, same reason as [_handleSelectionPointerMove] -
    // a captured mouse-drag can report [localPosition] past the viewport
    // edge exactly like an accumulating touch delta can.
    _moveSelectionCursor(localPosition);
  }

  Offset _clampToViewport(Offset position) {
    if (_viewportSize.isEmpty) return position;
    return Offset(
      position.dx.clamp(0.0, _viewportSize.width),
      position.dy.clamp(0.0, _viewportSize.height),
    );
  }

  /// Item 3's hover hit-test, run from [_cursorPosition] - null result
  /// clears any prior hover (cursor moved over empty background).
  ///
  /// C5: also competes a reference-plane/created-Plane hit (see
  /// [_hoverHitTestPlanes]) against the mesh/sketch hit, by [HoverHit.rayT] -
  /// planes are now selectable in Selection mode via this same cursor/hover/
  /// commit pipeline (never via [onPlaneTap]/[onCreatePlaneTap], which - see
  /// [_onPointerEnd] - are only ever reached in Orbit mode).
  void _recomputeHover() {
    _hoverStale = false;
    final cursor = _cursorPosition;
    // A tap on a dot is for the dot: what is under it stays dark.
    if (cursor == null || dotAt(_placedDots, cursor, kDotPointerReach) != null) {
      _hoverHit = null;
      return;
    }
    final camera = _camera.cameraFor(_viewportSize);
    final ray = camera.screenPointToRay(cursor, _viewportSize);
    final localRay = _toLocalRay(ray);
    // Prompt C1: previously gated on `widget.bodies.isEmpty` alone, which
    // skipped hit-testing entirely for a Part with no Bodies yet (e.g. a
    // bare Sketch with no Extrude) - now also runs whenever there's Sketch
    // geometry to test, since that's real pickable content on its own.
    var meshHit = (widget.bodies.isEmpty && widget.sketchGeometries.isEmpty)
        ? null
        : hitTestBodies(
            ray: localRay,
            viewportSize: _viewportSize,
            bodies: widget.bodies,
            sketchGeometries: widget.sketchGeometries,
            patternMirrorGhostSegments: widget.patternMirrorGhostSegments,
            patternMirrorSketchFeatureId: widget.patternMirrorSketchFeatureId,
            filter: widget.selectionFilter,
            facesOccludeOtherHits: widget.renderMode.showsFilledFaces && !widget.bodiesHidden,
            sketchLineMidpoints: widget.sketchMidpointPicking,
            activeSketchFeatureId: widget.activeSketchFeatureId,
            occludeOtherSketches: widget.preferEntityPickIncludesOtherSketches,
            orthographicHalfHeight: _orthographicHalfHeightOf(camera),
            fovRadiansY: _perspectiveFovOf(camera),
          );
    final open = widget.sketchGeometries[widget.activeSketchFeatureId];
    if (widget.preferEntityPickIncludesOtherSketches && meshHit != null && open != null) {
      final own = hitTestBodies(
        ray: localRay,
        viewportSize: _viewportSize,
        bodies: const [],
        sketchGeometries: {widget.activeSketchFeatureId: open},
        patternMirrorGhostSegments: widget.patternMirrorGhostSegments,
        patternMirrorSketchFeatureId: widget.patternMirrorSketchFeatureId,
        filter: widget.selectionFilter,
        sketchLineMidpoints: widget.sketchMidpointPicking,
        activeSketchFeatureId: widget.activeSketchFeatureId,
        orthographicHalfHeight: _orthographicHalfHeightOf(camera),
        fovRadiansY: _perspectiveFovOf(camera),
      );
      // Where a tap asks first whether this sketch has something near (the draw cursor, [PartViewport.preferEntityPick]), so does the highlight.
      final tapTakesOwnFirst = widget.preferEntityPick && !widget.selectionMode;
      meshHit = preferOpenSketch(
        meshHit,
        own,
        widget.activeSketchFeatureId,
        slackPixels: tapTakesOwnFirst ? double.infinity : kOpenSketchPreferencePixels,
      );
    }
    // Assembly support Phase 4: a third candidate, competed by [HoverHit.
    // rayT] the exact same way [meshHit]/[planeHit] already compete against
    // each other just below - see [_hoverHitTestComponents]'s own doc
    // comment for why this is gated on [SelectionFilterState.component] and
    // what "selectable" means here.
    final componentHit = _hoverHitTestComponents(ray);
    // Phase 6a (`docs/assembly-scope.md` §3): a fourth candidate - a face/
    // edge/vertex hit *on* placed Occurrence-instance geometry, tagged with
    // which Occurrence it came from. [hitTestComponentInstanceEntities]
    // itself has existed since Phase 6a landed, but stayed genuinely unused
    // until now - no picking mode needed sub-entity granularity on
    // assembly-instance geometry before Mate authoring's own UI
    // ([PartScreen._mateActive]) existed to need it. Competes by [HoverHit.
    // rayT] against every other candidate here exactly like [componentHit]
    // already does against [meshHit]/[planeHit] - simultaneously pickable,
    // no filter conflict, since [meshHit] only ever sees [widget.bodies]
    // (the root Part's own geometry) while this only ever sees placed
    // instances.
    var componentEntityHit = _hoverHitTestComponentEntities(ray, camera);
    final planeHit = _hoverHitTestPlanes(ray, localRay, overModel: meshHit != null || componentHit != null || componentEntityHit != null);
    // Item 5 (2026-10-14 bug report): the root Part's own drawn geometry also
    // occludes. [hitTestComponentInstanceEntities] only sees placed
    // instances, so a vertex/edge on one of them that lies behind the root
    // Part's nearest hit along the same ray is dropped here, by the same
    // epsilon rule [hitTestBodies] uses for its own vertex/edge-vs-face case.
    if (meshHit != null &&
        componentEntityHit != null &&
        widget.renderMode.showsFilledFaces &&
        !widget.bodiesHidden &&
        (componentEntityHit.entity.kind == SelectionEntityKind.vertex ||
            componentEntityHit.entity.kind == SelectionEntityKind.edge) &&
        componentEntityHit.rayT > meshHit.rayT + kFaceOcclusionEpsilon) {
      componentEntityHit = null;
    }
    // Origin O3a: the Origin point and axes, picked in screen space over everything (they are drawn over the scene). A body vertex or
    // edge lying on them wins ([originPickLosesTie]).
    final originHit = _hoverHitTestOrigin(cursor, ray, camera);
    // Origin O4: the Origin of the component in hand (while a mate picker is open), drawn and picked as the open part's is.
    final inHandHit = _hoverHitTestInHandOrigin(cursor, ray, camera, componentEntityHit ?? componentHit);
    final candidates =
        [meshHit, planeHit, componentHit, componentEntityHit, originHit, inHandHit].whereType<HoverHit>().toList();
    if (candidates.isEmpty) {
      _hoverHit = null;
      return;
    }
    // Bug fix (bug report: "cursor select isn't working as desired in
    // assembly mode... should still select edges and faces with same
    // prioritisation as in part mode"; follow-up: "the cursor can now select
    // edges, but not faces"): [hitTestBodies]/[hitTestMeshEntities] always
    // check vertex, then edge, strictly *before* face/body - vertex/edge win
    // unconditionally, never merely by whichever candidate's rayT happens to
    // be smaller. A plain rayT-only reduce loses that guarantee the moment a
    // fine-grained candidate ties - which it always does against
    // [componentHit], since a vertex/edge/face all lie exactly on (or, for
    // an edge/vertex, within a screen-space tolerance of) the same triangle
    // [componentHit] itself ray-tests, at the same ray-intersection point:
    // [componentHit] sat earlier in the candidates list, so `a.rayT <=
    // b.rayT`'s tie-break silently favoured it every time, meaning a tap
    // *anywhere* on a placed instance always fell back to selecting the
    // whole component - first only vertex/edge escaped this (the initial
    // fix), then this follow-up found face still didn't. [component] is
    // therefore its own, strictly lowest tier - vertex/edge/face/body/plane
    // all still compete fairly by rayT *among themselves* exactly as
    // before (e.g. a real Body face vs. a reference plane), but every one
    // of them now outranks a same-point whole-component hit unconditionally,
    // matching Part mode's own "there is no whole-component competing kind
    // at all" reality. [_hoverHitTestComponents] (`componentHit`) is only
    // ever the *sole* candidate once vertex/edge/face are all turned off in
    // some exclusive picking mode (Make Focus/Move-Rotate/Mate/Pattern) -
    // this tiering never affects that case, since nothing else is left to
    // outrank it there.
    _hoverHit = candidates.reduce((a, b) {
      final tierA = _hoverHitTier(a);
      final tierB = _hoverHitTier(b);
      if (tierA != tierB) return tierA < tierB ? a : b;
      bool isOrigin(HoverHit h) => identical(h, originHit) || identical(h, inHandHit);
      final originA = isOrigin(a);
      // Two Origins drawn over each other: the nearer on screen.
      if (originA && isOrigin(b)) return (a.pixelDistance ?? 0) <= (b.pixelDistance ?? 0) ? a : b;
      if (originA || isOrigin(b)) {
        final (origin, scene) = originA ? (a, b) : (b, a);
        final scenePoint = pointAtRayDistance(ray, scene.rayT);
        final perPixel = worldLengthPerPixelAt(camera, _viewportSize, scenePoint);
        final originTransform = identical(origin, inHandHit) ? _inHandOrigin?.transform : widget.focusWorldTransformMatrix;
        final losesTie = originPickLosesTie(
          originRayT: origin.rayT,
          sceneRayT: scene.rayT,
          sceneDistanceToItem: originItemDistanceTo(scenePoint, origin.entity, transform: originTransform),
          pickToleranceWorld: perPixel == null ? 0 : perPixel * kOriginAxisPickDistancePx,
        );
        return losesTie ? scene : origin;
      }
      return a.rayT <= b.rayT ? a : b;
    });
  }

  /// [_recomputeHover]'s own kind-based tie-break - vertex (0) and edge (1)
  /// unconditionally outrank every coarser kind, mirroring
  /// [hitTestBodies]/[hitTestMeshEntities]'s own "vertex, then edge, checked
  /// before face/body" order; [component] (3) is its own strictly-lowest
  /// tier, below even face/body/plane (2, which still compete fairly by
  /// rayT among themselves, unaffected) - see this method's own call site
  /// for why.
  static int _hoverHitTier(HoverHit hit) => switch (hit.entity.kind) {
        SelectionEntityKind.vertex => 0,
        // Origin O3a: the Origin point ranks with a vertex, an Origin axis with an edge.
        SelectionEntityKind.originPoint => 0,
        SelectionEntityKind.edge => 1,
        SelectionEntityKind.originAxis => 1,
        // A curve-feature hit is produced via hitTestBodies'/hitTestAllCandidates'
        // own `bestEdge` slot (see their shared `body.isCurve` branch), so it
        // shares edge's own tier rather than falling into the coarser wildcard.
        SelectionEntityKind.curveFeature => 1,
        SelectionEntityKind.component => 3,
        _ => 2,
      };

  /// [_hoverHitTestComponents]/[_hoverHitTestComponentEntities]'s shared
  /// "selectability" computation - the Phase 4 opacity/selectability split
  /// (an instance outside the currently-focused subtree is excluded
  /// entirely, not merely deprioritized - see [hitTestComponentInstances]'s
  /// own doc comment), factored out once a second caller needed the
  /// identical set (Phase 6a) rather than duplicated a second time.
  Set<String> _selectableOccurrencePaths() {
    if (widget.assemblyContextOnly) return const {};
    final focusedPath = widget.focusedOccurrencePath;
    return {
      for (final instance in widget.assemblyInstances)
        if (instance.occurrencePath.isNotEmpty &&
            !instance.hidden &&
            (focusedPath.isEmpty || isOccurrencePathWithinFocus(instance.occurrencePath, focusedPath)) &&
            // Assembly support Phase 20 Stage 2: the exact focused instance
            // itself is excluded - its own rendering is already suppressed
            // in [_syncAssemblyInstanceNodes] (Stage 1, covered instead by
            // [_syncMeshNode]'s focus-transform-aware path), and its
            // geometry is now separately hit-testable as ordinary
            // vertex/edge/face/body content via [_toLocalRay] - leaving it
            // "selectable" here too would offer a stale, invisible
            // whole-component hit target competing with that real one. A
            // *nested* child instance one level deeper is unaffected - it's
            // still a genuine, still-rendered sub-component of whatever's
            // focused.
            !pathEquals(instance.occurrencePath, focusedPath))
          instance.occurrencePath.join('/'),
    };
  }

  /// The bounds of the placed instances, as the camera framing ([forFraming]) or the zoom range reads them - public for tests.
  @visibleForTesting
  MeshBounds? debugAssemblyInstanceBounds({bool forFraming = false}) => _assemblyInstanceBounds(forFraming: forFraming);

  /// The occurrence paths a pick or hover can land on right now - public for tests.
  @visibleForTesting
  Set<String> get debugSelectableOccurrencePaths => _selectableOccurrencePaths();

  /// Assembly support Phase 4 (`docs/assembly-scope.md` §3): [hitTestComponentInstances]
  /// wrapped as [_recomputeHover]'s own third hit-test candidate, mirroring
  /// [_hoverHitTestPlanes]'s identical role for reference/created planes.
  /// Gated on [SelectionFilterState.component] the same way
  /// [_hoverHitTestPlanes] gates on `.plane` - a picking mode that turns
  /// every other kind off (e.g. Fillet's edge/face-only filter) also turns
  /// this off, exactly like every sibling kind already does.
  ///
  /// The "selectability" half of Phase 4's opacity/selectability split: an
  /// instance outside the currently-focused subtree is excluded from
  /// [selectableOccurrencePaths] entirely (see [hitTestComponentInstances]'s
  /// own doc comment) - while [widget.focusedOccurrencePath] is empty
  /// (ordinary top-level browsing, nothing focused yet) every instance is
  /// selectable; once it's non-empty, only the focused Occurrence's own
  /// instance and anything nested inside it stay selectable
  /// ([isOccurrencePathWithinFocus]), mirroring [assemblyInstanceOpacity]'s
  /// identical rule for rendering. Fixed (§5 appendix item 4): was an exact
  /// `instance.partId == focusedPartId` match, which excluded a genuinely
  /// nested instance the same as a peer/parent.
  HoverHit? _hoverHitTestComponents(vm.Ray ray) {
    if (!widget.selectionFilter.component || widget.assemblyInstances.isEmpty) return null;
    final selectablePaths = _selectableOccurrencePaths();
    if (selectablePaths.isEmpty) return null;
    return hitTestComponentInstances(
      ray: ray,
      instances: widget.assemblyInstances,
      geometry: widget.assemblyGeometry,
      selectableOccurrencePaths: selectablePaths,
    );
  }

  /// Phase 6a (`docs/assembly-scope.md` §3): [hitTestComponentInstanceEntities]
  /// wrapped as [_recomputeHover]'s own fourth hit-test candidate - the
  /// fine-grained sibling of [_hoverHitTestComponents], reporting a
  /// vertex/edge/face hit (never `component`) on placed Occurrence-instance
  /// geometry instead of the whole instance. Gated on `filter.vertex`/
  /// `.edge`/`.face` internally (the same fields already gate [meshHit]'s
  /// own root-Part hit-test) rather than [SelectionFilterState.component] -
  /// a picking mode wanting fine-grained Occurrence geometry (Mate
  /// authoring) turns `component` *off* (so [_hoverHitTestComponents]'s own
  /// whole-instance candidate never competes for the same tap) while
  /// leaving `vertex`/`edge`/`face` on, exactly [PartScreen._mateSelectionFilter]'s
  /// own shape.
  HoverHit? _hoverHitTestComponentEntities(vm.Ray ray, Camera camera) {
    if (widget.assemblyInstances.isEmpty) return null;
    if (!widget.selectionFilter.vertex && !widget.selectionFilter.edge && !widget.selectionFilter.face) {
      return null;
    }
    final selectablePaths = _selectableOccurrencePaths();
    if (selectablePaths.isEmpty) return null;
    return hitTestComponentInstanceEntities(
      ray: ray,
      viewportSize: _viewportSize,
      instances: widget.assemblyInstances,
      geometry: widget.assemblyGeometry,
      selectableOccurrencePaths: selectablePaths,
      filter: widget.selectionFilter,
      orthographicHalfHeight: _orthographicHalfHeightOf(camera),
      fovRadiansY: _perspectiveFovOf(camera),
      facesOccludeOtherHits: widget.renderMode.showsFilledFaces && !widget.bodiesHidden,
    );
  }

  /// C5: hit-tests reference planes then created planes (same precedence
  /// [_handleTap] already used for the pre-C5 Orbit-mode-only tap path -
  /// see [hitTestCreatePlanes]'s own doc comment for why reference planes
  /// keep first claim), wrapped as a [HoverHit] so [_recomputeHover] can
  /// depth-compare it against a mesh/sketch hit along the same ray.
  ///
  /// On-device feedback: gated on [SelectionFilterState.plane] - C5 shipped
  /// this hit-test with no filter check at all, so a picking mode that
  /// turns every other kind off (e.g. Fillet's edge/face-only filter) still
  /// left planes selectable regardless, since there was nothing here to
  /// turn off in the first place.
  /// Assembly support Phase 20 Stage 2: takes both rays now, not one -
  /// [hitTestReferencePlanes] needs [worldRay] (the three fixed planes are
  /// never Part-owned, unaffected by focus), [hitTestCreatePlanes] needs
  /// [localRay] (Create-Plane geometry is the focused Part's own local
  /// data - see [_toLocalRay]'s own doc comment for the full reasoning).
  /// Both parameters are the exact same ray for every non-assembly/
  /// root-focused caller, so this is a no-op widening there.
  /// Origin O3a: whether the Origin point and axes take part at all - not in the sketcher (its own origin is a sketch point) nor while
  /// a draw cursor is in use.
  bool get _originPickable => widget.sketchPlaneBasis == null && !widget.drawCursorMode;

  /// Origin O3a: the Origin point or axis under [cursor] ([hitTestOriginItems]), gated on the selection filter's
  /// [SelectionFilterState.originPoint] / [SelectionFilterState.originAxis] and [PartViewport.hiddenOriginItems]. Its
  /// [HoverHit.rayT] is the item's depth along [ray] ([originItemRayDistance]).
  HoverHit? _hoverHitTestOrigin(Offset cursor, vm.Ray ray, Camera camera) {
    final filter = widget.selectionFilter;
    if (!_originPickable || (!filter.originPoint && !filter.originAxis)) return null;
    final geometry = originScreenGeometry(camera, _viewportSize, transform: widget.focusWorldTransformMatrix);
    if (geometry == null) return null;
    final hit = hitTestOriginItems(
      geometry,
      cursor,
      hidden: widget.hiddenOriginItems,
      pickPoint: filter.originPoint,
      pickAxes: filter.originAxis,
    );
    if (hit == null) return null;
    return HoverHit(
      entity: hit.entity,
      rayT: originItemRayDistance(ray, hit.entity, transform: widget.focusWorldTransformMatrix),
      pixelDistance: hit.pixelDistance,
    );
  }

  /// Origin O4: the occurrence path of the component in hand ([PartViewport.inHandOriginEnabled]): the last placed component the pointer
  /// was over. Null: none yet (the latest pick's component stands in, [_inHandOrigin]).
  String? _inHandOriginPath;

  /// Origin O4: the component in hand and its world placement, or null (no mate picker open, nothing in hand, or the component is not
  /// selectable now: [inHandOriginPath]).
  ({String path, vm.Matrix4 transform})? get _inHandOrigin {
    if (!widget.inHandOriginEnabled || !_originPickable) return null;
    final path = inHandOriginPath(held: _inHandOriginPath, selected: widget.selectedEntities, placeable: _selectableOccurrencePaths());
    if (path == null) return null;
    for (final instance in widget.assemblyInstances) {
      if (instance.occurrencePath.join('/') == path) return (path: path, transform: matrix4FromRigidTransform(instance.worldTransform));
    }
    return null;
  }

  /// Origin O4: the in-hand Origin's point or axis under [cursor] ([hitTestInHandOrigin]). Moves the component in hand first
  /// ([nextInHandOriginPath]): [overComponent] is the scene's hit on a placed component, if any.
  HoverHit? _hoverHitTestInHandOrigin(Offset cursor, vm.Ray ray, Camera camera, HoverHit? overComponent) {
    final filter = widget.selectionFilter;
    if (!widget.inHandOriginEnabled || !_originPickable || (!filter.originPoint && !filter.originAxis)) return null;
    final current = _inHandOrigin;
    final kept = current == null ? null : _inHandOriginHitAt(current, cursor, ray, camera);
    _inHandOriginPath = nextInHandOriginPath(
      held: current?.path ?? _inHandOriginPath,
      onHeldOrigin: kept != null,
      over: overComponent?.entity.occurrenceId ?? '',
    );
    if (kept != null) return kept;
    final next = _inHandOrigin;
    return next == null || next.path == current?.path ? null : _inHandOriginHitAt(next, cursor, ray, camera);
  }

  HoverHit? _inHandOriginHitAt(({String path, vm.Matrix4 transform}) inHand, Offset cursor, vm.Ray ray, Camera camera) {
    final filter = widget.selectionFilter;
    final geometry = originScreenGeometry(camera, _viewportSize, transform: inHand.transform);
    if (geometry == null) return null;
    final hit = hitTestInHandOrigin(geometry, cursor, inHand.path, pickPoint: filter.originPoint, pickAxes: filter.originAxis);
    if (hit == null) return null;
    return HoverHit(
      entity: hit.entity,
      rayT: originItemRayDistance(ray, hit.entity, transform: inHand.transform),
      pixelDistance: hit.pixelDistance,
    );
  }

  /// The default plane under [localRay]. They are as large on the screen at every zoom, so [overModel] only their border is picked: a tap
  /// inside means the model, unless a plane is what is asked for ([PartViewport.planesFirst]).
  ReferencePlaneHit? _referencePlaneHit(vm.Ray localRay, {required bool overModel}) => hitTestReferencePlanes(
        localRay,
        halfSize: _referencePlaneHalfSize,
        hidden: widget.hiddenReferencePlanes,
        border: overModel && !widget.planesFirst ? _referencePlaneHalfSize * kReferencePlaneBorderPx / referencePlaneHalfSizePx(_viewportSize) : null,
      );

  /// The made plane under [localRay]. One may cover a whole face, so [overModel] only its border is picked, as an Origin plane's.
  CreatePlaneHit? _createPlaneHit(vm.Ray localRay, {required bool overModel}) {
    if (!overModel || widget.planesFirst) return hitTestCreatePlanes(localRay, widget.createPlanes);
    final camera = _camera.cameraFor(_viewportSize);
    return hitTestCreatePlanes(localRay, widget.createPlanes, where: (plane, point) {
      final distance = planeBorderDistancePx(camera, _viewportSize, plane, point, focus: widget.focusWorldTransformMatrix);
      return distance != null && distance <= kReferencePlaneBorderPx;
    });
  }

  HoverHit? _hoverHitTestPlanes(vm.Ray worldRay, vm.Ray localRay, {required bool overModel}) {
    if (!widget.selectionFilter.plane) return null;
    // Origin O3a (code review): the default planes are the focused part's under Make Focus, so they are hit in its frame (the local
    // ray's rayT is the world one's).
    final referenceHit = _referencePlaneHit(localRay, overModel: overModel);
    if (referenceHit != null) {
      return HoverHit(
        entity: SelectionEntityRef(
          kind: SelectionEntityKind.referencePlane,
          referencePlaneKind: referenceHit.plane,
        ),
        rayT: referenceHit.rayT,
      );
    }
    // Origin O4 (code review): a picker that takes only the Origin planes (New Mate) leaves created Planes out.
    if (!widget.selectionFilter.createPlane) return null;
    final createHit = _createPlaneHit(localRay, overModel: overModel);
    if (createHit == null) return null;
    return HoverHit(
      entity: SelectionEntityRef(kind: SelectionEntityKind.createPlane, planeFeatureId: createHit.featureId),
      rayT: createHit.rayT,
    );
  }

  /// Fix 4 (Item 4): fired by a tap (as opposed to a cursor-drag - see
  /// [_onPointerEnd]) in selection mode. Commits the current hover (if any)
  /// as a toggle, or clears the whole selection set if the cursor is over
  /// empty space - [PartScreen] (which owns the actual selection set)
  /// decides add-vs-remove via [PartViewport.onSelectionToggle].
  ///
  /// P44e bug fix (on-device feedback: "I can't select a dimension,
  /// clicking the dimension does nothing" / "I can't select a constraint
  /// by clicking its glyph"): a plain Select-mode tap never checked
  /// [widget.constraintOverlayItems] at all - only [_commitDrawCursor]
  /// (Dimension mode / drag mode) did, gated on [widget.
  /// preferConstraintOverlayHitOnCommit], which is false in plain Select
  /// mode. Mirrors `sketch_canvas.dart`'s own `_dispatchTap`, which always
  /// checks `_constraintIdAt` first while `mode == SketchMode.select`,
  /// ahead of its ordinary entity hit-test - reuses [_cursorPosition] (now
  /// valid in this mode too, since [PartViewport.selectionMode] and
  /// [PartViewport.drawCursorMode] share the one field - see that field's
  /// own doc comment) the exact same way [_commitDrawCursor] already does.
  /// Returns the entity this call actually toggled via
  /// [PartViewport.onSelectionToggle], or `null` if it did something else
  /// instead (a constraint-overlay tap, or clearing selection because the
  /// cursor wasn't over anything) - [_onPointerEnd] records this for a
  /// plain tap (see [_lastTapToggledEntity]'s own doc comment) so a
  /// click-then-hold Select Other gesture that grows out of that same tap
  /// can undo it.
  /// The id of the [PartViewport.constraintOverlayItems] label at [screenPos], if any (the same test a click uses at the cursor).
  String? _constraintOverlayItemAtScreen(Offset screenPos) {
    final basis = widget.sketchPlaneBasis;
    if (basis == null) return null;
    return constraintOverlayItemAt(
      _camera.cameraFor(_viewportSize),
      _viewportSize,
      basis,
      widget.constraintOverlayItems,
      screenPos,
      focusTransform: widget.focusWorldTransformMatrix,
    );
  }

  SelectionEntityRef? _commitSelection() {
    _refreshHover();
    // Desktop input D2: a mouse click replaces (Ctrl+click toggles) - see
    // [PartViewport.onSelectClick].
    final click = selectClickFor(_lastPointerKind);
    widget.onSelectClick?.call(click);
    if (widget.onConstraintOverlayItemTap != null) {
      final basis = widget.sketchPlaneBasis;
      final cursor = _cursorPosition;
      final hitId = (basis != null && cursor != null)
          ? constraintOverlayItemAt(
              _camera.cameraFor(_viewportSize),
              _viewportSize,
              basis,
              widget.constraintOverlayItems,
              cursor,
              focusTransform: widget.focusWorldTransformMatrix,
            )
          : null;
      if (hitId != null &&
          widget.onConstraintOverlayItemTap!(hitId, _overlayItemPlanePoint(hitId), _planePointUnderCursor())) {
        return null;
      }
    }
    final hit = _hoverHit;
    if (hit == null) {
      // Desktop input D2: a Ctrl+click on empty space keeps the selection.
      if (click != SelectClick.toggle) widget.onClearSelection?.call();
      return null;
    }
    _reportPickPoint(hit);
    widget.onSelectionToggle?.call(hit.entity);
    return hit.entity;
  }

  /// M4: [PartViewport.onSelectionPickPoint] for [hit] when it is on an occurrence (see there).
  void _reportPickPoint(HoverHit hit) {
    final callback = widget.onSelectionPickPoint;
    final cursor = _cursorPosition;
    if (callback == null || cursor == null || hit.entity.occurrenceId.isEmpty) return;
    final ray = _camera.cameraFor(_viewportSize).screenPointToRay(cursor, _viewportSize);
    final direction = ray.direction.normalized();
    final world = pointAtRayDistance(ray, hit.rayT);
    callback(
      hit.entity,
      MatePickPoint(local: occurrenceLocalPoint(world, widget.assemblyInstances, hit.entity.occurrenceId), viewDirection: [direction.x, direction.y, direction.z]),
    );
  }

  // ---- P25: marquee-select (long-press-then-drag, selection mode only) ---

  /// A one-off probe mirroring [_recomputeHover]'s own hit-test, but at an
  /// arbitrary [screenPosition] rather than [_cursorPosition], and without
  /// mutating [_hoverHit] - used by [_maybeStartMarqueeLongPress] to decide
  /// whether a press landed on existing geometry (which should behave like
  /// an ordinary press-and-hold, never growing into a marquee) or genuinely
  /// empty space, mirroring `sketch_canvas.dart`'s own `hasEntityNear`
  /// check in `_maybeStartLongPress`.
  bool _hasEntityNearScreenPoint(Offset screenPosition) {
    final camera = _camera.cameraFor(_viewportSize);
    final ray = camera.screenPointToRay(screenPosition, _viewportSize);
    final localRay = _toLocalRay(ray);
    final meshHit = (widget.bodies.isEmpty && widget.sketchGeometries.isEmpty)
        ? null
        : hitTestBodies(
            ray: localRay,
            viewportSize: _viewportSize,
            bodies: widget.bodies,
            sketchGeometries: widget.sketchGeometries,
            patternMirrorGhostSegments: widget.patternMirrorGhostSegments,
            patternMirrorSketchFeatureId: widget.patternMirrorSketchFeatureId,
            filter: widget.selectionFilter,
            facesOccludeOtherHits: widget.renderMode.showsFilledFaces && !widget.bodiesHidden,
            sketchLineMidpoints: widget.sketchMidpointPicking,
            activeSketchFeatureId: widget.activeSketchFeatureId,
            orthographicHalfHeight: _orthographicHalfHeightOf(camera),
            fovRadiansY: _perspectiveFovOf(camera),
          );
    return meshHit != null ||
        _hoverHitTestPlanes(ray, localRay, overModel: false) != null ||
        _hoverHitTestOrigin(screenPosition, ray, camera) != null;
  }

  /// Starts the long-press timer when [downScreen] lands on genuinely empty
  /// space while in selection mode - mirrors `sketch_canvas.dart`'s own
  /// `_maybeStartLongPress` exactly (same duration, same "only from blank
  /// canvas" rule via [_hasEntityNearScreenPoint]).
  void _maybeStartMarqueeLongPress(Offset downScreen) {
    if (_hasEntityNearScreenPoint(downScreen)) return;
    _marqueeDownScreen = downScreen;
    _marqueeLongPressTimer?.cancel();
    _marqueeLongPressTimer = Timer(_marqueeLongPressDuration, () => _startMarquee(downScreen));
  }

  /// Fires once [_marqueeLongPressDuration] elapses without the pointer
  /// travelling far enough to cancel (see [_onPointerMove]'s own
  /// selectionMode branch) - switches the gesture state machine over to
  /// marquee-drag mode.
  void _startMarquee(Offset downScreen, {bool byMouse = false}) {
    _marqueeLongPressTimer = null;
    setState(() {
      _marqueeActive = true;
      _marqueeByMouse = byMouse;
      _marqueeDownScreen = downScreen;
      _marqueeCurrentScreen = downScreen;
    });
  }

  /// Cancels a pending (not yet fired) long-press timer - does not affect
  /// an already-active marquee, which only ends via [_endMarquee].
  void _cancelMarqueeLongPress() {
    _marqueeLongPressTimer?.cancel();
    _marqueeLongPressTimer = null;
    _marqueeDownScreen = null;
  }

  /// Ends the active marquee on pointer-up/-cancel - resolves both
  /// screen-space corners onto [PartViewport.sketchPlaneBasis] via
  /// [hitTestSketchPlane], builds their sketch-space axis-aligned bounding
  /// [Rect] (not a literal projection of the screen rectangle, which -
  /// unless the camera happens to be looking straight at the plane -
  /// wouldn't be a rectangle in sketch space at all; a bounding box around
  /// both resolved corners is a reasonable, honest approximation for an
  /// oblique view, consistent with this whole feature's "close enough, not
  /// pixel-perfect" spirit), then fires [PartViewport.onMarqueeSelect]. A
  /// long-press that never actually dragged (both corners resolve to the
  /// same point) still fires, with a zero-area Rect - matching
  /// `sketch_canvas.dart`'s own "selects nothing" outcome for that case
  /// (`SketchController.selectInRect`'s own "fully inside" rule excludes
  /// everything from a zero-area rect).
  void _endMarquee() {
    final anchor = _marqueeDownScreen;
    final current = _marqueeCurrentScreen;
    final byMouse = _marqueeByMouse;
    _marqueeByMouse = false;
    _marqueeActive = false;
    _marqueeDownScreen = null;
    _marqueeCurrentScreen = null;
    final basis = widget.sketchPlaneBasis;
    if (anchor != null && current != null && basis == null) {
      _finishBoxSelect(Rect.fromPoints(anchor, current), crossing: byMouse && current.dx < anchor.dx, additive: byMouse && mouseBoxSelectIsAdditive());
      return;
    }
    if (anchor == null || current == null || basis == null) return;
    final camera = _camera.cameraFor(_viewportSize);
    final anchorHit = hitTestSketchPlane(_toLocalRay(camera.screenPointToRay(anchor, _viewportSize)), basis);
    final currentHit = hitTestSketchPlane(_toLocalRay(camera.screenPointToRay(current, _viewportSize)), basis);
    if (anchorHit == null || currentHit == null) return;
    final (anchorX, anchorY) = worldPointToSketch(basis, anchorHit.$1);
    final (currentX, currentY) = worldPointToSketch(basis, currentHit.$1);
    // Desktop input D2: a mouse box's screen direction picks window or
    // crossing, and Ctrl adds.
    widget.onMarqueeSelect?.call(
      Rect.fromPoints(Offset(anchorX, anchorY), Offset(currentX, currentY)),
      crossing: byMouse && current.dx < anchor.dx,
      additive: byMouse && mouseBoxSelectIsAdditive(),
    );
  }

  /// The plane point under [screen] on the sketch plane, or null off it.
  vm.Vector3? _sketchPlanePointAt(Offset screen) {
    final basis = widget.sketchPlaneBasis;
    if (basis == null) return null;
    final camera = _camera.cameraFor(_viewportSize);
    return hitTestSketchPlane(_toLocalRay(camera.screenPointToRay(screen, _viewportSize)), basis)?.$1;
  }

  /// The sketch-plane point under the drawn label of overlay item [constraintId], or null when it is not drawn or is off the plane. A
  /// grab uses it to keep the label under the pointer.
  vm.Vector3? _overlayItemPlanePoint(String constraintId) {
    final basis = widget.sketchPlaneBasis;
    if (basis == null) return null;
    final item = widget.constraintOverlayItems.where((it) => it.constraintId == constraintId).lastOrNull;
    if (item == null) return null;
    final screen = constraintOverlayItemLabelCenter(
      _camera.cameraFor(_viewportSize),
      _viewportSize,
      basis,
      item,
      focusTransform: widget.focusWorldTransformMatrix,
    );
    return screen == null ? null : _sketchPlanePointAt(screen);
  }

  bool _beginMouseGrab(Offset down) {
    final basis = widget.sketchPlaneBasis;
    final point = _sketchPlanePointAt(down);
    if (basis == null || point == null) return false;
    // A dimension label under the press is picked up before any point or line behind it.
    final labelGrab = widget.onSketchLabelGrabStart;
    if (labelGrab != null) {
      final camera = _camera.cameraFor(_viewportSize);
      final labelId = constraintOverlayItemAt(
        camera,
        _viewportSize,
        basis,
        widget.constraintOverlayItems,
        down,
        focusTransform: widget.focusWorldTransformMatrix,
      );
      if (labelId != null) {
        final item = widget.constraintOverlayItems.lastWhere((it) => it.constraintId == labelId);
        final labelScreen = constraintOverlayItemLabelCenter(
          camera,
          _viewportSize,
          basis,
          item,
          focusTransform: widget.focusWorldTransformMatrix,
        );
        final labelPoint = labelScreen == null ? null : _sketchPlanePointAt(labelScreen);
        if (labelGrab(labelId, point, labelPoint)) return true;
      }
    }
    return widget.onSketchGrabStart?.call(point, _localPixelsPerSketchUnit(point, basis)) ?? false;
  }

  void _updateMouseGrab(Offset screen) {
    final point = _sketchPlanePointAt(screen);
    if (point != null) widget.onSketchGrabUpdate?.call(point);
  }

  /// Desktop input D7: works out what [rect] picks and hands it to
  /// [PartViewport.onBoxSelect]. A touch box has no direction, so it is a
  /// window.
  void _finishBoxSelect(Rect rect, {required bool crossing, required bool additive}) {
    final callback = widget.onBoxSelect;
    if (callback == null || rect.width < 2 || rect.height < 2) return;
    final entities = boxSelectEntities(rect, crossing: crossing);
    callback(entities, crossing: crossing, additive: additive);
  }

  /// The entities a box over [rect] picks right now - public for tests, where the
  /// viewport has no [size] of its own.
  @visibleForTesting
  List<SelectionEntityRef> boxSelectEntities(Rect rect, {required bool crossing, Size? size}) {
    final viewportSize = size ?? _viewportSize;
    final filter = widget.selectionFilter;
    final focusTransform = widget.focusWorldTransformMatrix;
    final shapes = <BoxSelectShape>[];
    if (!widget.bodiesHidden) {
      for (final body in widget.bodies) {
        if (body.hidden || body.isCurve) continue;
        shapes.add(BoxSelectShape(bodyId: body.bodyId, mesh: body.mesh, transform: focusTransform));
      }
    }
    final selectablePaths = _selectableOccurrencePaths();
    final pickComponents = filter.component && selectablePaths.isNotEmpty;
    final geometryByPart = {for (final g in widget.assemblyGeometry) g.partId: g};
    if (!widget.bodiesHidden) {
      for (final instance in widget.assemblyInstances) {
        if (instance.hidden || instance.occurrencePath.isEmpty) continue;
        final key = instance.occurrencePath.join('/');
        final transform = matrix4FromRigidTransform(instance.worldTransform);
        for (final body in geometryByPart[instance.partId]?.bodies ?? const <BodyMeshDto>[]) {
          if (body.hidden || body.isCurve) continue;
          shapes.add(
            BoxSelectShape(
              bodyId: body.bodyId,
              occurrenceId: key,
              mesh: body.mesh,
              transform: transform,
              pickable: widget.boxPicksPlacedBodies || (pickComponents && selectablePaths.contains(key) && !key.contains('#pattern:')),
            ),
          );
        }
      }
    }
    // Whole components when placed instances can be picked; otherwise the
    // finest kind the filter allows, edges first.
    final BoxSelectTarget target;
    if (pickComponents) {
      target = BoxSelectTarget.components;
    } else if (filter.edge) {
      target = BoxSelectTarget.edges;
    } else if (filter.face) {
      target = BoxSelectTarget.faces;
    } else if (filter.vertex) {
      target = BoxSelectTarget.vertices;
    } else if (filter.body) {
      target = BoxSelectTarget.bodies;
    } else {
      return const [];
    }
    final picked = boxSelect(
      camera: _camera.cameraFor(viewportSize),
      viewportSize: viewportSize,
      shapes: shapes,
      rect: rect,
      crossing: crossing,
      target: target,
      occlude: widget.renderMode.showsFilledFaces && !widget.bodiesHidden,
    );
    // The Part's own Bodies are not pickable as components while the
    // components are what is being picked.
    return pickComponents || widget.boxPicksPlacedBodies ? picked : [for (final e in picked) if (e.occurrenceId.isEmpty) e];
  }

  // ---- Bug report: "Select Other" (click, then click-and-hold) -----------

  /// True when a fresh pointer-down qualifies as the second click of a
  /// click-then-click-and-hold gesture - soon enough after the most recent
  /// qualifying tap's release (see [_lastTapUpTime], set in
  /// [_onPointerEnd]).
  ///
  /// On-device feedback ("double tap+hold seems to trigger single
  /// tap+hold which starts a selection box"): originally also required the
  /// new pointer-down to land within a small screen-space radius of the
  /// first tap's own release position - wrong test. In this widget's touch
  /// model, [_cursorPosition] (the actual selection target - see
  /// [_handleSelectionPointerMove]'s "drag moves cursor relatively" doc
  /// comment) is *not* the same point a finger physically taps: a touch
  /// tap only ever *commits whatever the cursor is already over*, dragged
  /// there by earlier gestures - two taps of the same click-then-hold
  /// gesture can land at very different screen positions while the cursor
  /// itself never moves at all. Position is simply the wrong signal here;
  /// timing alone (this method) plus "is the cursor actually over
  /// something" (checked separately at the call site via [_hoverHit], not
  /// a fresh hit-test at the tap's own position) is what actually matches
  /// user intent on both touch and mouse.
  bool _isSecondClickOfSelectOtherGesture() {
    final lastUpTime = _lastTapUpTime;
    if (lastUpTime == null) return false;
    return DateTime.now().difference(lastUpTime) <= _selectOtherDoubleClickWindow;
  }

  /// Starts the hold timer when the second click of the gesture lands while
  /// the cursor is already over existing geometry - mirrors
  /// [_maybeStartMarqueeLongPress]'s own timer shape exactly, just keyed on
  /// "there IS something here" rather than marquee's "there's genuinely
  /// nothing here" (the two conditions are mutually exclusive, so the two
  /// timers can never both be pending for the same gesture).
  ///
  /// [downScreen] (the physical pointer-down position) is kept only to
  /// detect the pointer dragging away far enough to cancel the hold (see
  /// [_onPointerMove]'s own selectionMode branch) - never used as the
  /// candidate-collection point itself (see [_fireSelectOther]'s own doc
  /// comment).
  void _maybeStartSelectOtherHold(Offset downScreen) {
    _selectOtherDownScreen = downScreen;
    _selectOtherHoldTimer?.cancel();
    _selectOtherHoldTimer = Timer(_selectOtherHoldDuration, _fireSelectOther);
  }

  /// Cancels a pending (not yet fired) hold timer - mirrors
  /// [_cancelMarqueeLongPress].
  void _cancelSelectOtherHold() {
    _selectOtherHoldTimer?.cancel();
    _selectOtherHoldTimer = null;
    _selectOtherDownScreen = null;
  }

  /// Fires once [_selectOtherHoldDuration] elapses without the pointer
  /// travelling far enough to cancel (see [_onPointerMove]'s own
  /// selectionMode branch) - collects every candidate at the current
  /// [_cursorPosition] (the same point [_commitSelection] would otherwise
  /// commit a plain tap against - see [_isSecondClickOfSelectOtherGesture]'s
  /// own doc comment for why this is the right point and the physical
  /// pointer-down position is not) via [hitTestAllCandidates], and hands
  /// them to [PartViewport.onSelectOtherRequested], the same way
  /// [_startMarquee] switches its own gesture over once its timer fires.
  ///
  /// Bug report ("Select Other": the first tap of the sequence shouldn't
  /// commit a selection change): now that the gesture has genuinely
  /// resolved into Select Other, undoes whatever the first tap toggled
  /// (see [_lastTapToggledEntity]'s own doc comment) by toggling it a
  /// second time - a toggle is its own inverse, so this exactly restores
  /// the selection to how it stood before this whole gesture began. Only
  /// done once [candidates] is confirmed non-empty (a hold that finds
  /// nothing to disambiguate never opens the sheet at all - see the early
  /// return below - and the first tap's toggle should stand unchanged in
  /// that case).
  void _fireSelectOther() {
    _selectOtherHoldTimer = null;
    _selectOtherFired = true;
    final cursor = _cursorPosition;
    if (cursor == null) return;
    final candidates = _selectOtherCandidatesAt(cursor);
    if (candidates.isEmpty) return;
    final toUndo = _lastTapToggledEntity;
    _lastTapToggledEntity = null;
    final onRequested = widget.onSelectOtherRequested;
    if (onRequested == null) return;
    // The host undoes the first tap's toggle and opens the list in one update (F14).
    onRequested(candidates, cursor, undoToggle: toUndo);
  }

  /// Every selectable candidate under [screenPosition], nearest first - the
  /// list Select Other offers ([_fireSelectOther]).
  List<HoverHit> _selectOtherCandidatesAt(Offset screenPosition) {
    final camera = _camera.cameraFor(_viewportSize);
    final ray = camera.screenPointToRay(screenPosition, _viewportSize);
    final localRay = _toLocalRay(ray);
        return <HoverHit>[
      if (widget.bodies.isNotEmpty || widget.sketchGeometries.isNotEmpty)
        ...hitTestAllCandidates(
          ray: localRay,
          viewportSize: _viewportSize,
          bodies: widget.bodies,
          sketchGeometries: widget.sketchGeometries,
          filter: widget.selectionFilter,
          orthographicHalfHeight: _orthographicHalfHeightOf(camera),
          fovRadiansY: _perspectiveFovOf(camera),
          // Bug report ("Select Other ... still does not cover bodies in
          // the selection list") - see [hitTestAllCandidates]'s own doc
          // comment for this parameter.
          includeBodyCandidateWithFaces: true,
        ),
      // Bug report (assembly testing: "Select Other function does not work
      // in assembly mode ... double tap and hold does nothing") -
      // [hitTestAllCandidates] above only ever sees [widget.bodies] (the
      // root Part's own local geometry), so a pure assembly-container
      // document (no bodies of its own) always produced an empty list
      // regardless of how many placed Occurrences were actually under the
      // cursor. Mirrors [_hoverHitTestComponentEntities]'s own assembly
      // instance walk, offering placed-Occurrence faces/edges/vertices/
      // components as candidates too, gated the same way that hover
      // hit-test already is.
      if (widget.assemblyInstances.isNotEmpty)
        ...hitTestAllComponentInstanceCandidates(
          ray: ray,
          viewportSize: _viewportSize,
          instances: widget.assemblyInstances,
          geometry: widget.assemblyGeometry,
          selectableOccurrencePaths: _selectableOccurrencePaths(),
          filter: widget.selectionFilter,
          orthographicHalfHeight: _orthographicHalfHeightOf(camera),
          fovRadiansY: _perspectiveFovOf(camera),
          includeBodyCandidateWithFaces: true,
        ),
    ]..sort((a, b) => a.rayT.compareTo(b.rayT));
  }

  /// Desktop input D4: the geometry right-click menu's Select Other - the
  /// same candidate list and sheet as the click-then-hold gesture, for the
  /// point at global position [global]. Returns whether anything was found.
  bool selectOtherAtGlobal(Offset global) {
    final box = context.findRenderObject();
    if (box is! RenderBox || _viewportSize.isEmpty) return false;
    final local = box.globalToLocal(global);
    final candidates = _selectOtherCandidatesAt(local);
    if (candidates.isEmpty) return false;
    widget.onSelectOtherRequested?.call(candidates, local);
    return true;
  }

  /// Desktop input D4: whether Select Other would find more than one
  /// candidate at global position [global] (the menu's entry is enabled
  /// only then).
  bool hasSelectOtherCandidatesAt(Offset global) {
    final box = context.findRenderObject();
    if (box is! RenderBox || _viewportSize.isEmpty) return false;
    return _selectOtherCandidatesAt(box.globalToLocal(global)).length > 1;
  }

  // ---- P16: draw-cursor mode's own cursor/raycast/commit dispatch --------
  //
  // Mirrors the selection-mode block above exactly, retargeted from
  // entity-hover to a continuous [PartViewport.sketchPlaneBasis] raycast via
  // [hitTestSketchPlane] instead of [hitTestBodies].

  /// Mirrors [_handleSelectionPointerMove]. Notifies
  /// [PartViewport.onDrawCursorMoved] *after* [setState] (not from inside
  /// [_recomputeDrawCursor] itself - see that method's own doc comment for
  /// why), same as every other genuinely pointer-event-driven entry point
  /// into this State.
  void _handleDrawCursorMove(Offset delta) {
    final scaledDelta = delta * _cursorDragSensitivity;
    final current = _cursorPosition ?? _viewportCenter();
    setState(() {
      // Bug fix ("cursor hits the edge of the screen... can no longer move
      // the entity that is grabbed"): unclamped - see [_cursorPosition]'s
      // own doc comment for why.
      _cursorPosition = current + scaledDelta;
      _recomputeDrawCursor();
      // P46 bug fix (on-device feedback: "when i enter the dimension tool,
      // dynamic highlight stops working"): drawCursorMode never ran an
      // entity-level hover-hit-test at all (only the plane raycast above,
      // for placing/picking a point on the sketch plane itself) - reuses
      // [_recomputeHover]/[_syncHoverNode] exactly as selectionMode already
      // does (see [_handleSelectionPointerMove]), safe now that both modes
      // share the same [_cursorPosition] field.
      _recomputeHover();
      _syncHoverNode();
    });
    // A relationship glyph (V, H, parallel...) keeps a session-only pixel offset, so it is fed the raw screen delta. A dimension label
    // does not come here: it follows the cursor's plane point like a point or line does, and the controller turns that into its
    // placement ([SketchController.updateGrabbedPosition]) - the same routine for a mouse drag and a touch grab.
    if (widget.isDraggingConstraintLabel) {
      widget.onConstraintLabelDragDelta?.call(scaledDelta);
      return;
    }
    final resolved = _drawCursorWorldHit;
    if (resolved != null) {
      final basis = widget.sketchPlaneBasis;
      widget.onDrawCursorMoved?.call(resolved, basis == null ? null : _localPixelsPerSketchUnit(resolved, basis));
    }
  }

  /// Mirrors [_handleSelectionPointerHover] - see [_handleDrawCursorMove]'s
  /// own doc comment for why the callback fires here, not inside
  /// [_recomputeDrawCursor].
  void _handleDrawCursorHover(Offset localPosition) {
    setState(() {
      // Bug fix: unclamped, same reason as [_handleSelectionPointerHover].
      _cursorPosition = localPosition;
      _recomputeDrawCursor();
      // P46: see [_handleDrawCursorMove]'s own doc comment on this pair.
      _recomputeHover();
      _syncHoverNode();
    });
    final resolved = _drawCursorWorldHit;
    if (resolved != null) {
      final basis = widget.sketchPlaneBasis;
      widget.onDrawCursorMoved?.call(resolved, basis == null ? null : _localPixelsPerSketchUnit(resolved, basis));
    }
  }

  /// Mirrors [_recomputeHover], raycasting against
  /// [PartViewport.sketchPlaneBasis] via [hitTestSketchPlane] instead of
  /// [hitTestBodies]. Purely an internal state update (unlike an earlier
  /// version of this method) - it must never itself invoke
  /// [PartViewport.onDrawCursorMoved], because [didUpdateWidget]'s own
  /// `drawCursorMode` transition block (below) calls this synchronously
  /// during the framework's build/update phase; that callback ends up
  /// calling `SketchController.notifyListeners()` (via `sketch_screen.dart`'s
  /// `_handleDrawCursorMoved` -> `moveCursorToSketchPoint`), which the
  /// `AnimatedBuilder` wrapping this whole viewport listens to - triggering
  /// "setState() or markNeedsBuild() called during build" the moment
  /// drawCursorMode first turns on. Confirmed via a real on-device/test
  /// crash, not hypothetical - fixed by only ever firing the callback from
  /// the genuinely pointer-event-driven callers above, which run outside
  /// any build phase.
  void _recomputeDrawCursor() {
    final cursor = _cursorPosition;
    final basis = widget.sketchPlaneBasis;
    if (cursor == null || basis == null) {
      _drawCursorWorldHit = null;
      return;
    }
    final ray = _toLocalRay(_camera.cameraFor(_viewportSize).screenPointToRay(cursor, _viewportSize));
    final hit = hitTestSketchPlane(ray, basis);
    _drawCursorWorldHit = hit?.$1;
  }

  /// The point on the sketch plane under [_cursorPosition], or null when there is no cursor or the ray misses the plane.
  vm.Vector3? _planePointUnderCursor() {
    final cursor = _cursorPosition;
    final basis = widget.sketchPlaneBasis;
    if (cursor == null || basis == null) return null;
    final ray = _toLocalRay(_camera.cameraFor(_viewportSize).screenPointToRay(cursor, _viewportSize));
    return hitTestSketchPlane(ray, basis)?.$1;
  }

  /// Mirrors [_commitSelection] - fired by a genuine tap (see
  /// [_onPointerEnd]), commits the current [_drawCursorWorldHit] if the
  /// cursor is actually resolving to a point on the plane.
  void _commitDrawCursor() {
    widget.onSelectClick?.call(selectClickFor(_lastPointerKind));
    if (widget.preferConstraintOverlayHitOnCommit && widget.onConstraintOverlayItemTap != null) {
      final basis = widget.sketchPlaneBasis;
      final cursor = _cursorPosition;
      final hitId = (basis != null && cursor != null)
          ? constraintOverlayItemAt(
              _camera.cameraFor(_viewportSize),
              _viewportSize,
              basis,
              widget.constraintOverlayItems,
              cursor,
              focusTransform: widget.focusWorldTransformMatrix,
            )
          : null;
      final consumed = widget.onConstraintOverlayItemTap!(
        hitId,
        hitId == null ? null : _overlayItemPlanePoint(hitId),
        _drawCursorWorldHit,
      );
      if (consumed) return;
    }
    final hit = _drawCursorWorldHit;
    if (hit == null) return;
    // On-device feedback ("clicking an edge of a previously created body
    // should allow dimensions to be created from this edge... it doesn't
    // look like it's working"): [PartViewport.preferEntityPick]'s own
    // real-Body vertex/edge pick - mirrors [_handleTap]'s identical branch
    // exactly. Dimension mode's own `drawCursorMode` gate (added later, to
    // give it the same cursor-precision model Draw/Trim already had) meant
    // every tap in Orbit View started routing through *this* method
    // instead of [_handleTap] - which was never taught to also consult
    // [preferEntityPick]/[hasEntityNearSketchTap]/[hitTestBodies], silently
    // making [PartViewport.onSketchEntityTap] unreachable dead code for
    // Dimension (and, since this session, Convert Entities/Offset) mode
    // the moment `drawCursorMode` started covering them too.
    if (widget.preferEntityPick) {
      final basis = widget.sketchPlaneBasis;
      final cursor = _cursorPosition;
      if (basis != null && cursor != null) {
        final (localX, localY) = worldPointToSketch(basis, hit);
        final nearExisting = widget.hasEntityNearSketchTap?.call(localX, localY) ?? false;
        if (!nearExisting) {
          // Same filter as [_handleTap]'s own branch - see that branch's
          // own comment for why a face is excluded by default and how
          // [preferEntityPickIncludesFace] widens it.
          final camera = _camera.cameraFor(_viewportSize);
          final ray = _toLocalRay(camera.screenPointToRay(cursor, _viewportSize));
          final bodyHit = hitTestBodies(
            ray: ray,
            viewportSize: _viewportSize,
            bodies: widget.bodies,
            sketchGeometries: _otherSketchPickGeometries,
            filter: _preferEntityPickFilter,
            occludeOtherSketches: true,
            facesOccludeOtherHits: widget.renderMode.showsFilledFaces && !widget.bodiesHidden,
            orthographicHalfHeight: _orthographicHalfHeightOf(camera),
            fovRadiansY: _perspectiveFovOf(camera),
          );
          if (bodyHit != null) {
            widget.onSketchEntityTap?.call(bodyHit.entity);
            return;
          }
        }
      }
    }
    final commitBasis = widget.sketchPlaneBasis;
    widget.onDrawCursorCommit?.call(hit, commitBasis == null ? null : _localPixelsPerSketchUnit(hit, commitBasis));
  }

  /// Bug fix (on-device feedback: "the hit radius for selecting an entity
  /// should match the hit radius for dynamic highlight") - see
  /// [PartViewport.onDrawCursorCommit]'s own doc comment for the bug this
  /// closes. No single global screen-pixels-per-sketch-unit ratio exists in
  /// a perspective 3D view (it varies with camera distance/angle) -
  /// approximated locally by projecting a synthetic point 1 sketch-unit
  /// away from [worldPoint] (assumed to already lie on [basis]'s own
  /// sketch plane) and measuring the screen distance, the exact technique
  /// `sketch_constraint_overlay.dart`'s dimension painters already use
  /// (e.g. `_paintRadialDimension`). Returns null if either point fails to
  /// project (behind the camera, degenerate).
  /// Assembly-audit gap `[28]` (`docs/assembly-scope.md`): despite its
  /// original `worldPoint` parameter name, both call sites actually pass a
  /// *local*-frame hit point (the result of a [_toLocalRay]-corrected
  /// `hitTestSketchPlane` call, Phase 20 Stage 2's own convention) - this
  /// was the one place that Stage's own `_toLocalRay` wiring pass missed,
  /// left out of the ~10 other ray-construction sites it fixed. Composes
  /// [widget.focusWorldTransformMatrix] onto both projected points via
  /// [worldToScreenFocused], the same fix every other gap-`[28]` call site
  /// gets.
  double? _localPixelsPerSketchUnit(vm.Vector3 localPoint, SketchPlaneBasis basis) {
    final camera = _camera.cameraFor(_viewportSize);
    final focusTransform = widget.focusWorldTransformMatrix;
    final origin = worldToScreenFocused(camera, _viewportSize, focusTransform, localPoint);
    if (origin == null) return null;
    final (sketchX, sketchY) = worldPointToSketch(basis, localPoint);
    final stepLocal = sketchPointToWorld(basis, sketchX + 1.0, sketchY);
    final step = worldToScreenFocused(camera, _viewportSize, focusTransform, stepLocal);
    if (step == null) return null;
    return (step - origin).distance;
  }

  // ---- A3: recentre + auto-fit far clip ---------------------------------

  /// Called by the "Reset view" button: resets the camera and, if any
  /// geometry is loaded (root-Part Bodies unioned with placed
  /// assembly-instance geometry - see this method's own "wrong size" bug
  /// fix below), re-centers on it and auto-fits the far clip to
  /// `max(kDefaultFarClip, 4 * radius)`.
  ///
  /// Desktop input D3: [keepOrientation] is zoom to fit (F, a middle
  /// double-click): the same framing, looking the way the view already
  /// looks, as SOLIDWORKS does - only Reset view turns back to isometric.
  void _doRecentre({bool keepOrientation = false}) {
    _stopFit();
    // Never lower a far clip that is already in force (the View-menu override, or an earlier auto-fit): Reset view
    // may only raise it when the framed geometry needs more.
    final previousFarClip = widget.farClip ?? _camera.farClip;
    _touchPivot = null;
    final orientation = _camera.orientation.clone();
    _camera.reset();
    if (keepOrientation) _camera.orientation = orientation;
    // C3: "Reset view" moves the camera - resync the edge overlay's
    // towards-camera bias (see [_syncEdgesNode]) for the new position, and
    // the section triad/plane-quad's own constant-on-screen-size scaling
    // (see [_resyncCameraDependentOverlays]) the same way.
    if (_sectionGizmoNode != null || _sectionQuadNodes.isNotEmpty) _syncSectionNodes();
    // Bug fix ("Reset view doesn't account for the size of the assembly
    // parts... it tries to zoom to its own internal geometry extremities,
    // which often won't exist"): this used to hand-roll an AABB purely over
    // [widget.bodies]' own local vertices, falling back to
    // [_assemblyInstanceBounds] *only* when [widget.bodies] was entirely
    // empty - so any document that has local root-Part Bodies of its own
    // (even a small placeholder/reference one) alongside placed assembly
    // Occurrences ignored the assembly's real, usually much larger extent
    // altogether. Takes the same "whichever bound is actually bigger wins"
    // union [_syncZoomBounds] already uses for the near/far-clip radius
    // (see that method's own doc comment) - and, the part that method never
    // needed since it only ever adjusts zoom *limits*, re-centers on that
    // bound's own center too via [OrbitCamera.setTarget], rather than
    // leaving [OrbitCamera.reset] to fall back on `_defaultTarget` (itself
    // set the same bodies-only way, by [_syncMeshNode], whenever any local
    // Body exists at all).
    final bounds = _framingBounds();
    if (bounds == null || bounds.boundingSphereRadius <= 0) return;
    final radius = bounds.boundingSphereRadius;
    final center = bounds.center;
    _camera.setTarget(center);
    // Also when there is only a 3D sketch yet: the first body must not take the view off it.
    _hasFramedCamera = true;
    _lastAutoFramedTarget = center;
    _lastAutoFramedGeometry = _followedBounds()?.center;
    _camera.nearClip = kDefaultNearClip;
    // On-device feedback: "Reset view" alone left the camera at a fixed
    // distance tuned only for the reference planes' own size, too close to
    // show a body significantly larger than that - frame the real geometry
    // instead.
    _camera.frameRadius(radius, _viewportSize);
    // Bug fix ("Reset view does not take occurrences into account - severe clipping; overriding far clip fixes it but
    // Reset view puts it back"): the far plane was `max(kDefaultFarClip, 4 * radius)` whatever distance
    // `frameRadius` had just chosen. In a portrait viewport the camera sits `1.2 * radius / (tan(22.5 deg) * aspect)`
    // away - about 6x the radius on a phone - so with 4x the whole framed assembly landed BEYOND the far plane. The
    // far plane must reach the far side of the framed sphere from where the camera actually is.
    final neededFarClip = (_camera.distance + radius) * 1.25;
    final newFarClip = math.max(math.max(kDefaultFarClip, previousFarClip), neededFarClip);
    _camera.farClip = newFarClip;
    widget.onFarClipChanged?.call(newFarClip);
  }

  /// What Fit / Reset frames: the root's own bodies plus every placed instance; in Edit Alone only the target. While
  /// something is focused [PartViewport.bodies] is the focused Part's content in its own frame (it is drawn at
  /// [PartViewport.focusWorldTransformMatrix]), so its bounds are moved to where it is drawn before being combined.
  MeshBounds? _framingBounds() {
    final bodies = boundsOfBodies(widget.bodies);
    final focus = widget.focusWorldTransformMatrix;
    final sketches = boundsOfPoints([for (final id in widget.framedSketchIds) ..._sketchPointsInWorld(id)]);
    if (!widget.soloFocus) return _enclosingBounds(_enclosingBounds(bodies, _assemblyInstanceBounds(forFraming: true)), sketches);
    final placed = bodies == null || focus == null
        ? bodies
        : MeshBounds(center: focus.transformed3(bodies.center), boundingSphereRadius: bodies.boundingSphereRadius);
    return _enclosingBounds(_enclosingBounds(placed, _assemblyInstanceBounds(forFraming: true)), sketches);
  }

  /// The ends of the lines too: a line of a 3D sketch can begin at the origin, which is not one of its points.
  static Iterable<vm.Vector3> _pointsAndEnds(SketchGeometry3D sketch) =>
      sketch.points.followedBy(sketch.lineSegments.expand((l) => [l.$1, l.$2]));

  Iterable<vm.Vector3> _sketchPointsInWorld(String id) {
    final sketch = widget.sketchGeometries[id], focus = widget.focusWorldTransformMatrix;
    if (sketch == null) return const [];
    final points = _pointsAndEnds(sketch);
    return focus == null ? points : points.map((p) => focus.transformed3(p));
  }

  /// What Fit shows. A test has no GPU, and so no view to fit.
  @visibleForTesting
  MeshBounds? get debugFramingBounds => _framingBounds();

  /// Fits the view, not turned, unless all of the sketch [id] is in sight already.
  void showSketch(String id) {
    if (_viewportSize.isEmpty) return;
    final camera = _camera.cameraFor(_viewportSize), screen = Offset.zero & _viewportSize;
    for (final p in _sketchPointsInWorld(id)) {
      final at = worldToScreen(camera, _viewportSize, p);
      if (at == null || !screen.contains(at)) return zoomToFit();
    }
  }

  /// The smallest sphere enclosing both bounds - [_doRecentre] used to take whichever of the body/assembly spheres
  /// was bigger and ignore the other, so a root body and an offset assembly could not both end up in frame.
  MeshBounds? _enclosingBounds(MeshBounds? a, MeshBounds? b) {
    if (a == null || a.boundingSphereRadius <= 0) return b;
    if (b == null || b.boundingSphereRadius <= 0) return a;
    final offset = b.center - a.center;
    final gap = offset.length;
    if (gap + b.boundingSphereRadius <= a.boundingSphereRadius) return a;
    if (gap + a.boundingSphereRadius <= b.boundingSphereRadius) return b;
    final radius = (gap + a.boundingSphereRadius + b.boundingSphereRadius) / 2;
    return MeshBounds(center: a.center + offset * ((radius - a.boundingSphereRadius) / gap), boundingSphereRadius: radius);
  }

  /// Bug fix (bug report: "when orbiting a part, it sometimes orbits about
  /// the wrong point... it should orbit about the centre of the geometry in
  /// the model"): [_hasFramedCamera]'s own doc comment already documents
  /// *why* [OrbitCamera.target] only ever auto-moves once, on the very first
  /// frame - an ordinary [widget.bodies] update (a live feature-preview
  /// refresh, mid-edit) must never re-centre the camera, or every such
  /// update would feel like the earlier "viewport moves and shouldn't" bug
  /// all over again. But that contract has no allowance at all for a
  /// *committed*, session-later change that moves the model's effective
  /// centre well away from where it started (e.g. a Boolean that removes
  /// most of the original body, or an undo/redo that swaps in very
  /// different geometry) - [target] then stays wherever it was first framed
  /// forever, so orbiting keeps pivoting around a point that may no longer
  /// be anywhere near the actual geometry.
  ///
  /// This is a distinct, explicitly-invoked escape hatch for exactly that
  /// case - [PartScreen] calls it after a feature confirms/deletes and after
  /// undo/redo (never from the continuous [widget.bodies] sync path
  /// [_syncMeshNode]/[_syncAssemblyInstanceNodes] use, so the "does not move
  /// the camera on its own" contract above is untouched for live-preview
  /// updates). It only ever moves [target] if both:
  ///  - the camera is still sitting where the last auto-frame (initial
  ///    frame, "Reset View", or a previous call to this method) put it - see
  ///    [_lastAutoFramedTarget] - i.e. the user hasn't since panned away on
  ///    purpose, which this must never fight; and
  ///  - the current geometry's own centre has actually moved somewhere else
  ///    meaningfully (see [_autoFrameFollowRelativeEpsilon]), so this is a
  ///    no-op on every ordinary "nothing about the overall shape changed
  ///    much" edit.
  void reframeCameraIfStillFollowing() {
    if (!_hasFramedCamera) return;
    final lastAutoFramed = _lastAutoFramedTarget;
    if (lastAutoFramed == null) return;
    final bounds = _followedBounds();
    if (bounds == null) return;
    final center = bounds.center, was = _lastAutoFramedGeometry;
    // The first body in a view that was framed for something else.
    if (was == null) {
      _lastAutoFramedGeometry = center;
      return;
    }
    final epsilon = math.max(bounds.boundingSphereRadius, 1.0) * _autoFrameFollowRelativeEpsilon;
    if ((_camera.target - lastAutoFramed).length > epsilon) return; // user has panned away - never fight that
    if ((center - was).length <= epsilon) return; // geometry centre hasn't moved meaningfully
    setState(() {
      final target = lastAutoFramed + (center - was);
      _camera.setTarget(target);
      _lastAutoFramedTarget = target;
      _lastAutoFramedGeometry = center;
    });
  }

  /// The bodies, or the placed components when those are larger.
  MeshBounds? _followedBounds() {
    final bodies = boundsOfBodies(widget.bodies), placed = _assemblyInstanceBounds(forFraming: true);
    final bodyRadius = bodies?.boundingSphereRadius ?? 0, placedRadius = placed?.boundingSphereRadius ?? 0;
    if (math.max(bodyRadius, placedRadius) <= 0) return null;
    return placedRadius > bodyRadius ? placed : bodies;
  }

  // -----------------------------------------------------------------------

  /// Rebuilds [_hoverNode] from [_hoverHit] - one of vertex/edge/face
  /// highlight geometry depending on [_hoverHit]'s kind (Item 3: "hovered
  /// face = subtle tint; hovered edge = colour change + thickness increase;
  /// hovered vertex = small filled circle").
  ///
  /// Bug report ("Select Other"): [PartViewport.highlightOverride], when
  /// non-null, wins over the real pointer-driven [_hoverHit] - lets
  /// [PartScreen]'s Select Other list dynamically highlight whichever
  /// candidate row the user is hovering/focusing, exactly like SOLIDWORKS'
  /// own "Select Other" popup does, without needing a live pointer hover at
  /// that entity's own screen position (which, for a candidate the list
  /// exists to reach in the first place, there usually isn't one).
  void _syncHoverNode() {
    _syncHoverNodeCore();
    _reportHoverOccurrence();
  }

  /// C4: tells the host which placed instance is under the pointer, once per change and never inside a build.
  void _reportHoverOccurrence() {
    final callback = widget.onHoverOccurrenceChanged;
    if (callback == null) return;
    // Nothing is hovered while Select Other shows its own candidate or a Select Other sheet is open (its hover is the override's).
    final hit = widget.highlightOverride != null || widget.suppressHoverFallback || !_pointerOverViewport ? null : _hoverHit;
    final id = hit == null || hit.entity.occurrenceId.isEmpty ? null : hit.entity.occurrenceId;
    if (id == _reportedHoverOccurrence) return;
    _reportedHoverOccurrence = id;
    final binding = SchedulerBinding.instance;
    if (binding.schedulerPhase == SchedulerPhase.idle) {
      callback(id);
    } else {
      binding.addPostFrameCallback((_) {
        if (mounted && _reportedHoverOccurrence == id) callback(id);
      });
    }
  }

  void _onTreeHoverChanged() {
    if (!mounted) return;
    setState(_syncTreeHoverNodes);
  }

  /// C4 (#12): rebuilds the nodes that light [PartViewport.treeHover]: the whole component for each instance key, each entity as the pointer
  /// hover draws it. Only lights: no dimming, no selection, no always-on-top (a lit part behind another stays behind it).
  void _syncTreeHoverNodes() {
    final scene = _scene;
    // C10 (C4-4): the list is cleared even with no scene (its nodes belong to none); a hover set before the scene exists is applied once it
    // does (the scene's creation syncs this).
    if (scene == null) {
      _treeHoverNodes.clear();
      return;
    }
    for (final n in _treeHoverNodes) {
      scene.remove(n);
    }
    _treeHoverNodes.clear();
    final hover = widget.treeHover?.value;
    if (hover == null || hover.isEmpty) return;
    if (_componentGizmoDragHandle != null || widget.highlightOverride != null) return;
    if (hover.instanceKeys.isNotEmpty) {
      final triangles = <(vm.Vector3, vm.Vector3, vm.Vector3)>[];
      // A hidden part is not drawn, so it is not lit either (its row is still listed, struck through).
      for (final key in shownInstanceKeys(hover.instanceKeys, widget.assemblyInstances)) {
        triangles.addAll(_worldTrianglesForOccurrence(key));
      }
      if (triangles.isNotEmpty) {
        final node = buildHighlightFacesNode(biasTrianglesAlongNormal(triangles, kEdgeDepthBias), color: _hoverColor);
        scene.add(node);
        _treeHoverNodes.add(node);
      }
    }
    for (final entity in hover.entities) {
      if (entity.occurrenceId.isEmpty) {
        // What a live feature made, unless it is not drawn (a hidden feature's body, or every body hidden).
        if (widget.bodiesHidden || (entity.bodyId.isNotEmpty && _hiddenBodyFor(entity.bodyId) != null)) continue;
      } else if (shownInstanceKeys({entity.occurrenceId}, widget.assemblyInstances).isEmpty) {
        continue; // X4 (C4-7): a face of a hidden placement is not drawn, so it is not lit
      }
      // X4 (F4): the selected look is already on it (a selected mate's faces, hovered on its row): no second overlay on the same triangles.
      if (!hoverOverlayWanted(entity, widget.selectedEntities)) continue;
      final node = _buildEntityHighlightNode(entity, _hoverColor);
      if (node == null) continue;
      scene.add(node);
      _treeHoverNodes.add(node);
    }
  }

  void _syncHoverNodeCore() {
    _hoverNodeStale = false;
    final scene = _scene;
    if (scene == null) return;
    if (_hoverNode != null) {
      scene.remove(_hoverNode!);
      _hoverNode = null;
    }
    // Hidden during a component-gizmo drag - see [_syncSelectedEntityNodes].
    if (_componentGizmoDragHandle != null) return;
    final overrideEntity = widget.highlightOverride;
    if (overrideEntity != null) {
      // Bug report ("Select Other"): a candidate the user explicitly picked
      // from that list should always be visible, not hidden behind whatever
      // face happens to be nearer the camera - forced always-on-top,
      // regardless of entity kind, unlike the ordinary pointer-hover case
      // below (see [_buildEntityHighlightNode]'s own doc comment).
      final node = _buildEntityHighlightNode(overrideEntity, _hoverColor, forceAlwaysOnTop: true);
      if (node == null) return;
      scene.add(node);
      _hoverNode = node;
      return;
    }
    // Bug report ("Select Other"): [widget.suppressHoverFallback] - never
    // fall back to the stale, pointer-driven [_hoverHit] while the sheet is
    // open (see that field's own doc comment for why falling back here was
    // ambiguous).
    if (widget.suppressHoverFallback) return;
    final hit = _hoverHit;
    if (hit == null) return;
    // X4 (F4): not on an entity that is already selected (two coplanar overlays flicker as the hover node is rebuilt on every move).
    if (!hoverOverlayWanted(hit.entity, widget.selectedEntities)) return;
    if (!(widget.hoverTakes?.call(hit.entity) ?? true)) return;
    final node = _buildEntityHighlightNode(hit.entity, _hoverColor);
    if (node == null) return;
    scene.add(node);
    _hoverNode = node;
    debugPrint(
      '[PartViewport][RenderDebug] hover: ${hit.entity.kind}#${hit.entity.id} '
      'body=${hit.entity.bodyId} cameraPosition=${_camera.position} '
      'cameraDistance=${_camera.distance}',
    );
  }

  /// Prompt A3: looks up which [BodyMeshDto] in [PartViewport.bodies] owns
  /// [bodyId] - null if it no longer exists (e.g. a stale hover/selection
  /// against a Body a recompute just removed).
  BodyMeshDto? _bodyFor(String bodyId) {
    for (final body in widget.bodies) {
      if (body.bodyId == bodyId) return body;
    }
    return null;
  }

  /// [_bodyFor]'s counterpart in [PartViewport.hiddenBodies].
  BodyMeshDto? _hiddenBodyFor(String bodyId) {
    for (final body in widget.hiddenBodies) {
      if (body.bodyId == bodyId) return body;
    }
    return null;
  }

  /// Whether what [entity] names is hidden, so its selected look is the ghost. ([hiddenInstances]: [hiddenInstanceKeys].)
  bool _isHiddenSelection(SelectionEntityRef entity, Set<String> hiddenInstances) {
    if (entity.occurrenceId.isNotEmpty) return hiddenInstances.contains(entity.occurrenceId);
    if (entity.sketchFeatureId.isNotEmpty) return !widget.sketchGeometries.containsKey(entity.sketchFeatureId);
    return entity.bodyId.isNotEmpty && (widget.bodiesHidden || _bodyFor(entity.bodyId) == null);
  }

  /// What the ghosts are made from changed: something selected was hidden or shown, or a hidden body or sketch that is selected came with
  /// new geometry. (A move of a placed instance is [_highlightedOccurrenceMoved]'s.)
  bool _hiddenSelectionChanged(PartViewport old) {
    final keys = {
      for (final e in widget.selectedEntities)
        if (e.occurrenceId.isNotEmpty) e.occurrenceId,
      ...widget.highlightedInstanceKeys,
    };
    if (keys.isNotEmpty &&
        (!identical(widget.assemblyInstances, old.assemblyInstances) || !listEquals(widget.focusedOccurrencePath, old.focusedOccurrencePath))) {
      final before = hiddenInstanceKeys(old.assemblyInstances, focusedPath: old.focusedOccurrencePath);
      final now = hiddenInstanceKeys(widget.assemblyInstances, focusedPath: widget.focusedOccurrencePath);
      if (keys.any((k) => before.contains(k) != now.contains(k))) return true;
    }
    if (widget.highlightOwnBodies || widget.selectedEntities.any((e) => e.occurrenceId.isEmpty && e.bodyId.isNotEmpty)) {
      if (widget.bodiesHidden != old.bodiesHidden || bodyListsDiffer(widget.hiddenBodies, old.hiddenBodies)) return true;
    }
    if (widget.selectedHiddenSketchId != old.selectedHiddenSketchId) return true;
    // The focused part moved, or the focus did: its ghosts are placed by this.
    if (widget.focusWorldTransformMatrix != old.focusWorldTransformMatrix &&
        (widget.selectedHiddenSketchId != null || (widget.hiddenBodies.isNotEmpty && widget.selectedEntities.any((e) => e.occurrenceId.isEmpty)))) {
      return true;
    }
    return (widget.selectedHiddenSketchId != null || widget.selectedEntities.any((e) => e.sketchFeatureId.isNotEmpty)) &&
        !mapEquals(widget.hiddenSketchGeometries, old.hiddenSketchGeometries);
  }

  /// Occurrence keys (joined `occurrencePath`s) whose highlight is currently
  /// on screen: every selected entity, the hover hit, and any forced
  /// `highlightOverride`, restricted to placed-instance entities.
  Set<String> _highlightedOccurrenceKeys() => {
        for (final e in widget.selectedEntities)
          if (e.occurrenceId.isNotEmpty) e.occurrenceId,
        ...widget.highlightedInstanceKeys,
        if (_hoverHit != null && _hoverHit!.entity.occurrenceId.isNotEmpty) _hoverHit!.entity.occurrenceId,
        if (widget.highlightOverride != null && widget.highlightOverride!.occurrenceId.isNotEmpty)
          widget.highlightOverride!.occurrenceId,
      };

  /// True when any currently-highlighted occurrence's placed instance has a
  /// different world transform than in [oldWidget] - compared per instance
  /// (value equality), not by list identity, because `PartScreen` hands over
  /// a freshly built instance list on every rebuild.
  bool _highlightedOccurrenceMoved(PartViewport oldWidget) {
    final keys = _highlightedOccurrenceKeys();
    if (keys.isEmpty) return false;
    return occurrenceInstanceTransformsDiffer(keys, oldWidget.assemblyInstances, widget.assemblyInstances);
  }

  /// Assembly support Phase 4: [_bodyFor]'s sibling for a whole-component
  /// selection - every triangle of every Body the Occurrence identified by
  /// [occurrenceKey] (a joined `occurrencePath`, matching
  /// [SelectionEntityRef.occurrenceId]'s own convention) places, already
  /// transformed into world space via [matrix4FromRigidTransform]. Mirrors
  /// [hitTestComponentInstances]'s own lookup (`instance.partId` into
  /// [PartViewport.assemblyGeometry]) so a selected component's highlight
  /// lines up exactly with what was actually hit-tested. Empty (not null -
  /// same "nothing to add" convention every other highlight accumulator
  /// here already uses) if the instance no longer exists (e.g. a stale
  /// selection against an Occurrence a recompute just removed).
  List<(vm.Vector3, vm.Vector3, vm.Vector3)> _worldTrianglesForOccurrence(String occurrenceKey) {
    for (final instance in widget.assemblyInstances) {
      if (instance.occurrencePath.join('/') != occurrenceKey) continue;
      final transform = matrix4FromRigidTransform(instance.worldTransform);
      final triangles = <(vm.Vector3, vm.Vector3, vm.Vector3)>[];
      for (final partGeometry in widget.assemblyGeometry) {
        if (partGeometry.partId != instance.partId) continue;
        for (final body in partGeometry.bodies) {
          if (!isRenderableAssemblyBody(body)) continue;
          for (final triangle in trianglesFromMesh(body.mesh)) {
            triangles.add((
              transform.transformed3(triangle.$1),
              transform.transformed3(triangle.$2),
              transform.transformed3(triangle.$3),
            ));
          }
        }
      }
      return triangles;
    }
    return const [];
  }

  /// Bug fix (bug report: "on child parts, dynamic highlight is not
  /// working on edges and edges do not appear to render"): [_bodyFor]'s own
  /// occurrence-attributed sibling - unlike [_worldTrianglesForOccurrence]
  /// (every Body's *triangles*, pre-transformed, for a whole-component
  /// highlight), this resolves one specific [bodyId] within [occurrenceKey]
  /// and returns its still-*local*-space [BodyMeshDto] alongside the
  /// [vm.Matrix4] to place it with - [faceTrianglesForId]/[edgeSegmentsForId]/
  /// [vertexPositionForId] all need the real per-id lookup those functions
  /// only know how to do in local space, so the transform has to stay
  /// separate rather than being baked in here the way
  /// [_worldTrianglesForOccurrence] bakes it into whole, undifferentiated
  /// triangles. [_buildEntityHighlightNode]/[_syncSelectedEntityNodes] both
  /// used to call plain [_bodyFor] unconditionally, regardless of
  /// [SelectionEntityRef.occurrenceId] - correct for the root Part's own
  /// entities (occurrenceId empty, [_bodyFor] already searches
  /// [PartViewport.bodies]), but a face/edge/vertex/body entity *on* a
  /// placed Occurrence has no Body of that id in [PartViewport.bodies] at
  /// all (it lives in [PartViewport.assemblyGeometry] instead) - [_bodyFor]
  /// always returned null for those, silently dropping the highlight
  /// entirely. Returns null if the Occurrence, its Part's geometry, or this
  /// specific Body no longer resolves (e.g. a stale hover/selection against
  /// one a recompute just removed) - same "nothing to add" contract
  /// [_bodyFor] itself already has.
  (BodyMeshDto, vm.Matrix4)? _bodyForOccurrence(String occurrenceKey, String bodyId) {
    for (final instance in widget.assemblyInstances) {
      if (instance.occurrencePath.join('/') != occurrenceKey) continue;
      final transform = matrix4FromRigidTransform(instance.worldTransform);
      for (final partGeometry in widget.assemblyGeometry) {
        if (partGeometry.partId != instance.partId) continue;
        for (final body in partGeometry.bodies) {
          if (!isRenderableAssemblyBody(body)) continue;
          if (body.bodyId == bodyId) return (body, transform);
        }
      }
      return null;
    }
    return null;
  }

  /// [_buildEntityHighlightNode]/[_syncSelectedEntityNodes]'s shared face/
  /// edge/vertex/body Body resolution - [_bodyFor] ([widget.bodies] -
  /// whichever Part is currently the live edit target, per
  /// [PartScreenState._focusPartId]) when [entity.occurrenceId] is empty,
  /// [_bodyForOccurrence] (placed-instance geometry, transformed into world
  /// space) otherwise. Callers always apply the returned [vm.Matrix4]
  /// uniformly rather than branching a second time.
  ///
  /// Assembly support Phase 20 Stage 4: the [entity.occurrenceId.isEmpty]
  /// branch used to return a hardcoded identity transform here - correct
  /// back when [widget.bodies] only ever meant "the root Part's own
  /// untransformed geometry," but a real, silent highlight-misalignment bug
  /// the instant [_syncMeshNode]'s own Stage 1 fix let [widget.bodies] mean
  /// "the focused Part's geometry" instead - a selected face/edge/vertex
  /// highlight would have kept rendering at identity while the geometry it
  /// was supposedly outlining had moved to [focusWorldTransformMatrix].
  (BodyMeshDto, vm.Matrix4)? _bodyAndTransformFor(SelectionEntityRef entity) {
    if (entity.occurrenceId.isEmpty) {
      final body = _bodyFor(entity.bodyId) ?? _hiddenBodyFor(entity.bodyId);
      return body == null ? null : (body, widget.focusWorldTransformMatrix ?? vm.Matrix4.identity());
    }
    return _bodyForOccurrence(entity.occurrenceId, entity.bodyId);
  }

  /// Rebuilds all three selected-entity highlight nodes (one per kind, each
  /// combining every currently-selected entity of that kind) from
  /// [PartViewport.selectedEntities] - Item 3: "selected entities = distinct
  /// 'selected' colour (not just hover colour)".
  void _syncSelectedEntityNodes() {
    final scene = _scene;
    if (scene == null) return;
    for (final node in [
      _selectedFacesNode,
      _selectedEdgesNode,
      _selectedVerticesNode,
      _selectedActiveSketchEdgesNode,
      _selectedActiveSketchVerticesNode,
    ]) {
      if (node != null) scene.remove(node);
    }
    _selectedFacesNode = null;
    _selectedEdgesNode = null;
    _selectedVerticesNode = null;
    _selectedActiveSketchEdgesNode = null;
    _selectedActiveSketchVerticesNode = null;
    for (final node in [..._ghostNodes, ..._ghostPolylineNodes]) {
      scene.remove(node);
    }
    _ghostNodes.clear();
    _ghostPolylineNodes.clear();
    _edgeEntries.removeWhere((e) => e.ghost);
    final previousGhosts = _ghostGeometry;
    _ghostGeometry = Map.identity();

    final shownFaceTriangles = <(vm.Vector3, vm.Vector3, vm.Vector3)>[];
    final shownEdgeSegments = <(vm.Vector3, vm.Vector3)>[];
    final shownVertexPositions = <vm.Vector3>[];
    // What is selected but hidden goes here instead, and whole bodies to [_addGhost] (`hidden_selection.dart`).
    final ghostFaceTriangles = <(vm.Vector3, vm.Vector3, vm.Vector3)>[];
    final ghostEdgeSegments = <(vm.Vector3, vm.Vector3)>[];
    final ghostVertexPositions = <vm.Vector3>[];
    final hiddenInstances = hiddenInstanceKeys(widget.assemblyInstances, focusedPath: widget.focusedOccurrencePath);
    // On-device feedback ("dynamic highlight is not showing up on sketch
    // entities behind a body"): sketch*-kind entities belonging to the
    // actively-edited Sketch feed these two separate accumulators instead,
    // so their highlight [Node]s can opt into [AlwaysOnTopMaterial] (via
    // [buildMeshEdgesNode]/[buildVertexMarkersNode]'s `alwaysOnTop`) the
    // same way [_buildEntityHighlightNode]'s hover case already does -
    // matching every other sketch*-kind entity (not belonging to the active
    // Sketch) and every Body vertex/edge, which keep feeding
    // vertexPositions/edgeSegments above, normally depth-tested.
    final edgeSegmentsActiveSketch = <(vm.Vector3, vm.Vector3)>[];
    final vertexPositionsActiveSketch = <vm.Vector3>[];
    bool isActiveSketchEntity(SelectionEntityRef entity) =>
        entity.sketchFeatureId.isNotEmpty && entity.sketchFeatureId == widget.activeSketchFeatureId;
    // While a component-gizmo drag is in progress the dragged component's
    // highlight is hidden rather than rebuilt every frame (a whole-component
    // triangle list is costly); it is rebuilt once when the drag ends.
    final draggingComponent = _componentGizmoDragHandle != null;
    for (final entity in widget.selectedEntities) {
      final ghost = _isHiddenSelection(entity, hiddenInstances);
      if (ghost && entity.kind == SelectionEntityKind.component) {
        // Also during a drag: the ghost is all there is to see of it, and moving it is cheap.
        _addInstanceGhosts(scene, entity.occurrenceId, previousGhosts);
        continue;
      }
      if (draggingComponent && entity.occurrenceId.isNotEmpty) continue;
      if (ghost && entity.kind == SelectionEntityKind.body) {
        final resolved = _bodyAndTransformFor(entity);
        if (resolved != null) _addGhost(scene, resolved.$1.mesh, resolved.$2, previousGhosts);
        continue;
      }
      final faceTriangles = ghost ? ghostFaceTriangles : shownFaceTriangles;
      final edgeSegments = ghost ? ghostEdgeSegments : shownEdgeSegments;
      final vertexPositions = ghost ? ghostVertexPositions : shownVertexPositions;
      switch (entity.kind) {
        // Bug fix (bug report: "on child parts, dynamic highlight is not
        // working on edges"): same [_bodyAndTransformFor] fix
        // [_buildEntityHighlightNode] uses - see that method's own doc
        // comment.
        case SelectionEntityKind.face:
          final resolved = _bodyAndTransformFor(entity);
          if (resolved != null) {
            final (body, transform) = resolved;
            for (final t in faceTrianglesForId(body.mesh, entity.id)) {
              faceTriangles.add((transform.transformed3(t.$1), transform.transformed3(t.$2), transform.transformed3(t.$3)));
            }
          }
        case SelectionEntityKind.edge:
          final resolved = _bodyAndTransformFor(entity);
          if (resolved != null) {
            final (body, transform) = resolved;
            for (final s in edgeSegmentsForId(body.mesh, entity.id)) {
              edgeSegments.add((transform.transformed3(s.$1), transform.transformed3(s.$2)));
            }
          }
        case SelectionEntityKind.curveFeature:
          // A Curve feature is picked as one whole unit (see its own doc
          // comment) - every edge of its own wire highlights, not just one
          // by id, unlike the ordinary `edge` case just above.
          final resolved = _bodyAndTransformFor(entity);
          if (resolved != null) {
            final (body, transform) = resolved;
            for (final s in edgeSegmentsFromMesh(body.mesh)) {
              edgeSegments.add((transform.transformed3(s.$1), transform.transformed3(s.$2)));
            }
          }
        case SelectionEntityKind.vertex:
          final resolved = _bodyAndTransformFor(entity);
          if (resolved != null) {
            final (body, transform) = resolved;
            final position = vertexPositionForId(body.mesh, entity.id);
            if (position != null) vertexPositions.add(transform.transformed3(position));
          }
        case SelectionEntityKind.body:
          // Prompt A3: a Body selection highlights every one of its faces,
          // not just one - reuses the same "selected faces" Node/colour
          // rather than introducing a fourth highlight Node type.
          final resolved = _bodyAndTransformFor(entity);
          if (resolved != null) {
            final (body, transform) = resolved;
            for (final t in trianglesFromMesh(body.mesh)) {
              faceTriangles.add((transform.transformed3(t.$1), transform.transformed3(t.$2), transform.transformed3(t.$3)));
            }
          }
        case SelectionEntityKind.sketchPoint:
          final geometry = _selectedSketchGeometry(entity.sketchFeatureId);
          final index = geometry?.pointIds.indexOf(entity.sketchEntityId) ?? -1;
          if (geometry != null && index != -1) {
            (isActiveSketchEntity(entity) ? vertexPositionsActiveSketch : vertexPositions)
                .add(geometry.points[index]);
          } else if (geometry != null) {
            final midpoint = sketchMidpointFor(entity.sketchEntityId, geometry.lineIds, geometry.lineSegments);
            if (midpoint != null) {
              (isActiveSketchEntity(entity) ? vertexPositionsActiveSketch : vertexPositions).add(midpoint);
            }
          }
        case SelectionEntityKind.sketchLine:
          final geometry = _selectedSketchGeometry(entity.sketchFeatureId);
          if (geometry != null) {
            final target = isActiveSketchEntity(entity) ? edgeSegmentsActiveSketch : edgeSegments;
            for (var i = 0; i < geometry.lineIds.length; i++) {
              if (geometry.lineIds[i] == entity.sketchEntityId) {
                target.addAll(geometry.drawnLine(i));
              }
            }
          }
        case SelectionEntityKind.sketchCircle:
          final geometry = _selectedSketchGeometry(entity.sketchFeatureId);
          if (geometry != null) {
            final target = isActiveSketchEntity(entity) ? edgeSegmentsActiveSketch : edgeSegments;
            for (var i = 0; i < geometry.circleIds.length; i++) {
              if (geometry.circleIds[i] == entity.sketchEntityId) {
                target.addAll(_polygonSegments(geometry.circlePolygons[i]));
              }
            }
          }
        case SelectionEntityKind.sketchArc:
          final geometry = _selectedSketchGeometry(entity.sketchFeatureId);
          if (geometry != null) {
            final target = isActiveSketchEntity(entity) ? edgeSegmentsActiveSketch : edgeSegments;
            for (var i = 0; i < geometry.arcIds.length; i++) {
              if (geometry.arcIds[i] == entity.sketchEntityId) {
                target.addAll(_polygonSegments(geometry.arcPolylines[i]));
              }
            }
          }
        case SelectionEntityKind.sketchEllipse:
          final geometry = _selectedSketchGeometry(entity.sketchFeatureId);
          if (geometry != null) {
            final target = isActiveSketchEntity(entity) ? edgeSegmentsActiveSketch : edgeSegments;
            for (var i = 0; i < geometry.ellipseIds.length; i++) {
              if (geometry.ellipseIds[i] == entity.sketchEntityId) {
                target.addAll(_polygonSegments(geometry.ellipsePolygons[i]));
              }
            }
          }
        case SelectionEntityKind.sketchEllipseArc:
          final geometry = _selectedSketchGeometry(entity.sketchFeatureId);
          if (geometry != null) {
            for (var i = 0; i < geometry.ellipseArcIds.length; i++) {
              if (geometry.ellipseArcIds[i] == entity.sketchEntityId) {
                edgeSegments.addAll(_polygonSegments(geometry.ellipseArcPolylines[i]));
              }
            }
          }
        case SelectionEntityKind.sketchSpline:
          final geometry = _selectedSketchGeometry(entity.sketchFeatureId);
          if (geometry != null) {
            final target = isActiveSketchEntity(entity) ? edgeSegmentsActiveSketch : edgeSegments;
            for (var i = 0; i < geometry.splineIds.length; i++) {
              if (geometry.splineIds[i] == entity.sketchEntityId) {
                target.addAll(_polygonSegments(geometry.splinePolylines[i]));
              }
            }
          }
        case SelectionEntityKind.sketchText:
          // 3D-viewport Text tool round: mirrors [SelectionEntityKind.
          // sketchSpline] above exactly - [entity.sketchEntityId] can
          // legitimately match *several* [geometry.textIds] entries (one
          // owning Text contributes one loop per glyph contour, plus one
          // more per hole - see `sketch_geometry_3d.dart`'s own
          // `textPolygons` doc comment), all correctly picked up by this
          // same "append every matching index" loop, not just the first.
          final geometry = _selectedSketchGeometry(entity.sketchFeatureId);
          if (geometry != null) {
            final target = isActiveSketchEntity(entity) ? edgeSegmentsActiveSketch : edgeSegments;
            for (var i = 0; i < geometry.textIds.length; i++) {
              if (geometry.textIds[i] == entity.sketchEntityId) {
                target.addAll(_polygonSegments(geometry.textPolygons[i]));
              }
            }
          }
        case SelectionEntityKind.sketchPatternMirrorInstance:
          (isActiveSketchEntity(entity) ? edgeSegmentsActiveSketch : edgeSegments)
              .addAll(widget.patternMirrorGhostSegments[entity.sketchEntityId] ?? const []);
        case SelectionEntityKind.component:
          // Assembly support Phase 4: a whole-component selection highlights
          // every one of its own Bodies' faces, the exact same "highlight
          // every face, not just one" treatment [SelectionEntityKind.body]
          // above already gives a whole-Body selection.
          faceTriangles.addAll(_worldTrianglesForOccurrence(entity.occurrenceId));
        case SelectionEntityKind.referencePlane:
        case SelectionEntityKind.createPlane:
        case SelectionEntityKind.originPoint:
        case SelectionEntityKind.originAxis:
          // C5: a selected plane's highlight is its own quad rendering
          // straight from [widget.selectedEntities] (see
          // [_syncReferencePlaneNodes]/[_syncCreatePlaneNodes]'s own
          // `selected:` check), not one of this method's three overlay
          // Nodes - nothing to accumulate here.
          break;
      }
    }

    final alreadyDrawn = {
      for (final e in widget.selectedEntities)
        if (e.kind == SelectionEntityKind.component) e.occurrenceId,
    };
    for (final key in widget.highlightedInstanceKeys) {
      if (alreadyDrawn.contains(key)) continue;
      if (hiddenInstances.contains(key)) {
        _addInstanceGhosts(scene, key, previousGhosts);
      } else if (!draggingComponent) {
        shownFaceTriangles.addAll(_worldTrianglesForOccurrence(key));
      }
    }
    if (!draggingComponent && widget.highlightOwnBodies) {
      shownFaceTriangles.addAll(ownBodyHighlightTriangles(widget.bodies,
          bodiesHidden: widget.bodiesHidden, transform: widget.focusWorldTransformMatrix));
      for (final body in widget.hiddenBodies) {
        if (isRenderableAssemblyBody(body)) {
          _addGhost(scene, body.mesh, widget.focusWorldTransformMatrix ?? vm.Matrix4.identity(), previousGhosts);
        }
      }
    }
    final hiddenSketch = widget.hiddenSketchGeometries[widget.selectedHiddenSketchId];
    if (hiddenSketch != null) {
      // Placed like a shown sketch ([_syncSketchNodes]): its geometry is the focused part's own, the ghost lines are the world's.
      ghostEdgeSegments.addAll(placeSegments(
        [
          for (var i = 0; i < hiddenSketch.lineIds.length; i++) ...hiddenSketch.drawnLine(i),
          for (final outline in [
            ...hiddenSketch.circlePolygons,
            ...hiddenSketch.arcPolylines,
            ...hiddenSketch.ellipsePolygons,
            ...hiddenSketch.ellipseArcPolylines,
            ...hiddenSketch.splinePolylines,
            ...hiddenSketch.textPolygons,
          ])
            ..._polygonSegments(outline),
        ],
        widget.focusWorldTransformMatrix,
      ));
    }
    _addGhostPieces(scene, ghostFaceTriangles, ghostEdgeSegments, ghostVertexPositions);

    if (shownFaceTriangles.isNotEmpty) {
      // On-device feedback ("dynamic face[s] hilight is not working"): see
      // [biasTrianglesAlongNormal]'s own doc comment - the embedded 3D
      // sketcher's Body opacity defaults below 100%, which routes the
      // Body's own material onto the translucent pass and its unreliable
      // depth test, so an un-biased highlight sitting exactly on the
      // Body's own surface can get redrawn over.
      final biasedTriangles = biasTrianglesAlongNormal(shownFaceTriangles, kEdgeDepthBias);
      // Reverted (on-device feedback: "major regression to highlighting a
      // face or body when selected... odd translucent appearance and the
      // edges lose visibility"): `alwaysOnTop: true` was added here to fix
      // an occluded Select-Other face not highlighting, but
      // `AlwaysOnTopMaterial.bind()` mutates the shared `gpu.RenderPass`'s
      // depth-compare state (`setDepthCompareOperation(always)`) with
      // nothing in `flutter_scene` ever resetting it back to `lessEqual`
      // afterward - safe for the transient hover/Select-Other preview
      // ([_syncHoverNode]'s `forceAlwaysOnTop`) and the dedicated active-
      // Sketch overlay pass (both self-contained, "everything here wants
      // identical treatment"), but this node draws on *every* ordinary
      // frame alongside normal Body/edge rendering - whatever gets drawn
      // after it in that frame's arbitrary opaque-pipeline order inherits
      // the leaked always-pass-depth-test state, corrupting normal
      // occlusion for the rest of the frame (a translucent-opacity Body
      // loses its real depth test entirely; opaque edges/faces drawn after
      // simply paint over earlier draws regardless of true depth) -
      // exactly the reported symptoms. No safe way to keep this without a
      // much larger fix (every material type in the viewport, including
      // the third-party `PhysicallyBasedMaterial`, would need to force-
      // reset the compare function in its own `bind()`) that can't be
      // verified without real GPU rendering, unavailable in this sandbox -
      // reverted rather than risk shipping an unverified replacement.
      final node = buildHighlightFacesNode(
        biasedTriangles,
        color: _highContrastFaceHighlightColor(),
      );
      scene.add(node);
      _selectedFacesNode = node;
      debugPrint(
        '[PartViewport][RenderDebug] selected faces: triangles=${shownFaceTriangles.length} '
        'cameraDistance=${_camera.distance}',
      );
    }
    if (shownEdgeSegments.isNotEmpty) {
      final node = buildMeshEdgesNode(
        shownEdgeSegments,
        color: _selectedEdgeColor,
        width: kHighlightEdgeStrokeWidth,
      );
      scene.add(node);
      _selectedEdgesNode = node;
    }
    if (shownVertexPositions.isNotEmpty) {
      final node = buildVertexMarkersNode(shownVertexPositions, color: _selectedColor);
      scene.add(node);
      _selectedVerticesNode = node;
    }
    if (edgeSegmentsActiveSketch.isNotEmpty) {
      final node = buildMeshEdgesNode(
        edgeSegmentsActiveSketch,
        color: _selectedEdgeColor,
        width: kHighlightEdgeStrokeWidth,
        alwaysOnTop: true,
      );
      scene.add(node);
      _selectedActiveSketchEdgesNode = node;
    }
    if (vertexPositionsActiveSketch.isNotEmpty) {
      final node = buildVertexMarkersNode(vertexPositionsActiveSketch, color: _selectedColor, alwaysOnTop: true);
      scene.add(node);
      _selectedActiveSketchVerticesNode = node;
    }
  }

  /// A selected sketch entity's sketch, shown or hidden.
  SketchGeometry3D? _selectedSketchGeometry(String featureId) =>
      widget.sketchGeometries[featureId] ?? widget.hiddenSketchGeometries[featureId];

  /// Ghosts every body of the hidden placed instance [occurrenceKey].
  void _addInstanceGhosts(Scene scene, String occurrenceKey, Map<MeshDto, _GhostGeom> previous) {
    final instance = widget.assemblyInstances.where((i) => i.occurrencePath.join('/') == occurrenceKey).firstOrNull;
    if (instance == null) return;
    final transform = matrix4FromRigidTransform(instance.worldTransform);
    for (final part in widget.assemblyGeometry) {
      if (part.partId != instance.partId) continue;
      for (final body in part.bodies) {
        if (isRenderableAssemblyBody(body)) _addGhost(scene, body.mesh, transform, previous);
      }
    }
  }

  /// Adds the ghost of one hidden, selected mesh placed by [transform]: see-through faces and an outline of its real edges, in the colour a
  /// selected body has. The outline follows no render mode: without it a see-through body of one flat colour is only a silhouette.
  void _addGhost(Scene scene, MeshDto mesh, vm.Matrix4 transform, Map<MeshDto, _GhostGeom> previous) {
    final geom = _ghostGeometry[mesh] ??= previous[mesh] ??
        () {
          final triangles = trianglesFromMesh(mesh);
          return _GhostGeom(
            faces: triangles.isEmpty ? null : highlightFacesGeometry(biasTrianglesAlongNormal(triangles, kEdgeDepthBias)),
            edges: _edgeGeomFor(edgePositions(mesh.edges)),
          );
        }();
    final color = _highContrastFaceHighlightColor();
    final faces = geom.faces;
    if (faces != null) {
      final node = buildGhostFacesNode(
        faces,
        color: hiddenSelectionColor(color, kHiddenSelectionFaceOpacity),
        transform: transform,
      );
      scene.add(node);
      _ghostNodes.add(node);
    }
    final edges = geom.edges.geometry;
    if (edges != null) {
      final node = buildBatchedEdgesNode(edges, color: color)..localTransform = transform;
      scene.add(node);
      _ghostNodes.add(node);
      _edgeEntries.add(
        _EdgeEntry(
          node: node,
          geometry: edges,
          base: transform,
          worldCentre: transform.transformed3(geom.edges.localCentre),
          segmentCount: geom.edges.segmentCount,
          biased: false,
          instances: false,
          ghost: true,
        ),
      );
    }
  }

  /// Adds the ghosts of single faces, edges, curves, sketch lines and points that are selected and hidden (world space).
  void _addGhostPieces(
    Scene scene,
    List<(vm.Vector3, vm.Vector3, vm.Vector3)> faces,
    List<(vm.Vector3, vm.Vector3)> edges,
    List<vm.Vector3> vertices,
  ) {
    if (faces.isNotEmpty) {
      final node = buildGhostFacesNode(
        highlightFacesGeometry(biasTrianglesAlongNormal(faces, kEdgeDepthBias)),
        color: hiddenSelectionColor(_highContrastFaceHighlightColor(), kHiddenSelectionFaceOpacity),
        transform: vm.Matrix4.identity(),
      );
      scene.add(node);
      _ghostNodes.add(node);
    }
    if (edges.isNotEmpty) {
      final node = buildMeshEdgesNode(
        edges,
        color: hiddenSelectionColor(_selectedEdgeColor, kHiddenSelectionLineOpacity),
        width: kHighlightEdgeStrokeWidth,
        translucent: true,
      );
      scene.add(node);
      _ghostPolylineNodes.add(node);
    }
    if (vertices.isNotEmpty) {
      final node = buildVertexMarkersNode(
        vertices,
        color: hiddenSelectionColor(_selectedColor, kHiddenSelectionLineOpacity),
        translucent: true,
      );
      scene.add(node);
      _ghostPolylineNodes.add(node);
    }
  }

  /// Consecutive-pair segments making up a rendered Circle outline (see
  /// `sketch_geometry_3d.dart`'s `circlePolygons`) - the same shape
  /// [buildMeshEdgesNode]/[edgeSegments] elsewhere in this file expect,
  /// since a Circle has no single `(start, end)` segment of its own the way
  /// a Line does.
  static List<(vm.Vector3, vm.Vector3)> _polygonSegments(List<vm.Vector3> polygon) => [
        for (var i = 0; i < polygon.length - 1; i++) (polygon[i], polygon[i + 1]),
      ];

  /// Resolves one [SelectionEntityRef] (any kind) into its highlight [Node],
  /// shared by [_syncHoverNode] - a single entity's worth of whichever of
  /// [buildHighlightFacesNode]/[buildMeshEdgesNode]/[buildVertexMarkersNode]
  /// matches its kind, or null if [entity]'s Body/Sketch/id no longer exists.
  ///
  /// Prompt C1: sketchPoint/sketchLine entities resolve against
  /// [PartViewport.sketchGeometries] (keyed by Feature id via
  /// [SelectionEntityRef.sketchFeatureId]) instead of [_bodyFor] - mirrors
  /// [_syncSelectedEntityNodes]'s own per-case lookup.
  ///
  /// [forceAlwaysOnTop] additionally forces the `face`/`edge`/`vertex`/
  /// `body` cases below to the same always-on-top treatment - used only by
  /// the "Select Other" override case in [_syncHoverNode] (see its own doc
  /// comment); left `false` for the ordinary pointer-hover case so a
  /// highlighted Body edge/face behind another Body face still hides
  /// normally.
  Node? _buildEntityHighlightNode(
    SelectionEntityRef entity,
    vm.Vector4 color, {
    bool forceAlwaysOnTop = false,
  }) {
    // On-device feedback ("dynamic highlight is not showing up on sketch
    // entities behind a body"): a `sketch*`-kind entity belonging to the
    // actively-edited Sketch gets the same always-visible-over-a-Body
    // treatment its own committed geometry already has (see
    // [AlwaysOnTopMaterial]'s own doc comment, `mesh_geometry.dart`) - a
    // Body's own face/edge/vertex highlight (this same [entity.kind] switch,
    // `face`/`edge`/`vertex`/`body` cases below) stays normally depth-tested
    // regardless, unless [forceAlwaysOnTop] overrides it (see this method's
    // own doc comment).
    final alwaysOnTop = forceAlwaysOnTop ||
        (entity.sketchFeatureId.isNotEmpty && entity.sketchFeatureId == widget.activeSketchFeatureId);
    switch (entity.kind) {
      // Bug fix (bug report: "on child parts, dynamic highlight is not
      // working on edges"): face/edge/vertex/body all resolve their own
      // Body via [_bodyAndTransformFor] now, not plain [_bodyFor] - see
      // that method's own doc comment for why a placed-instance entity
      // (non-empty [SelectionEntityRef.occurrenceId]) always came back null
      // before. [transform] is the identity for the root-Part case, so
      // `transform.transformed3(...)` below is a no-op then.
      case SelectionEntityKind.face:
        final resolved = _bodyAndTransformFor(entity);
        if (resolved == null) return null;
        final (body, transform) = resolved;
        final triangles = [
          for (final t in faceTrianglesForId(body.mesh, entity.id))
            (transform.transformed3(t.$1), transform.transformed3(t.$2), transform.transformed3(t.$3)),
        ];
        if (triangles.isEmpty) return null;
        // On-device feedback ("dynamic face[s] hilight is not working") -
        // see [biasTrianglesAlongNormal]'s own doc comment.
        return buildHighlightFacesNode(
          biasTrianglesAlongNormal(triangles, kEdgeDepthBias),
          color: color,
          alwaysOnTop: alwaysOnTop,
        );
      case SelectionEntityKind.edge:
        final resolved = _bodyAndTransformFor(entity);
        if (resolved == null) return null;
        final (body, transform) = resolved;
        final segments = [
          for (final s in edgeSegmentsForId(body.mesh, entity.id))
            (transform.transformed3(s.$1), transform.transformed3(s.$2)),
        ];
        if (segments.isEmpty) return null;
        return buildMeshEdgesNode(
          segments,
          color: color,
          width: kHighlightEdgeStrokeWidth,
          alwaysOnTop: alwaysOnTop,
        );
      case SelectionEntityKind.curveFeature:
        // A Curve feature is picked as one whole unit (see its own doc
        // comment) - every edge of its own wire highlights via
        // `edgeSegmentsFromMesh` (unfiltered by id), unlike the ordinary
        // `edge` case above.
        final resolved = _bodyAndTransformFor(entity);
        if (resolved == null) return null;
        final (body, transform) = resolved;
        final segments = [
          for (final s in edgeSegmentsFromMesh(body.mesh))
            (transform.transformed3(s.$1), transform.transformed3(s.$2)),
        ];
        if (segments.isEmpty) return null;
        return buildMeshEdgesNode(
          segments,
          color: color,
          width: kHighlightEdgeStrokeWidth,
          alwaysOnTop: alwaysOnTop,
        );
      case SelectionEntityKind.vertex:
        final resolved = _bodyAndTransformFor(entity);
        if (resolved == null) return null;
        final (body, transform) = resolved;
        final position = vertexPositionForId(body.mesh, entity.id);
        if (position == null) return null;
        return buildVertexMarkersNode([transform.transformed3(position)], color: color, alwaysOnTop: alwaysOnTop);
      case SelectionEntityKind.body:
        // Prompt A3: whole-Body highlight - same as a Body-kind selection
        // (see _syncSelectedEntityNodes), just for the hover case.
        final resolved = _bodyAndTransformFor(entity);
        if (resolved == null) return null;
        final (body, transform) = resolved;
        final triangles = [
          for (final t in trianglesFromMesh(body.mesh))
            (transform.transformed3(t.$1), transform.transformed3(t.$2), transform.transformed3(t.$3)),
        ];
        if (triangles.isEmpty) return null;
        return buildHighlightFacesNode(
          biasTrianglesAlongNormal(triangles, kEdgeDepthBias),
          color: color,
          alwaysOnTop: alwaysOnTop,
        );
      case SelectionEntityKind.sketchPoint:
        final geometry = widget.sketchGeometries[entity.sketchFeatureId];
        if (geometry == null) return null;
        final index = geometry.pointIds.indexOf(entity.sketchEntityId);
        if (index == -1) {
          final midpoint = sketchMidpointFor(entity.sketchEntityId, geometry.lineIds, geometry.lineSegments);
          if (midpoint == null) return null;
          return buildVertexMarkersNode([midpoint], color: color, alwaysOnTop: alwaysOnTop);
        }
        return buildVertexMarkersNode([geometry.points[index]], color: color, alwaysOnTop: alwaysOnTop);
      case SelectionEntityKind.sketchLine:
        final geometry = widget.sketchGeometries[entity.sketchFeatureId];
        if (geometry == null) return null;
        // Prompt G: expands to the whole containing loop when
        // [sketchLineLoopGroup] is supplied (the profile-picking flow) -
        // see that field's own doc comment.
        final group = widget.sketchLineLoopGroup?.call(entity.sketchFeatureId, entity.sketchEntityId);
        final entityIds = group ?? {entity.sketchEntityId};
        final segments = [
          for (var i = 0; i < geometry.lineIds.length; i++)
            if (entityIds.contains(geometry.lineIds[i])) ...geometry.drawnLine(i),
        ];
        if (segments.isEmpty) return null;
        return buildMeshEdgesNode(
          segments,
          color: color,
          width: kHighlightEdgeStrokeWidth,
          alwaysOnTop: alwaysOnTop,
        );
      case SelectionEntityKind.sketchCircle:
        final geometry = widget.sketchGeometries[entity.sketchFeatureId];
        if (geometry == null) return null;
        // On-device feedback: mirrors the sketchLine case above - a Circle
        // is a single-entity "loop" of its own (see
        // `app.sketch.profile._circle_profile`), so [sketchLineLoopGroup]
        // never expands it to anything wider than itself, but the same
        // callback is still consulted for consistency.
        final group = widget.sketchLineLoopGroup?.call(entity.sketchFeatureId, entity.sketchEntityId);
        final entityIds = group ?? {entity.sketchEntityId};
        final circleSegments = <(vm.Vector3, vm.Vector3)>[
          for (var i = 0; i < geometry.circleIds.length; i++)
            if (entityIds.contains(geometry.circleIds[i])) ..._polygonSegments(geometry.circlePolygons[i]),
        ];
        if (circleSegments.isEmpty) return null;
        return buildMeshEdgesNode(
          circleSegments,
          color: color,
          width: kHighlightEdgeStrokeWidth,
          alwaysOnTop: alwaysOnTop,
        );
      case SelectionEntityKind.sketchArc:
        final geometry = widget.sketchGeometries[entity.sketchFeatureId];
        if (geometry == null) return null;
        final index = geometry.arcIds.indexOf(entity.sketchEntityId);
        if (index == -1) return null;
        final segments = _polygonSegments(geometry.arcPolylines[index]);
        if (segments.isEmpty) return null;
        return buildMeshEdgesNode(
          segments,
          color: color,
          width: kHighlightEdgeStrokeWidth,
          alwaysOnTop: alwaysOnTop,
        );
      case SelectionEntityKind.sketchEllipse:
        final geometry = widget.sketchGeometries[entity.sketchFeatureId];
        if (geometry == null) return null;
        final index = geometry.ellipseIds.indexOf(entity.sketchEntityId);
        if (index == -1) return null;
        final segments = _polygonSegments(geometry.ellipsePolygons[index]);
        if (segments.isEmpty) return null;
        return buildMeshEdgesNode(
          segments,
          color: color,
          width: kHighlightEdgeStrokeWidth,
          alwaysOnTop: alwaysOnTop,
        );
      case SelectionEntityKind.sketchEllipseArc:
        final geometry = widget.sketchGeometries[entity.sketchFeatureId];
        if (geometry == null) return null;
        final index = geometry.ellipseArcIds.indexOf(entity.sketchEntityId);
        if (index == -1) return null;
        final segments = _polygonSegments(geometry.ellipseArcPolylines[index]);
        if (segments.isEmpty) return null;
        return buildMeshEdgesNode(
          segments,
          color: color,
          width: kHighlightEdgeStrokeWidth,
          alwaysOnTop: alwaysOnTop,
        );
      case SelectionEntityKind.sketchSpline:
        final geometry = widget.sketchGeometries[entity.sketchFeatureId];
        if (geometry == null) return null;
        final index = geometry.splineIds.indexOf(entity.sketchEntityId);
        if (index == -1) return null;
        final segments = _polygonSegments(geometry.splinePolylines[index]);
        if (segments.isEmpty) return null;
        return buildMeshEdgesNode(
          segments,
          color: color,
          width: kHighlightEdgeStrokeWidth,
          alwaysOnTop: alwaysOnTop,
        );
      case SelectionEntityKind.originPoint:
      case SelectionEntityKind.originAxis:
        // Origin O3a: the origin overlay paints its own hover / selection
        // highlight in screen space ([paintOriginItems]).
        return null;
      case SelectionEntityKind.referencePlane:
        final plane = entity.referencePlaneKind;
        // Origin O3a: another part's plane (its tree row, for Measure) is not the drawn one.
        if (plane == null || entity.occurrenceId.isNotEmpty) return null;
        return _buildPlaneHighlightNode(
          referencePlaneTransform(plane, _referencePlaneHalfSize, focus: widget.focusWorldTransformMatrix),
          doubleSidedQuadBuffers(referencePlaneSize / 2),
          color,
          name: _referencePlaneHighlightName(plane),
        );
      case SelectionEntityKind.createPlane:
        final geometry = widget.createPlanes[entity.planeFeatureId];
        if (geometry == null) return null;
        return _buildPlaneHighlightNode(
          (widget.focusWorldTransformMatrix ?? vm.Matrix4.identity()) * _createPlaneNodeLocalTransform(geometry) as vm.Matrix4,
          doubleSidedRectangleBuffers(_planeAsDrawn(entity.planeFeatureId, geometry).localBorder),
          color,
        );
      case SelectionEntityKind.sketchText:
        final geometry = widget.sketchGeometries[entity.sketchFeatureId];
        if (geometry == null) return null;
        // Multi-match, like sketchCircle above (not sketchArc/sketchEllipse/
        // sketchSpline's own single indexOf) - one Text id can own several
        // loops (one per glyph contour, plus holes - see
        // _syncSelectedEntityNodes's own identical case for why).
        final textSegments = <(vm.Vector3, vm.Vector3)>[
          for (var i = 0; i < geometry.textIds.length; i++)
            if (geometry.textIds[i] == entity.sketchEntityId) ..._polygonSegments(geometry.textPolygons[i]),
        ];
        if (textSegments.isEmpty) return null;
        return buildMeshEdgesNode(
          textSegments,
          color: color,
          width: kHighlightEdgeStrokeWidth,
          alwaysOnTop: alwaysOnTop,
        );
      case SelectionEntityKind.sketchPatternMirrorInstance:
        final segments = widget.patternMirrorGhostSegments[entity.sketchEntityId];
        if (segments == null || segments.isEmpty) return null;
        return buildMeshEdgesNode(
          segments,
          color: color,
          width: kHighlightEdgeStrokeWidth,
          alwaysOnTop: alwaysOnTop,
        );
      case SelectionEntityKind.component:
        // Assembly support Phase 4: mirrors [SelectionEntityKind.body]
        // above - a whole-component hover/selection highlights every one
        // of its own Bodies' faces.
        final triangles = _worldTrianglesForOccurrence(entity.occurrenceId);
        if (triangles.isEmpty) return null;
        return buildHighlightFacesNode(
          biasTrianglesAlongNormal(triangles, kEdgeDepthBias),
          color: color,
          alwaysOnTop: alwaysOnTop,
        );
    }
  }

  /// C5: a flat, single-color quad at [transform] - the hover-highlight
  /// counterpart to [buildReferencePlaneNode]/[buildCreatePlaneNode] (which
  /// only ever render their own fixed unselected/selected tints, not an
  /// arbitrary [color]), from the same [buffers] those build from.
  Node _buildPlaneHighlightNode(vm.Matrix4 transform, DoubleSidedQuadBuffers buffers, vm.Vector4 color, {String name = 'plane-highlight'}) {
    final material = NormalDepthUnlitMaterial()
      ..alphaMode = AlphaMode.blend
      ..baseColorFactor = color;
    final geometry = MeshGeometry.fromArrays(
      positions: buffers.positions,
      normals: buffers.normals,
      indices: buffers.indices,
    );
    return Node(
      name: name,
      localTransform: transform,
      mesh: Mesh.primitives(primitives: [MeshPrimitive(geometry, material)]),
    );
  }

  @override
  Widget build(BuildContext context) {
    final error = _error;
    if (error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Text(
            'Could not start the 3D viewport: $error',
            style: TextStyle(color: Theme.of(context).colorScheme.error),
            textAlign: TextAlign.center,
          ),
        ),
      );
    }
    final gpuUnavailable = _gpuUnavailable;
    if (gpuUnavailable != null && widget.spaceCursor == null && !debugWorkWithoutGpu) return gpuUnavailableMessage(context, gpuUnavailable);
    final scene = _scene;
    if (scene == null && gpuUnavailable == null && !debugWorkWithoutGpu) {
      return const Center(child: CircularProgressIndicator());
    }
    // Clipped to the viewport's own box: the overlay painters (dimensions, constraint glyphs) draw wherever the camera projects
    // them, and in the desktop layout the viewport sits below the ribbon in a Column, so without this a dimension scrolled off the
    // top was painted over the ribbon.
    return ClipRect(
        child: LayoutBuilder(
      builder: (context, constraints) {
        final size = Size(constraints.maxWidth, constraints.maxHeight);
        _viewportSize = size;
        _refreshSketchGridForCamera();
        // On-device feedback ("make the origin an asterisk... it should
        // look the same independent of the zoom level"): projected fresh
        // every build, same as every other screen-space overlay below -
        // null whenever there's no origin to show, or it's currently
        // behind the camera ([worldToScreen]'s own `clip.w <= 0` case),
        // rather than drawn at a nonsense position.
        final originMarkerScreen =
            widget.originWorldPoint == null ? null : worldToScreen(_camera.cameraFor(size), size, widget.originWorldPoint!);
        // Origin O4: the component in hand while a mate picker is open (null otherwise).
        final inHandOrigin = _inHandOrigin;
        // The rotation pivot's marker: null when none is set or it is behind the camera.
        final pivotMarkerScreen =
            _touchPivot == null ? null : worldToScreen(_camera.cameraFor(size), size, _touchPivot!);
        final planeHandles = _planeHandlePlaces(size);
        if (widget.dots.isEmpty) {
          _placedDots = const [];
        } else {
          final camera = _camera.cameraFor(size);
          _placedDots = placeDots(widget.dots, (at) => worldToScreenFocused(camera, size, widget.focusWorldTransformMatrix, at), size);
        }
        _tellTurned();
        final space = widget.spaceCursor;
        if (space != null) space.viewChanged(CameraSketchView(_camera, size));
        return Stack(
          children: [
            // On-device feedback ("put it behind the cursor, dynamic
            // highlighting and sketch entities"): painted as its own layer,
            // separate from [_ScenePainter] (which used to paint this
            // itself, opaquely, as the very first thing it drew - see that
            // class's own doc comment for why that had to move here) - the
            // origin marker below sits *between* this and [_ScenePainter]'s
            // own (now background-less/transparent-where-empty) scene
            // render, so real sketch geometry and hover/selection highlight
            // nodes still paint over the marker wherever they actually
            // cover it, while empty background still lets it show through.
            Positioned.fill(
              child: ColoredBox(color: colorFromHex(widget.bgColourHex)),
            ),
            // The marker itself - behind the 3D scene render (and so behind
            // real sketch geometry/dynamic highlighting) and every
            // cursor/overlay after it, per the same on-device feedback -
            // but in front of the plain background above, so it's still
            // visible wherever nothing else is drawn over it.
            if (originMarkerScreen != null)
              IgnorePointer(
                child: CustomPaint(
                  size: size,
                  painter: _OriginMarkerPainter(position: originMarkerScreen),
                ),
              ),
            MouseRegion(
              cursor: _viewportMouseCursor,
              onEnter: (event) {
                _pointerOverViewport = true;
                // X4 (C10-4): the hit kept from before the pointer left is the one at the exit position; re-entering anywhere else drops it
                // until the first move computes a new one (it was reported, and drawn, as if the pointer were still there).
                final exitedAt = _pointerExitedAt;
                _pointerExitedAt = null;
                if (!hoverHitSurvivesEnter(exitedAt: exitedAt, enteredAt: event.localPosition) && _hoverHit != null) {
                  setState(() {
                    _hoverHit = null;
                    _syncHoverNodeCore();
                  });
                }
                // C10 (C4-5): back over the viewport (a menu that covered it closed, the pointer came back on the same pixel): the part under
                // it is reported again, as the exit reported none; the next move recomputes the hit as usual.
                _reportHoverOccurrence();
              },
              onExit: (event) {
                _pointerOverViewport = false;
                _pointerExitedAt = event.localPosition;
                // Also fired as the region is torn down with the viewport: nothing to tell then.
                if (!mounted) return;
                if (_dotUnderCursor != null) setState(() => _dotUnderCursor = null);
                _reportHoverOccurrence();
              },
              child: Listener(
                // Also where nothing is painted: see [PartViewport.spaceCursor].
                behavior: HitTestBehavior.opaque,
                onPointerDown: _onPointerDown,
                onPointerMove: _onPointerMove,
                onPointerUp: _onPointerEnd,
                onPointerCancel: _onPointerEnd,
                onPointerHover: _onPointerHover,
                onPointerSignal: _onPointerSignal,
                child: CustomPaint(
                  size: size,
                  painter: scene == null ? null : _ScenePainter(
                    scene: scene,
                    camera: _camera,
                    size: size,
                    beforeRender: (canvasSize) {
                      _updateReferencePlanes(canvasSize);
                      _updateBatchedEdges(canvasSize);
                    },
                    polylineCarryingNodes: [
                      // Bug report ("the triad for moving and rotating the
                      // section plane is not visible at all"): the section
                      // gizmo/quad are built from `PolylineGeometry` too (see
                      // `buildSectionGizmoNode`/`buildSectionPlaneQuadNode`,
                      // `section_gizmo.dart`) and need the same per-frame
                      // `updateForCamera` call every other polyline node here
                      // gets (see `_ScenePainter.paint`'s own loop over this
                      // list) - without it their camera-facing strip geometry
                      // never gets built, so they render as degenerate/
                      // invisible despite being added to the Scene.
                      ..._sectionQuadNodes.values,
                      if (_sectionGizmoNode != null) _sectionGizmoNode!,
                      // Bug fix ("the Move/Rotate gizmo does not render in
                      // Assembly mode"): same root cause the section-gizmo
                      // comment right above already documents - built from
                      // `PolylineGeometry` (see `buildComponentGizmoNode`) but
                      // never added to this list, so its camera-facing strip
                      // geometry never got built and it rendered as
                      // degenerate/invisible despite being added to the Scene.
                      if (_componentGizmoNode != null) _componentGizmoNode!,
                      if (_sketchPlaneSurfaceNode != null) _sketchPlaneSurfaceNode!,
                      if (_sketchPlaneGridNode != null) _sketchPlaneGridNode!,
                      if (_drawGhostGuideNode != null) _drawGhostGuideNode!,
                      if (_drawAlignmentGuideNode != null) _drawAlignmentGuideNode!,
                      if (_drawGhostNode != null) _drawGhostNode!,
                      if (_drawIndicatorsNode != null) _drawIndicatorsNode!,
                      if (_profileFillNode != null) _profileFillNode!,
                      if (_profileBranchMarkersNode != null) _profileBranchMarkersNode!,
                      ..._sketchNodes.values,
                      ..._createPlaneNodes.values,
                      if (_hoverNode != null) _hoverNode!,
                      if (_selectedEdgesNode != null) _selectedEdgesNode!,
                      ..._ghostPolylineNodes,
                      if (_selectedVerticesNode != null) _selectedVerticesNode!,
                      if (_selectedActiveSketchEdgesNode != null) _selectedActiveSketchEdgesNode!,
                      if (_selectedActiveSketchVerticesNode != null) _selectedActiveSketchVerticesNode!,
                    ],
                    showTriad: widget.showTriad,
                  ),
                ),
              ),
            ),
            // Origin O3a: the Origin point and axes at world zero, a screen-constant size, over the scene.
            if (widget.sketchPlaneBasis == null &&
                (widget.hiddenOriginItems.length < 4 || originItemIdsOf(widget.selectedEntities).isNotEmpty))
              IgnorePointer(
                child: CustomPaint(
                  key: const ValueKey('origin-items'),
                  size: size,
                  painter: OriginItemsPainter(
                    geometry: originScreenGeometry(_camera.cameraFor(size), size, transform: widget.focusWorldTransformMatrix),
                    hidden: widget.hiddenOriginItems,
                    hovered: widget.selectionMode && _hoverHit != null ? originItemIdsOf([_hoverHit!.entity]) : const {},
                    selected: originItemIdsOf(widget.selectedEntities),
                  ),
                ),
              ),
            // Origin O4: the component in hand's Origin at its placement while a mate picker is open (D5).
            if (inHandOrigin != null)
              IgnorePointer(
                child: CustomPaint(
                  key: const ValueKey('in-hand-origin-items'),
                  size: size,
                  painter: OriginItemsPainter(
                    geometry: originScreenGeometry(_camera.cameraFor(size), size, transform: inHandOrigin.transform),
                    hovered: widget.selectionMode && _hoverHit != null
                        ? originItemIdsOf([_hoverHit!.entity], occurrenceId: inHandOrigin.path)
                        : const {},
                    selected: originItemIdsOf(widget.selectedEntities, occurrenceId: inHandOrigin.path),
                  ),
                ),
              ),
            if (planeHandles.isNotEmpty)
              IgnorePointer(
                child: CustomPaint(
                  key: const ValueKey('plane-handles'),
                  size: size,
                  painter: PlaneHandlesPainter(places: planeHandles, held: _planeResize?.handle),
                ),
              ),
            if (pivotMarkerScreen != null)
              IgnorePointer(
                child: CustomPaint(
                  key: const ValueKey('rotation-pivot-marker'),
                  size: size,
                  painter: PivotMarkerPainter(
                    position: pivotMarkerScreen,
                    color: Theme.of(context).colorScheme.primary,
                  ),
                ),
              ),
            // top-right, not top-left, so it doesn't collide with
            // PartScreen's feature-tree toolbar toggle button which lives
            // in that corner.
            if (widget.showResetViewButton)
              Positioned(
                top: 8,
                right: 8,
                child: IconButton.filled(
                  tooltip: 'Reset view',
                  icon: const SvgIcon('assets/icons/viewport/viewport_reset_view.svg'),
                  // A3: also auto-fits farClip to the current mesh's AABB.
                  onPressed: () => setState(_doRecentre),
                ),
              ),
            if (widget.showResetViewButton && widget.onVisibilityPressed != null)
              Positioned(
                top: 56,
                right: 8,
                child: IconButton.filled(
                  key: const ValueKey('viewport-visibility-button'),
                  tooltip: 'Visibility',
                  icon: Badge(isLabelVisible: widget.anythingHidden, smallSize: 8, child: const Icon(Icons.visibility_outlined)),
                  onPressed: widget.onVisibilityPressed,
                ),
              ),
            // P41 (on-device feedback: "the cursor goes behind dimensions
            // and constraint glyphs and I can't grab them or pick a ghost
            // dimension"): moved ahead of both cursor crosshairs below (was
            // the very last child, drawing on top of and visually
            // swallowing them) - the crosshair itself is IgnorePointer'd
            // regardless of draw order, so this reordering only changes who
            // paints on top, never who receives a tap.
            if (_placedDots.isNotEmpty)
              IgnorePointer(
                child: CustomPaint(
                  key: const ValueKey('viewport-dots'),
                  size: size,
                  painter: ViewportDotsPainter(
                    placed: _placedDots,
                    under: _dotUnderCursor,
                    colour: const Color(0xFF1565C0),
                    warning: const Color(0xFFD84315),
                  ),
                ),
              ),
            if (widget.loftSeamHandles.any((h) => h != null) && widget.onLoftSeamChanged != null)
              LoftSeamOverlay(
                camera: _camera.cameraFor(size),
                viewportSize: size,
                focusTransform: widget.focusWorldTransformMatrix,
                handles: widget.loftSeamHandles,
                onSeamChanged: widget.onLoftSeamChanged!,
              ),
            if (widget.sketchPlaneBasis != null && widget.constraintOverlayItems.isNotEmpty)
              ConstraintOverlay(
                camera: _camera.cameraFor(size),
                viewportSize: size,
                basis: widget.sketchPlaneBasis!,
                items: widget.constraintOverlayItems,
                focusTransform: widget.focusWorldTransformMatrix,
              ),
            // P44b (on-device feedback: "when I click a ghost dimension to
            // set its value, nothing happens"): the embedded view never had
            // any widget rendering an active ghost's value-entry box at all
            // - resolves the same live anchor [_commitDrawCursor]'s own
            // hit-test uses, then hands off to the caller's own builder
            // (see [PartViewport.activeConstraintOverlayItemBuilder]'s own
            // doc comment for why this stays a builder rather than a
            // hardcoded `SketchController`-aware widget here).
            if (widget.sketchPlaneBasis != null &&
                widget.activeConstraintOverlayItemId != null &&
                widget.activeConstraintOverlayItemBuilder != null)
              Builder(builder: (context) {
                ConstraintOverlayItem? item;
                for (final candidate in widget.constraintOverlayItems) {
                  if (candidate.constraintId == widget.activeConstraintOverlayItemId) {
                    item = candidate;
                    break;
                  }
                }
                if (item == null) return const SizedBox.shrink();
                final anchor = constraintOverlayItemLabelCenter(
                  _camera.cameraFor(size),
                  size,
                  widget.sketchPlaneBasis!,
                  item,
                  focusTransform: widget.focusWorldTransformMatrix,
                );
                if (anchor == null) return const SizedBox.shrink();
                return widget.activeConstraintOverlayItemBuilder!(anchor);
              }),
            if (space != null)
              IgnorePointer(
                child: RepaintBoundary(
                  child: ListenableBuilder(
                    listenable: space.changes,
                    builder: (context, _) => CustomPaint(size: size, painter: space.painter),
                  ),
                ),
              ),
            // Desktop input D1: not for a mouse - the system cursor is
            // already there, and the hover pre-highlight shows what's under
            // it (see [_lastPointerKind]).
            if (widget.selectionMode && _displayCursorPosition != null && !_mouseDriven)
              IgnorePointer(
                // Its own layer: a cursor move repaints this and leaves the scene's picture alone (see [_cursorMoves]).
                child: RepaintBoundary(
                  child: CustomPaint(
                    size: size,
                    painter: _CursorCrosshairPainter(
                      position: () => _displayCursorPosition,
                      moves: _cursorMoves,
                      hasHover: _hoverHit != null,
                    ),
                  ),
                ),
              ),
            // P25: the marquee's own screen-space rectangle outline, live
            // while dragging - mirrors `sketch_canvas.dart`'s own marquee
            // rendering (minus its decorative swell-and-pop long-press
            // circle, which is cosmetic, not functional).
            if (_marqueeActive && _marqueeDownScreen != null && _marqueeCurrentScreen != null)
              IgnorePointer(
                child: CustomPaint(
                  size: size,
                  painter: _MarqueeRectPainter(
                    crossing: _marqueeCrossing,
                    corner1: _marqueeDownScreen!,
                    corner2: _marqueeCurrentScreen!,
                  ),
                ),
              ),
            // P16: mirrors the selectionMode crosshair above - hasHover
            // (via _drawCursorWorldHit) previews whether a tap right now
            // would actually resolve to a point on the sketch plane. P20
            // follow-up: green instead of selection's blue while hovering -
            // mirrors `sketch_canvas.dart`'s own mode-tinted crosshair
            // (green for SketchMode.draw, red for select - only the
            // "hovering something valid" shade differs between the two
            // modes here, not the neutral/no-hover white). P30: the caller
            // can override this green default (see
            // [PartViewport.drawCursorHoverColor]'s own doc comment - Trim/
            // Extend now shares this same crosshair but with 2D's own
            // red-for-non-draw tint instead).
            // Desktop input D1: likewise skipped for a mouse (the system
            // crosshair, [_viewportMouseCursor], takes its place).
            if (widget.drawCursorMode && _displayCursorPosition != null && !widget.suppressDrawCursor && !_mouseDriven)
              IgnorePointer(
                child: CustomPaint(
                  size: size,
                  painter: _CursorCrosshairPainter(
                    position: () => _displayCursorPosition,
                    hasHover: _drawCursorWorldHit != null,
                    hoverColor: widget.drawCursorHoverColor ?? const Color(0xFF4CAF50),
                  ),
                ),
              ),
            // On-device feedback: rendered as part of this State's own
            // build (not an external overlay driven by a stale snapshot -
            // see [PartViewport.sketchOrientationBasis]'s own doc comment)
            // so it repaints with a fresh [_camera]/[size] on every
            // orbit/pan/zoom this State already triggers a rebuild for.
            if (widget.sketchOrientationBasis != null)
              Positioned.fill(
                child: SketchOrientationIndicator(
                  camera: _camera.cameraFor(size),
                  viewportSize: size,
                  basis: widget.sketchOrientationBasis!,
                  focusTransform: widget.focusWorldTransformMatrix,
                ),
              ),
            if (ViewPreferences.debugShowCameraOrientation)
              DebugCameraOrientationOverlay(camera: _camera.cameraFor(size)),
            if (ControlsPreferences.showInputDebug)
              const Positioned(left: 8, bottom: 8, child: InputDebugOverlay()),
          ],
        );
      },
    ));
  }

  // A4: wrapper for the scroll-wheel signal event. The orbit handler body
  // (_handlePointerSignal) is unchanged; the wrapper exists so orthographic-
  // specific behaviour (e.g. adjusting ortho scale without moving the
  // camera) could be added here without touching the orbit body - not yet
  // needed, since scroll-wheel zoom still just changes OrbitCamera.distance
  // either way, and orthographicCameraFor derives its half-height from that
  // same distance every rebuild.
  void _onPointerSignal(PointerSignalEvent event) {
    _handlePointerSignal(event);
    // C3: a scroll-wheel zoom moves the camera - resync the edge overlay's
    // towards-camera bias (see [_syncEdgesNode]).
    setState(_resyncCameraDependentOverlays);
  }
}

/// Stage 23 Item 2: the persistent selection-mode cursor - a simple
/// screen-space crosshair, mirroring [SketchCanvas]'s own cursor look.
/// [hasHover] swaps it to the "selected" colour when something's under it,
/// the same colour [PartViewportState._selectedColor] uses, so the cursor
/// itself previews what a tap (Fix 4) is about to commit.
class _CursorCrosshairPainter extends CustomPainter {
  /// Read when painting, so a move ([moves]) needs a repaint and no rebuild.
  final Offset? Function() position;
  final bool hasHover;

  /// P20 follow-up: the colour while [hasHover] is true - defaults to
  /// selection's own blue; [PartViewportState.build]'s draw-cursor crosshair
  /// passes green instead, mirroring `sketch_canvas.dart`'s own mode-tinted
  /// cursor (see that call site's own doc comment).
  final Color hoverColor;

  _CursorCrosshairPainter({
    required this.position,
    required this.hasHover,
    this.hoverColor = const Color(0xFF2196F3),
    Listenable? moves,
  }) : super(repaint: moves);

  static const double _armLength = 12;

  @override
  void paint(Canvas canvas, Size size) {
    final position = this.position();
    if (position == null) return;
    final h = Offset(_armLength, 0);
    final v = Offset(0, _armLength);
    // Dark outline drawn first for visibility on light backgrounds.
    final outlinePaint = Paint()
      ..color = const Color(0xCC000000)
      ..strokeWidth = 2.5
      ..strokeCap = StrokeCap.square;
    canvas.drawLine(position - h, position + h, outlinePaint);
    canvas.drawLine(position - v, position + v, outlinePaint);
    // Coloured inner stroke on top.
    final innerPaint = Paint()
      ..color = hasHover ? hoverColor : const Color(0xFFFFFFFF)
      ..strokeWidth = 1.25;
    canvas.drawLine(position - h, position + h, innerPaint);
    canvas.drawLine(position - v, position + v, innerPaint);
  }

  @override
  bool shouldRepaint(covariant _CursorCrosshairPainter oldDelegate) => true;
}

/// On-device feedback ("make the origin an asterisk the same colour as the
/// other points" - through several follow-ups, ending in "it should look
/// the same independent of the zoom level"): the Sketch origin's own
/// marker, drawn as a plain screen-space overlay exactly the way
/// [_CursorCrosshairPainter] above already draws the draw/select cursor -
/// not real 3D-embedded geometry (see [SketchGeometry3D.originPointId]'s
/// own doc comment for why a marker built from real geometry could never
/// look the same at every zoom level). Same "dark outline + light inner
/// stroke" technique and the same stroke weights as
/// [_CursorCrosshairPainter] (contrast against any background, "thin
/// pencil width arms" per on-device feedback), just 3 crossing arms (6
/// rays) instead of a plain "+", and shorter than the cursor's own arms -
/// also per on-device feedback ("shorter than the cursor's") - since the
/// origin is a static landmark, not an interactive cursor, and doesn't need
/// to read as prominently.
class _OriginMarkerPainter extends CustomPainter {
  final Offset position;

  const _OriginMarkerPainter({required this.position});

  // On-device feedback ("scale it down to 2/3 of it's current size and
  // weight"): both the arm length and the stroke widths below scaled by
  // 2/3 from their previous values (7, 2.5, 1.25).
  static const double _armLength = 7 * 2 / 3;
  static const double _sqrt3Over2 = 0.8660254037844386;
  static const List<Offset> _armDirections = [
    Offset(1, 0),
    Offset(0.5, _sqrt3Over2),
    Offset(-0.5, _sqrt3Over2),
  ];

  @override
  void paint(Canvas canvas, Size size) {
    final outlinePaint = Paint()
      ..color = const Color(0xCC000000)
      ..strokeWidth = 2.5 * 2 / 3
      ..strokeCap = StrokeCap.square;
    final innerPaint = Paint()
      ..color = const Color(0xFFFFFFFF)
      ..strokeWidth = 1.25 * 2 / 3;
    // Every arm's outline drawn first, then every inner stroke on top -
    // same draw order [_CursorCrosshairPainter] uses per-axis, just across
    // 3 arms instead of 2.
    for (final direction in _armDirections) {
      final delta = direction * _armLength;
      canvas.drawLine(position - delta, position + delta, outlinePaint);
    }
    for (final direction in _armDirections) {
      final delta = direction * _armLength;
      canvas.drawLine(position - delta, position + delta, innerPaint);
    }
  }

  @override
  bool shouldRepaint(covariant _OriginMarkerPainter oldDelegate) => oldDelegate.position != position;
}

/// P25 (2D-sketcher feature parity): the marquee gesture's own live
/// screen-space rectangle outline - a plain translucent-fill, solid-border
/// rect between [corner1]/[corner2] (whichever order), mirroring
/// `sketch_canvas.dart`'s own marquee look closely enough to read as "the
/// same feature", without replicating its decorative swell-and-pop
/// long-press circle (cosmetic, not functional).
class _MarqueeRectPainter extends CustomPainter {
  final Offset corner1;
  final Offset corner2;

  /// Desktop input D2: a crossing box (mouse, right to left) is green.
  final bool crossing;

  const _MarqueeRectPainter({required this.corner1, required this.corner2, this.crossing = false});

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Rect.fromPoints(corner1, corner2);
    final colour = crossing ? kCrossingBoxColor : const Color(0xFF2196F3);
    canvas.drawRect(rect, Paint()..color = colour.withValues(alpha: 0.2));
    canvas.drawRect(
      rect,
      Paint()
        ..color = colour
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );
  }

  @override
  bool shouldRepaint(covariant _MarqueeRectPainter oldDelegate) =>
      oldDelegate.corner1 != corner1 || oldDelegate.corner2 != corner2 || oldDelegate.crossing != crossing;
}

/// On-device feedback ("put [the origin marker] behind the cursor, dynamic
/// highlighting and sketch entities"): no longer paints its own opaque
/// background - that used to be this class's very first drawing operation,
/// which would have permanently hidden anything placed behind it in the
/// Stack (the origin marker's whole point is to show through in empty
/// background areas while real scene content still covers it - an opaque
/// fill drawn *inside* this same [paint] call can't be sandwiched between
/// a widget behind it and the scene content in front of it). The background
/// is now `PartViewportState.build`'s own separate `ColoredBox` Stack child,
/// painted before the origin marker; [scene.render] itself only ever draws
/// pixels for actual scene content (bodies, Sketch geometry, hover/selection
/// highlights) and leaves everything else transparent, letting whatever's
/// behind this [CustomPaint] - the background, and the origin marker
/// sandwiched in front of it - show through unless real content covers it.
class _ScenePainter extends CustomPainter {
  final Scene scene;
  final OrbitCamera camera;
  final Size size;

  /// Every [Node] (reference planes, Sketch geometry) whose [Mesh] may
  /// contain a [PolylineGeometry] primitive - each such primitive's
  /// camera-facing strip must be rebuilt via `updateForCamera` every frame
  /// before [Scene.render], per [PolylineGeometry]'s own contract.
  final List<Node> polylineCarryingNodes;

  /// Runs with the canvas size right before [Scene.render]: per-frame, build-free updates (the default planes' size, the batched edges' width).
  final void Function(Size canvasSize)? beforeRender;

  /// See [PartViewport.showTriad].
  final bool showTriad;

  /// `paint` runs every frame, so this guards [paint]'s diagnostic logging to
  /// fire only once - the first call already proves `scene.render` (the
  /// flutter_scene GPU call) didn't hang, which is all the logging is for.
  static bool _loggedFirstPaint = false;

  _ScenePainter({
    required this.scene,
    required this.camera,
    required this.size,
    this.beforeRender,
    this.polylineCarryingNodes = const [],
    this.showTriad = true,
  });

  /// Distance of the triad's center from each edge of the viewport - large
  /// enough that its arms (see [paintTriad]'s `armLength`) and axis labels
  /// never clip against the corner ([triadCornerFor]).
  static const double _triadMargin = 44;

  @override
  void paint(Canvas canvas, Size canvasSize) {
    final isFirstPaint = !_loggedFirstPaint;
    if (isFirstPaint) {
      _loggedFirstPaint = true;
      debugPrint('[PartViewport] _ScenePainter.paint: first frame, calling scene.render()...');
    }
    final perspectiveCamera = camera.cameraFor(size);
    // Child nodes too: the sketch outline primitives live in a child of the sketch node.
    void updatePolylines(Node node) {
      for (final primitive in node.mesh?.primitives ?? const []) {
        final geometry = primitive.geometry;
        if (geometry is PolylineGeometry) {
          geometry.updateForCamera(perspectiveCamera, canvasSize);
        }
      }
      for (final child in node.children) {
        updatePolylines(child);
      }
    }

    polylineCarryingNodes.forEach(updatePolylines);
    beforeRender?.call(canvasSize);
    scene.render(perspectiveCamera, canvas, viewport: Offset.zero & canvasSize);
    if (isFirstPaint) {
      debugPrint('[PartViewport] _ScenePainter.paint: first frame, scene.render() returned');
    }
    // Bottom-left, per the project brief's own stated preference - drawn last so it stays on top of the rendered scene. Not
    // painted while a tool panel covers that corner ([showTriad], Origin O3a D3).
    if (showTriad) {
      paintTriad(canvas, triadCornerFor(canvasSize, margin: _triadMargin), triadAxes(perspectiveCamera));
    }
  }

  @override
  bool shouldRepaint(covariant _ScenePainter oldDelegate) => true;
}

/// Desktop input D3: SOLIDWORKS' standard views - see
/// [PartViewportState.animateToStandardView].
enum StandardView {
  front,
  back,
  left,
  right,
  top,
  bottom,
  isometric;

  /// Where the eye is, looking at the origin (unused for [isometric]).
  vm.Vector3 get eye => switch (this) {
        StandardView.front => vm.Vector3(0, 0, 1),
        StandardView.back => vm.Vector3(0, 0, -1),
        StandardView.left => vm.Vector3(-1, 0, 0),
        StandardView.right => vm.Vector3(1, 0, 0),
        StandardView.top => vm.Vector3(0, 1, 0),
        StandardView.bottom => vm.Vector3(0, -1, 0),
        StandardView.isometric => vm.Vector3(1, 1, 1),
      };

  /// Which way is up on screen.
  vm.Vector3 get up => switch (this) {
        StandardView.top => vm.Vector3(0, 0, -1),
        StandardView.bottom => vm.Vector3(0, 0, 1),
        _ => vm.Vector3(0, 1, 0),
      };
}

/// A2: one cached edge geometry (null when the body has no edge segments left, e.g. clipped away by a section).
class _EdgeGeom {
  _EdgeGeom({required this.geometry, required this.localCentre, required this.segmentCount});

  final LineSegmentsGeometry? geometry;
  final vm.Vector3 localCentre;
  final int segmentCount;
}

/// One batched edge node and what [PartViewportState._updateBatchedEdges] needs each frame.
class _EdgeEntry {
  _EdgeEntry({
    required this.node,
    required this.geometry,
    required this.base,
    required this.worldCentre,
    required this.segmentCount,
    required this.biased,
    required this.instances,
    this.ghost = false,
  });

  final Node node;
  final LineSegmentsGeometry geometry;

  /// The node's transform without the depth offset.
  final vm.Matrix4 base;
  final vm.Vector3 worldCentre;
  final int segmentCount;

  /// Whether the towards-camera depth offset applies (`shadedWithEdges`).
  final bool biased;

  /// Placed-instance edges (true) or the root Part's own (false).
  final bool instances;

  /// The outline of a hidden selection ([PartViewportState._ghostNodes]): it comes and goes with the selection, not with the edges.
  final bool ghost;
}

/// One mesh's ghost: its faces and its edges, both in the mesh's own space.
class _GhostGeom {
  _GhostGeom({required this.faces, required this.edges});

  final UnskinnedGeometry? faces;
  final _EdgeGeom edges;
}
