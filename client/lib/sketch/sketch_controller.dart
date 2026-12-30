import 'dart:async';
import 'dart:convert' show jsonEncode;
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show Offset, Rect, Size;

import '../api/dimension_label_placement.dart';
import '../api/sketch_api_client.dart';
import '../viewport3d/mouse_navigation.dart' show SelectClick;
import '../viewport3d/selection_hit_test.dart' show kSketchMidpointIdPrefix;
import 'dimension_text.dart';
import 'dimension_types.dart';
import 'dof_analysis.dart';
import 'angle_rays.dart';
import 'label_drag_resolver.dart';
import 'marquee_selection.dart';
import 'offset_chain_sides.dart';
import 'offset_preferences.dart';
import 'projector/sketch_drag_stats.dart';
import 'projector/sketch_projector.dart';
import 'pattern_mirror_expansion.dart';
import 'point_merge_rule.dart';
import 'view_transform.dart';

/// Returns [candidate] unchanged if it is within [canvasSize] bounds.
/// If [candidate] has escaped bounds in any direction, returns the canvas
/// centre. Does NOT clamp to edge - escaped means snap to centre, per
/// Prompt B item B0: edge-clamping makes the cursor visibly "stick" at the
/// boundary during a fast pan, which feels broken, while snapping to centre
/// makes the escape obvious and immediately recoverable. A point exactly on
/// the boundary (dx == 0, dx == canvasSize.width, ...) counts as in-bounds.
Offset clampCursorToCanvas(Offset candidate, Size canvasSize) {
  if (candidate.dx < 0 ||
      candidate.dx > canvasSize.width ||
      candidate.dy < 0 ||
      candidate.dy > canvasSize.height) {
    return Offset(canvasSize.width / 2, canvasSize.height / 2);
  }
  return candidate;
}

class SketchPointView {
  final String id;
  final double x;
  final double y;

  const SketchPointView({required this.id, required this.x, required this.y});
}

/// What one Convert Entities call made in the local picture (bug report 2026-11-18 part C3): the entities in the order they were made, and the Points
/// that were new (not already in the sketch), so ONE undo step can delete all of it ([SketchController._undoConvertMade]).
class _ConvertMade {
  final List<(_ConvertKind, String)> entities = [];
  final List<String> newPointIds = [];

  bool get isEmpty => entities.isEmpty && newPointIds.isEmpty;

  void absorb(_ConvertMade other) {
    entities.addAll(other.entities);
    newPointIds.addAll(other.newPointIds);
  }
}

enum _ConvertKind { line, arc, circle, ellipse, ellipseArc, spline }

class SketchLineView {
  final String id;
  final String startPointId;
  final String endPointId;
  final bool construction;

  const SketchLineView({
    required this.id,
    required this.startPointId,
    required this.endPointId,
    this.construction = false,
  });
}

class SketchCircleView {
  final String id;
  final String centerPointId;
  final String radiusPointId;
  final bool construction;

  /// `[north, east, south, west]` - see the backend's
  /// `Circle.cardinal_point_ids` docstring for how each is solver-locked.
  /// Real, independently selectable/draggable Points, same as
  /// [radiusPointId] - added so a Circle has usable snap/pick targets
  /// beyond the single arbitrary [radiusPointId], always aligned to the
  /// sketch's own global axes regardless of where [radiusPointId] sits.
  final List<String> cardinalPointIds;

  const SketchCircleView({
    required this.id,
    required this.centerPointId,
    required this.radiusPointId,
    this.construction = false,
    this.cardinalPointIds = const [],
  });
}

class SketchArcView {
  final String id;
  final String centerPointId;
  final String startPointId;
  final String endPointId;
  final bool construction;

  const SketchArcView({
    required this.id,
    required this.centerPointId,
    required this.startPointId,
    required this.endPointId,
    this.construction = false,
  });
}

/// Sketcher-roadmap Phase 7 (2D Pattern): the client's own local record of a
/// `SketchPatternInstance` (`app.sketch.models`) - lightweight, mirrors the
/// backend dataclass field-for-field. Unlike [SketchLineView]/
/// [SketchCircleView]/etc., this never has geometry of its own directly -
/// [SketchController.patternMirrorGhosts] computes its derived Line/Circle/
/// Arc copies fresh, on every access, from [SketchController.points]/
/// [lines]/[circles]/[arcs]' own *current* state (the exact same "no
/// caching, re-derive from current source geometry" contract the backend's
/// own `Sketch.expand_pattern_and_mirror_instances` follows).
class SketchPatternInstanceView {
  final String id;
  final List<String> sourceEntityIds;
  final String? directionLineId;
  final String? directionFixedAxis;
  final int count1;
  final double spacing1;
  final bool reverse1;
  // On-device feedback ("allow pattern in two directions, check body
  // pattern tool for UX") - mirrors direction1/count1/spacing1/reverse1
  // above; direction2Line/FixedAxis both null and count2 == 1 means "no
  // second direction", the same inert-when-unset shape the backend's own
  // SketchPatternInstance.direction_2 already uses.
  final String? direction2LineId;
  final String? direction2FixedAxis;
  final int count2;
  final double spacing2;
  final bool reverse2;

  const SketchPatternInstanceView({
    required this.id,
    required this.sourceEntityIds,
    this.directionLineId,
    this.directionFixedAxis,
    required this.count1,
    required this.spacing1,
    this.reverse1 = false,
    this.direction2LineId,
    this.direction2FixedAxis,
    this.count2 = 1,
    this.spacing2 = 0.0,
    this.reverse2 = false,
  });
}

/// `SketchPatternInstanceView`'s Mirror-shaped sibling - see that class's
/// own doc comment.
class SketchMirrorInstanceView {
  final String id;
  final List<String> sourceEntityIds;
  final String mirrorLineId;

  const SketchMirrorInstanceView({required this.id, required this.sourceEntityIds, required this.mirrorLineId});
}

/// A regular Polygon - see the backend's `app.sketch.models.Polygon`
/// docstring for how [vertexPointIds]/[lineIds] are ordered and what the
/// solver constraint chain underneath them does. Bug fix (sketcher-roadmap
/// feedback round): the Polygon tool used to be a client-only shortcut with
/// no backend entity of its own (see the old `PlacedPolygon`'s doc comment,
/// which this replaces) - a real, persisted, single-atomic-call entity now
/// backs it, the same as Arc/Ellipse, letting [SketchController.
/// createPolygonReferenceCircles] survive a fresh sketch reload (not just
/// the same session) and letting a vertex drag be reliably recognized as one
/// (see [beginPointDrag]).
class SketchPolygonView {
  final String id;
  final String centerPointId;
  final List<String> vertexPointIds;
  final List<String> lineIds;

  /// One real construction Line per vertex (center to that vertex) - never
  /// user-facing (see [isImplicitPolygonEdgeTie]'s own doc comment for how
  /// this and [lineIds] both funnel into hiding the same class of implicit-
  /// structure labels). See the backend's `app.sketch.models.Polygon.
  /// radial_line_ids` doc comment for why these exist at all.
  final List<String> radialLineIds;
  final int sides;
  final bool construction;

  /// On-device feedback ("the 2 construction circles should be drawn and
  /// visible to the user to dimension and use in the sketch") - null
  /// unless this Polygon was placed with
  /// [SketchController.createPolygonReferenceCircles] on (see that
  /// getter's own doc comment). Real ids into [SketchController.circles],
  /// not just a paint-only preview.
  final String? circumscribedCircleId;
  final String? inscribedCircleId;

  /// The constraints that only hold this Polygon's regular shape (see
  /// `PolygonDto.structuralConstraintIds`). Anything else touching it is a
  /// user constraint - see [SketchController._polygonHasUserConstraints].
  final Set<String> structuralConstraintIds;

  const SketchPolygonView({
    required this.id,
    required this.centerPointId,
    required this.vertexPointIds,
    required this.lineIds,
    required this.radialLineIds,
    required this.sides,
    this.construction = false,
    this.circumscribedCircleId,
    this.inscribedCircleId,
    this.structuralConstraintIds = const {},
  });
}

/// Client-side mirror of the backend's `Slot` entity (see that class's own
/// docstring) - real, persisted geometry now, not a client-only shortcut
/// composed from ~8 sequential API calls (see the old `_clickSlotTool`'s
/// own doc comment, which this replaces). Lets a corner drag be reliably
/// recognized as belonging to a Slot (see [SketchController.
/// _intactSlotForPoint]) the same way [SketchPolygonView] already lets a
/// vertex drag be recognized as belonging to a Polygon.
class SketchSlotView {
  final String id;
  final String center1PointId;
  final String center2PointId;
  final String centerlineId;
  final String arc1Id;
  final String arc2Id;
  final String line1Id;
  final String line2Id;
  final String aPointId;
  final String bPointId;
  final String cPointId;
  final String dPointId;
  final bool construction;

  /// [SlotDto.chord1Id]/[SlotDto.chord2Id]: the construction chords a to b and c to d, null from a backend
  /// older than DOF plan part 4d.
  final String? chord1Id;
  final String? chord2Id;

  /// Every Line the Slot owns: the centreline, both sides and whichever chords it has.
  List<String>? get chordIds => chord1Id == null || chord2Id == null ? null : [chord1Id!, chord2Id!];

  Set<String> get ownLineIds => {centerlineId, line1Id, line2Id, if (chord1Id != null) chord1Id!, if (chord2Id != null) chord2Id!};

  const SketchSlotView({
    required this.id,
    required this.center1PointId,
    required this.center2PointId,
    required this.centerlineId,
    required this.arc1Id,
    required this.arc2Id,
    required this.line1Id,
    required this.line2Id,
    required this.aPointId,
    required this.bPointId,
    required this.cPointId,
    required this.dPointId,
    this.construction = false,
    this.chord1Id,
    this.chord2Id,
  });
}

/// Client-side mirror of the backend's `Rectangle` entity (see that
/// class's own docstring) - real, persisted geometry now, not a client-
/// only shortcut composed from up to 10 sequential API calls (see the old
/// `SketchController._buildRectangle`'s own doc comment, which this
/// replaces). Lets a corner drag be reliably recognized as belonging to a
/// Rectangle (see [SketchController._intactRectangleForPoint]) the same
/// way [SketchPolygonView]/[SketchSlotView] already let a vertex/corner
/// drag be recognized as belonging to a Polygon/Slot.
///
/// Unlike Polygon/Slot/Circle/Arc/Ellipse, a Rectangle is not
/// independently tap-selectable (no `SelectionKind.rectangle`) - only its
/// own corner Points/edge Lines are, same as Polygon/Slot always were
/// before/after their own promotion to a real entity. This is purely a
/// bookkeeping/atomicity + closed-form-drag construct.
class SketchRectangleView {
  final String id;
  final List<String> cornerPointIds;
  final List<String> lineIds;
  final bool axisAligned;
  final String? centerPointId;
  final String? diagonalLineId;
  final String? diagonal2LineId;
  final bool construction;

  const SketchRectangleView({
    required this.id,
    required this.cornerPointIds,
    required this.lineIds,
    required this.axisAligned,
    this.centerPointId,
    this.diagonalLineId,
    this.diagonal2LineId,
    this.construction = false,
  });
}

class SketchEllipseView {
  final String id;
  final String centerPointId;
  final String majorPointId;
  final String majorPointNegId;
  final String minorPointId;
  final String minorPointNegId;
  final String majorAxisLineId;
  final String minorAxisLineId;
  final double minorRadius;
  final bool construction;

  const SketchEllipseView({
    required this.id,
    required this.centerPointId,
    required this.majorPointId,
    required this.majorPointNegId,
    required this.minorPointId,
    required this.minorPointNegId,
    required this.majorAxisLineId,
    required this.minorAxisLineId,
    required this.minorRadius,
    this.construction = false,
  });
}

/// A partial ellipse - the elliptical analogue of [SketchArcView], layered
/// onto an ellipse's own shape the same way [SketchEllipseView] layers
/// onto [SketchCircleView]. See the backend's `app.sketch.models.
/// EllipseArc` docstring for why there's no majorPointNegId/
/// minorPointNegId pair here (unlike [SketchEllipseView]).
class SketchEllipseArcView {
  final String id;
  final String centerPointId;
  final String majorPointId;
  final String minorPointId;
  final String startPointId;
  final String endPointId;
  final String majorAxisLineId;
  final String minorAxisLineId;
  final double minorRadius;
  final bool construction;

  const SketchEllipseArcView({
    required this.id,
    required this.centerPointId,
    required this.majorPointId,
    required this.minorPointId,
    required this.startPointId,
    required this.endPointId,
    required this.majorAxisLineId,
    required this.minorAxisLineId,
    required this.minorRadius,
    this.construction = false,
  });
}

class SketchSplineView {
  final String id;
  final List<String> throughPointIds;
  final List<String> controlPointIds;
  final bool construction;

  const SketchSplineView({
    required this.id,
    required this.throughPointIds,
    required this.controlPointIds,
    this.construction = false,
  });

  /// Every cubic segment's 4 defining Point ids (start, control 1,
  /// control 2, end), in order - the client-side mirror of the backend's
  /// `Spline.segments()`, used identically by rendering/hit-testing/drag.
  List<(String, String, String, String)> segments() => [
        for (var i = 0; i < throughPointIds.length - 1; i++)
          (
            throughPointIds[i],
            controlPointIds[2 * i],
            controlPointIds[2 * i + 1],
            throughPointIds[i + 1],
          ),
      ];
}

/// One glyph contour's outer/hole boundaries, cached as `(dx, dy)` offsets
/// from the owning Text's anchor Point *at the time the preview was
/// fetched* - not absolute sketch-space points. Kept anchor-relative
/// (rather than baking in the anchor's position) so dragging the anchor
/// Point - which never touches the Text entity's own fields, only the
/// Point's `(x, y)` - repositions every contour for free on the very next
/// frame, with no re-fetch: [SketchController.textAbsoluteContours] just
/// adds the anchor's *current* position back on read.
/// P32 (2D-sketcher feature parity): [SketchController.constraintOverlayItems]'
/// own output - deliberately renderer-agnostic (sketch-local anchors, no
/// screen-space math at all), since [SketchController] is shared by both
/// the flat 2D canvas and the 3D-embedded Orbit View. A caller projects
/// each item's own anchor(s) to its own coordinate space (2D:
/// `transform.sketchToScreen`; 3D: `sketchPointToWorld` + `worldToScreen`)
/// and only then applies the shared screen-space dimension-line/arrowhead/
/// label-chip layout math itself - see `sketch_canvas.dart`'s own
/// `_paintDimensionOverlays` and its helpers for that math (the layout
/// this mirrors exactly), and `sketch_constraint_overlay.dart`
/// (`viewport3d`) for the 3D port of it. [labelOffset] carries the same
/// *pixel* semantics [SketchController.labelOffsetFor] always has -
/// applied after projection, not before.
sealed class ConstraintOverlayItem {
  final String constraintId;
  final bool selected;
  const ConstraintOverlayItem({required this.constraintId, required this.selected});
}

/// A bare relationship glyph (V/H/Coinc./∥/⟂/=/Collin.) or a value-only
/// label with no dimension line (Angle, Point-Line distance) - a simple
/// chip at the midpoint between [anchorA]/[anchorB]. [plainBlackText]
/// mirrors `sketch_canvas.dart`'s own `_drawDimensionLabel` parameter:
/// true for a numeric measurement (near-white chip, black text), false for
/// a bare relationship glyph (solid-color-fill chip, white text).
class ConstraintLabelItem extends ConstraintOverlayItem {
  final (double, double) anchorA;
  final (double, double) anchorB;
  final String text;
  final Offset labelOffset;
  final bool plainBlackText;

  const ConstraintLabelItem({
    required super.constraintId,
    required super.selected,
    required this.anchorA,
    required this.anchorB,
    required this.text,
    required this.labelOffset,
    required this.plainBlackText,
  });

  @override
  bool operator ==(Object other) =>
      other is ConstraintLabelItem &&
      other.constraintId == constraintId &&
      other.selected == selected &&
      other.anchorA == anchorA &&
      other.anchorB == anchorB &&
      other.text == text &&
      other.labelOffset == labelOffset &&
      other.plainBlackText == plainBlackText;

  @override
  int get hashCode => Object.hash(constraintId, selected, anchorA, anchorB, text, labelOffset, plainBlackText);
}

/// DIDSA-VR plan, phase 3: a persistent REFERENCE (driven) dimension, drawn as a bracketed value such as `(12.5)` at the middle of what it measures
/// ([anchorA]-[anchorB]); it never drives anything, so it has no dimension line to drag. [constraintId] is `reference:<id>` (never a real constraint id).
/// [SketchCanvas] draws the same label in the 2D view from [SketchController.referenceDimensionLabels]; keeping both renderings in step is why this is an
/// overlay item and not a one-off.
class ReferenceDimensionItem extends ConstraintOverlayItem {
  final (double, double) anchorA;
  final (double, double) anchorB;
  final String text;

  const ReferenceDimensionItem({
    required super.constraintId,
    required super.selected,
    required this.anchorA,
    required this.anchorB,
    required this.text,
  });

  @override
  bool operator ==(Object other) =>
      other is ReferenceDimensionItem &&
      other.constraintId == constraintId &&
      other.selected == selected &&
      other.anchorA == anchorA &&
      other.anchorB == anchorB &&
      other.text == text;

  @override
  int get hashCode => Object.hash(constraintId, selected, anchorA, anchorB, text);
}

/// A point-to-point (or Ellipse-axis) linear dimension - mirrors
/// `sketch_canvas.dart`'s own `_paintDistanceDimension`. [orientation] is
/// `DistanceConstraintDto.orientation` verbatim ('vertical'/'horizontal'/
/// null) - see that field's own doc comment for why a horizontal/vertical
/// dimension lays out along a fixed screen axis rather than along
/// [pointA]-[pointB]'s own direction.
class ConstraintLinearDimensionItem extends ConstraintOverlayItem {
  final (double, double) pointA;
  final (double, double) pointB;
  final String? orientation;
  final String text;
  final Offset labelOffset;

  /// Sketch-local perpendicular offset distance (see
  /// [SketchController.labelPlacementFor] (its `offset`)' own doc comment) - null
  /// until the user has dragged this dimension's label at least once, in
  /// which case the renderer prefers this over [labelOffset] for the
  /// `default:` (non axis-locked) orientation, since it stays put on the
  /// line as the 3D camera orbits where [labelOffset]'s raw screen pixels
  /// do not.
  final double? sketchLocalOffsetDistance;

  /// This dimension's own position along the dimension line itself (not the
  /// perpendicular offset, which [sketchLocalOffsetDistance] already covers)
  /// - [ConstraintLineDistanceDimensionItem.sketchLocalAlongOffset]'s exact
  /// sibling for this item type. Bug fix (on-device feedback: "the linear
  /// dimension only moves left/right" on a vertical dimension - it should
  /// also be able to slide up/down along its own line, matching the 2D flat
  /// canvas, which already supports this via its own unrestricted
  /// [labelOffset] since it has no camera to go stale against): null until
  /// the user has dragged the label along the line at least once, in which
  /// case the renderer prefers this over [labelOffset]'s raw-pixel dot
  /// product (never actually reachable via this view's own drag handling,
  /// same reasoning as [ConstraintLineDistanceDimensionItem]'s own field).
  final double? sketchLocalAlongOffset;

  const ConstraintLinearDimensionItem({
    required super.constraintId,
    required super.selected,
    required this.pointA,
    required this.pointB,
    required this.orientation,
    required this.text,
    required this.labelOffset,
    this.sketchLocalOffsetDistance,
    this.sketchLocalAlongOffset,
  });

  @override
  bool operator ==(Object other) =>
      other is ConstraintLinearDimensionItem &&
      other.constraintId == constraintId &&
      other.selected == selected &&
      other.pointA == pointA &&
      other.pointB == pointB &&
      other.orientation == orientation &&
      other.text == text &&
      other.labelOffset == labelOffset &&
      other.sketchLocalOffsetDistance == sketchLocalOffsetDistance &&
      other.sketchLocalAlongOffset == sketchLocalAlongOffset;

  @override
  int get hashCode => Object.hash(constraintId, selected, pointA, pointB, orientation, text, labelOffset,
      sketchLocalOffsetDistance, sketchLocalAlongOffset);
}

/// A Line-to-Line perpendicular-distance dimension - mirrors
/// `sketch_canvas.dart`'s own `_paintLineDistanceDimension`. Carries both
/// Lines' own endpoints (not just their midpoints) because the renderer
/// needs each Line's own direction to find the true perpendicular anchor
/// on Line 2 from Line 1's midpoint - see that method's own doc comment
/// for exactly why.
class ConstraintLineDistanceDimensionItem extends ConstraintOverlayItem {
  final (double, double) line1Start;
  final (double, double) line1End;
  final (double, double) line2Start;
  final (double, double) line2End;
  final String text;
  final Offset labelOffset;

  /// P52 follow-up (on-device feedback: "dimension fix is working on one
  /// end of a linear dimension, but the other side still slides") -
  /// [ConstraintLinearDimensionItem.sketchLocalOffsetDistance]'s own
  /// sibling for a Line-to-Line distance dimension, stored in the exact
  /// same [SketchController.labelPlacementFor] (its `offset`) map (keyed by
  /// [constraintId], which never collides between the two dimension
  /// kinds) - the P52 fix only ever touched [ConstraintLinearDimensionItem]
  /// (a point-to-point/length dimension), leaving this, genuinely
  /// different, dimension kind on the old camera-dependent raw-pixel
  /// [labelOffset] path.
  final double? sketchLocalOffsetDistance;

  /// Bug fix (on-device feedback: "the dimension...is restricted in
  /// movement. it moves left right. it can't be moved up down"): the
  /// dimension line's own perpendicular offset from the two Lines
  /// ([sketchLocalOffsetDistance]) only ever moved the label *along the two
  /// Lines' own shared direction* (e.g. left/right for two horizontal
  /// Lines) - the label's position *along the dimension line itself* (e.g.
  /// up/down, between/beyond the two Lines) fell back to
  /// [_dimensionLabelPlacement]'s raw-pixel [labelOffset] dot product,
  /// which - like every other camera-independent dimension kind's own
  /// "along" component in the 3D viewport - is never actually written by
  /// this view's own drag handling (only the specialised camera-independent
  /// siblings are), so it was permanently stuck wherever it started. A
  /// sketch-unit distance along the dimension line's own perpendicular
  /// direction (positive means the label sits beyond `midB`, i.e. further
  /// from Line 1 than Line 2), camera-independent by the same construction
  /// as [sketchLocalOffsetDistance].
  final double? sketchLocalAlongOffset;

  const ConstraintLineDistanceDimensionItem({
    required super.constraintId,
    required super.selected,
    required this.line1Start,
    required this.line1End,
    required this.line2Start,
    required this.line2End,
    required this.text,
    required this.labelOffset,
    this.sketchLocalOffsetDistance,
    this.sketchLocalAlongOffset,
  });

  @override
  bool operator ==(Object other) =>
      other is ConstraintLineDistanceDimensionItem &&
      other.constraintId == constraintId &&
      other.selected == selected &&
      other.line1Start == line1Start &&
      other.line1End == line1End &&
      other.line2Start == line2Start &&
      other.line2End == line2End &&
      other.text == text &&
      other.labelOffset == labelOffset &&
      other.sketchLocalOffsetDistance == sketchLocalOffsetDistance &&
      other.sketchLocalAlongOffset == sketchLocalAlongOffset;

  @override
  int get hashCode => Object.hash(
        constraintId,
        selected,
        line1Start,
        line1End,
        line2Start,
        line2End,
        text,
        labelOffset,
        sketchLocalOffsetDistance,
        sketchLocalAlongOffset,
      );
}

/// A radius/diameter dimension - mirrors `sketch_canvas.dart`'s own
/// `_paintRadiusDiameterDimension`/`_radialDimensionGeometry`. [rim] is only
/// ever used to derive the *default* leader angle (see
/// [defaultAngleOffsetDegrees]'s own doc comment) - "the leader otherwise
/// sweeps freely around [center] as the label moves, rather than staying
/// pinned to a fixed Point" is still exactly the intended UX, just no longer
/// driven by [labelOffset] (see that field's own doc comment for why). V1
/// scope: unlike the 2D canvas's own `_paintArcExtensionIfNeeded`, an Arc's
/// leader touching outside its own drawn sweep does not (yet) draw a dashed
/// extension arc - a deliberate, documented gap, not a missed case.
class ConstraintRadialDimensionItem extends ConstraintOverlayItem {
  final (double, double) center;
  final (double, double) rim;
  final double radius;
  final bool isDiameter;
  final String text;

  /// P44f bug fix (on-device feedback: "the arrow should remain at the
  /// same angular position when orbiting" - a dragged radial dimension's
  /// leader visibly drifted to a *different* point on the circle purely
  /// from orbiting the camera, never dragging again): this field used to
  /// carry the leader's own drag-chosen direction too (added to the
  /// default direction's screen-space endpoint before solving the touch
  /// point) - but a screen-pixel offset is camera-frame dependent, so
  /// re-interpreting the *same* stored pixels through a *different* camera
  /// orientation resolves to a different point on the circle. The leader's
  /// own angle now comes entirely from [defaultAngleOffsetDegrees] (a
  /// camera-independent, sketch-local quantity) instead - always
  /// [Offset.zero] for a radial item from every current caller (kept as a
  /// field, not removed, only so this subtype's shape still matches its
  /// sibling [ConstraintOverlayItem] types' own `labelOffset` convention).
  final Offset labelOffset;

  /// The leader's own angle around the circle, in degrees relative to
  /// [rim]'s own angle - see [_rotateSketchPointAroundCenter] (sketch_
  /// constraint_overlay.dart) for the sketch-local rotation this drives.
  /// Two distinct sources, by caller:
  /// - [SketchController.dimensionGhostOverlayItems]' diameter ghost sets
  ///   a fixed 50° *default* separation from its sibling radius ghost
  ///   (P47: "the two ghost dimensions need separation" - a fixed pixel
  ///   nudge barely registered against a large circle's own already-huge
  ///   radius-scaled leader; an angle scales with the circle automatically)
  ///   - only until the user actually drags either ghost.
  /// - Once dragged (either a ghost or a confirmed dimension),
  ///   [SketchController.labelPlacementFor] (its `angle`) wins instead - the
  ///   camera-independent value [labelOffset]'s own doc comment explains
  ///   the need for.
  final double defaultAngleOffsetDegrees;

  /// The leader's own sketch-unit distance beyond the circle's rim - see
  /// [SketchController.labelPlacementFor] (its `leg`)'s own doc comment.
  ///
  /// Bug fix (on-device feedback: "radius and diameter dimensions are
  /// locked a set distance from the arc or circle - I should be able to
  /// move them anywhere"): the P44f fix above made the leader's *angle*
  /// camera-independent but never gave the user any way to change how far
  /// out the label sits - every radial item's distance from the circle was
  /// a hardcoded screen-pixel constant (`_radialLegLength`,
  /// sketch_constraint_overlay.dart), so the label could only ever be
  /// rotated around the circle, never pushed closer or further. Null until
  /// the user has dragged this dimension's distance at least once, in which
  /// case the renderer prefers this (scaled by the same local
  /// pixels-per-sketch-unit ratio [_paintRadialDimension] already computes)
  /// over the old hardcoded constant.
  final double? sketchLocalLegLength;

  const ConstraintRadialDimensionItem({
    required super.constraintId,
    required super.selected,
    required this.center,
    required this.rim,
    required this.radius,
    required this.isDiameter,
    required this.text,
    required this.labelOffset,
    this.defaultAngleOffsetDegrees = 0.0,
    this.sketchLocalLegLength,
  });

  @override
  bool operator ==(Object other) =>
      other is ConstraintRadialDimensionItem &&
      other.constraintId == constraintId &&
      other.selected == selected &&
      other.center == center &&
      other.rim == rim &&
      other.radius == radius &&
      other.isDiameter == isDiameter &&
      other.text == text &&
      other.labelOffset == labelOffset &&
      other.defaultAngleOffsetDegrees == defaultAngleOffsetDegrees &&
      other.sketchLocalLegLength == sketchLocalLegLength;

  @override
  int get hashCode => Object.hash(constraintId, selected, center, rim, radius, isDiameter, text, labelOffset,
      defaultAngleOffsetDegrees, sketchLocalLegLength);
}

/// An angle dimension between two Lines.
///
/// Bug fix (on-device feedback: "dimensions should match technical drawing
/// conventions" - an angle dimension used to be a plain floating text chip,
/// no arc/witness lines at all): carries both Lines' own raw endpoints
/// (not a precomputed vertex), mirroring [ConstraintLineDistanceDimensionItem]'s
/// own "store raw geometry, re-derive derived points at paint/drag time"
/// convention - `AngleConstraint` (backend/app/sketch/constraints.py) has no
/// vertex field of its own, since the two Lines need not share an endpoint;
/// the implied vertex (where their own infinite extensions intersect) is
/// solved fresh by `angleDimensionVertexAndRays`
/// (sketch_constraint_overlay.dart) rather than cached here.
/// A dimension of bug report 2026-11-18 part D, already laid out in sketch units by `dimension_types.dart` ([layout]): the 3D overlay
/// projects its strokes, extension lines, arrows and label, exactly as the flat canvas draws the same layout.
class ConstraintLaidOutDimensionItem extends ConstraintOverlayItem {
  final DimensionLayout layout;
  final String text;

  const ConstraintLaidOutDimensionItem({
    required super.constraintId,
    required super.selected,
    required this.layout,
    required this.text,
  });
}

class ConstraintAngleDimensionItem extends ConstraintOverlayItem {
  final (double, double) line1Start;
  final (double, double) line1End;
  final (double, double) line2Start;
  final (double, double) line2End;
  final String text;
  final Offset labelOffset;

  /// The arc's own sketch-unit radius (distance from the implied vertex) -
  /// see [SketchController.labelPlacementFor] (its `radius`)'s own doc comment. Unlike
  /// [ConstraintRadialDimensionItem.defaultAngleOffsetDegrees], this is a
  /// *distance*, not an angle: what the user actually drags for an angle
  /// dimension is how far out the arc sits, not a rotation.
  final double? sketchLocalArcRadius;

  /// The label's own position along the arc's chord (not the arc's radius,
  /// which [sketchLocalArcRadius] already covers) - [ConstraintLineDistance
  /// DimensionItem.sketchLocalAlongOffset]'s sibling for an angle dimension.
  /// Bug fix (same class as [ConstraintLinearDimensionItem.
  /// sketchLocalAlongOffset]'s own doc comment): null until the user has
  /// dragged the label off the chord's midpoint at least once.
  final double? sketchLocalAlongOffset;

  /// The constraint's value and saved quadrant, which pick the sector the arc is drawn in (`angle_rays.dart` [angleRays]). Both null
  /// for a ghost whose side the cursor has not chosen yet: the outward rays.
  final double? valueDegrees;
  final int? quadrant;

  const ConstraintAngleDimensionItem({
    required super.constraintId,
    required super.selected,
    required this.line1Start,
    required this.line1End,
    required this.line2Start,
    required this.line2End,
    required this.text,
    required this.labelOffset,
    this.sketchLocalArcRadius,
    this.sketchLocalAlongOffset,
    this.valueDegrees,
    this.quadrant,
  });

  @override
  bool operator ==(Object other) =>
      other is ConstraintAngleDimensionItem &&
      other.constraintId == constraintId &&
      other.selected == selected &&
      other.line1Start == line1Start &&
      other.line1End == line1End &&
      other.line2Start == line2Start &&
      other.line2End == line2End &&
      other.text == text &&
      other.labelOffset == labelOffset &&
      other.sketchLocalArcRadius == sketchLocalArcRadius &&
      other.sketchLocalAlongOffset == sketchLocalAlongOffset &&
      other.valueDegrees == valueDegrees &&
      other.quadrant == quadrant;

  @override
  int get hashCode => Object.hash(
        constraintId,
        selected,
        line1Start,
        line1End,
        line2Start,
        line2End,
        text,
        labelOffset,
        sketchLocalArcRadius,
        sketchLocalAlongOffset,
        valueDegrees,
        quadrant,
      );
}

class SketchTextContourOffsets {
  final List<(double, double)> outer;
  final List<List<(double, double)>> holes;

  const SketchTextContourOffsets({required this.outer, this.holes = const []});
}

/// A Text's outline and the box around its block, both as offsets from its anchor Point, so that a move of the anchor needs no new
/// answer from the server.
class SketchTextOutline {
  final List<SketchTextContourOffsets> contours;

  /// The block's four corners: bottom left, bottom right, top right, top left as the text reads (see [TextPreviewDto.box]).
  final List<(double, double)> box;

  const SketchTextOutline({required this.contours, this.box = const []});

  /// This outline with every point of it put through [f].
  SketchTextOutline map((double, double) Function((double, double)) f) => SketchTextOutline(
        contours: [
          for (final contour in contours)
            SketchTextContourOffsets(
              outer: [for (final p in contour.outer) f(p)],
              holes: [
                for (final hole in contour.holes) [for (final p in hole) f(p)],
              ],
            ),
        ],
        box: [for (final p in box) f(p)],
      );
}

class SketchTextView {
  final String id;
  final String anchorPointId;
  final TextFields fields;
  final bool construction;

  /// The saved Text as the server lays it out: null until the first [SketchController._refreshTextPreview] completes.
  final SketchTextOutline? outline;

  const SketchTextView({required this.id, required this.anchorPointId, required this.fields, this.construction = false, this.outline});

  factory SketchTextView.fromDto(TextDto dto, {SketchTextOutline? outline}) =>
      SketchTextView(id: dto.id, anchorPointId: dto.anchorPointId, fields: dto.fields, construction: dto.construction, outline: outline);

  SketchTextView copyWith({TextFields? fields, bool? construction, SketchTextOutline? outline}) => SketchTextView(
        id: id,
        anchorPointId: anchorPointId,
        fields: fields ?? this.fields,
        construction: construction ?? this.construction,
        outline: outline ?? this.outline,
      );

  String get content => fields.content;
  String get font => fields.font;
  double get size => fields.size;
  double get rotationDegrees => fields.rotationDegrees;
}

/// Which entity the next tap-to-place commits, while [SketchMode.draw] is
/// active. Selected via the FAB's "Sketch Entities" category. [point] is a
/// standalone, self-terminating placement (no chaining, no construction
/// method choice) - a single tap creates one Point and the tool is done.
enum SketchTool { line, circle, point, rectangle, arc, polygon, slot, ellipse, ellipseArc, spline, text }

/// How a tap-to-place Line is built while [SketchTool.line] is active -
/// chosen from [SketchConstructionMethodBar]. [endToEnd] is the original
/// chained start/end placement; [midpoint] instead takes the first tap as
/// the line's center and the second as one end, mirroring it to compute the
/// other end (see [SketchController._clickMidpointLineTool]).
enum LineConstructionMethod { endToEnd, midpoint }

/// Phase 6.1: which axis a Line-in-progress is currently snapped to, or
/// null when its angle is outside [SketchController.lineSnapAngleDegrees]
/// of both. Drives both the dashed ghost preview (snapped to the axis
/// rather than the raw cursor) and, on placement, which constraint (if
/// any) [SketchController._applyLineInference] auto-adds (folded into
/// [LineInferenceKind] alongside the newer inference kinds - see that
/// enum's own doc comment).
enum LineSnapAxis { horizontal, vertical }

/// Session N (auto-constraint inference round): every relation the Line
/// tool can now auto-apply from placement alone, live as you draw - not
/// just [LineSnapAxis]'s Horizontal/Vertical, but a segment drawn near-
/// parallel/perpendicular to an existing Line, or whose free end lands near
/// an existing Circle/Arc/Ellipse's curve. [horizontal]/[vertical] mirror
/// [LineSnapAxis] exactly (folded into this same enum so
/// [SketchController.activeLineInference] can report one unified "what
/// would placing right now auto-add" answer) - [LineSnapAxis] itself, and
/// every existing H/V code path, is untouched. [collinear] is [parallel]'s
/// own stricter sibling - a chain continuing straight from a Line it's
/// actually connected to, not just any matching-angle Line anywhere in the
/// sketch (see [SketchController._collinearInference]).
enum LineInferenceKind { horizontal, vertical, parallel, perpendicular, tangent, pointOnCurve, collinear }

/// One live auto-constraint candidate for the Line tool's in-progress
/// segment - see [SketchController._combinedLineInference], the
/// generalization of [SketchController._lineSnapAxis] this feature adds.
/// [target] is the existing entity being inferred against (null for
/// [LineInferenceKind.horizontal]/[LineInferenceKind.vertical], which - like
/// today's H/V snap - relate the segment to a fixed axis, not another
/// entity). [snappedX]/[snappedY] is where the free end is *drawn* by the
/// ghost preview and where [SketchController._lineEndTarget] creates the real
/// endpoint Point, so what is drawn and what is committed agree (the solver
/// still enforces the constraint afterward, see
/// [SketchController._applyLineInference]). [markerX]/[markerY] is a second, independent point - the most
/// meaningful spot to draw this candidate's own glyph (the exact tangent
/// point on a circle, the nearest point on a curve, an existing line's
/// midpoint) - equal to [snappedX]/[snappedY] for [pointOnCurve], distinct
/// for every other kind, and unused for [horizontal]/[vertical] (which
/// only ever recolor the ghost line itself, no separate glyph).
class LineInference {
  final LineInferenceKind kind;
  final SketchSelection? target;
  final double snappedX;
  final double snappedY;
  final double markerX;
  final double markerY;

  const LineInference({
    required this.kind,
    this.target,
    required this.snappedX,
    required this.snappedY,
    required this.markerX,
    required this.markerY,
  });
}

/// A dashed alignment guide: the cursor lines up horizontally or vertically with the existing Point at ([fromX], [fromY]), and the
/// guide runs from that Point to the aligned cursor position ([toX], [toY]). A snapping aid only: it creates no constraint.
class AlignmentGuide {
  final double fromX;
  final double fromY;
  final double toX;
  final double toY;

  const AlignmentGuide(this.fromX, this.fromY, this.toX, this.toY);
}

/// [guide] cut into dashes of [dashPixels] with [gapPixels] between, as one two-point polyline per dash in sketch units at
/// [pixelsPerUnit] - for renderers that have no dashed-line primitive (Orbit View's polyline nodes).
List<List<(double, double)>> alignmentGuideDashes(
  AlignmentGuide guide,
  double pixelsPerUnit, {
  double dashPixels = 6,
  double gapPixels = 4,
}) {
  final dx = guide.toX - guide.fromX;
  final dy = guide.toY - guide.fromY;
  final length = math.sqrt(dx * dx + dy * dy);
  if (length < 1e-9 || pixelsPerUnit <= 0) return const [];
  final dash = dashPixels / pixelsPerUnit;
  final step = (dashPixels + gapPixels) / pixelsPerUnit;
  final dashes = <List<(double, double)>>[];
  for (var at = 0.0; at < length; at += step) {
    final end = math.min(at + dash, length);
    dashes.add([
      (guide.fromX + dx * at / length, guide.fromY + dy * at / length),
      (guide.fromX + dx * end / length, guide.fromY + dy * end / length),
    ]);
  }
  return dashes;
}

/// Where a Line's free end lands - see [SketchController._resolveLineEnd]. [pointId] is the existing Point it lands on (the chain's
/// first Point when [closing]), null for a new Point at ([x], [y]); [inference] is the constraint to add, if any.
class _LineEndTarget {
  final double x;
  final double y;
  final String? pointId;
  final bool closing;
  final LineInference? inference;
  final List<AlignmentGuide> guides;

  const _LineEndTarget(this.x, this.y, {this.pointId, this.closing = false, this.inference, this.guides = const []});
}

/// How a tap-to-place Circle is built while [SketchTool.circle] is active.
/// [centerRadius] is the original center-then-radius-point placement;
/// [threePoint] instead takes three points on the circumference and solves
/// for the circle through them (see
/// [SketchController._clickThreePointCircleTool]).
enum CircleConstructionMethod { centerRadius, threePoint }

/// How a tap-to-place Rectangle is built while [SketchTool.rectangle] is
/// active (Stage 15 item 6) - chosen from [SketchConstructionMethodBar],
/// same pattern as [LineConstructionMethod]/[CircleConstructionMethod].
/// [twoCorner] (default) takes two opposite-corner taps and builds an
/// axis-aligned rectangle between them. [centreCorner] takes a center tap
/// (a construction aid only, never a real Point - same role as
/// [SketchController.midpointAnchorX]) then one corner tap, mirroring that
/// corner through the center for the other three. [threePoint] takes two
/// taps for one side (both real Points, like a Line's endpoints) plus a
/// third tap off that side to set the rectangle's height, support
/// non-axis-aligned rectangles - see
/// [SketchController._clickThreePointRectangleTool].
enum RectangleConstructionMethod { twoCorner, centreCorner, threePoint }

/// Stage 15 item 1: a live, dashed preview of the entity that the *next*
/// tap would commit, rendered every frame from [SketchController.cursorX]/
/// [cursorY] - never round-tripped through the backend, since it vanishes
/// the moment a real tap, tool switch, or mode switch happens. One sealed
/// subclass per drawable shape; [SketchController.activeDrawGhost] decides
/// which one (if any) applies right now.
sealed class DrawGhost {
  const DrawGhost();
}

/// Previews a Line from [startX]/[startY] (already a placed Point, or - for
/// [LineConstructionMethod.midpoint] - the mirror image of the cursor
/// through the not-yet-real midpoint anchor) to the cursor.
class LineGhost extends DrawGhost {
  final double startX;
  final double startY;
  final double endX;
  final double endY;

  const LineGhost({required this.startX, required this.startY, required this.endX, required this.endY});
}

/// Previews a Circle centered at [centerX]/[centerY] passing through the
/// cursor at [edgeX]/[edgeY] - the radius is implied by the distance between
/// the two, same as the real Circle that a confirming tap would create.
class CircleGhost extends DrawGhost {
  final double centerX;
  final double centerY;
  final double edgeX;
  final double edgeY;

  const CircleGhost({required this.centerX, required this.centerY, required this.edgeX, required this.edgeY});
}

/// Previews an Arc centered at [centerX]/[centerY], from the already-placed
/// start Point at [startX]/[startY] to [endX]/[endY] - the cursor's
/// position projected onto the circle of radius `dist(center, start)`
/// (see [SketchController._arcDrawGhost]), so the previewed end is always
/// a valid point on the same circle the real Arc would be created on,
/// never the raw cursor position. Only relevant once both center and
/// start are placed - the center-only stage instead reuses [CircleGhost]
/// (see [SketchController._arcDrawGhost]'s own doc comment).
class ArcGhost extends DrawGhost {
  final double centerX;
  final double centerY;
  final double startX;
  final double startY;
  final double endX;
  final double endY;

  const ArcGhost({
    required this.centerX,
    required this.centerY,
    required this.startX,
    required this.startY,
    required this.endX,
    required this.endY,
  });
}

/// Previews a regular Polygon's [vertices] (already in creation order),
/// computed live from [centerX]/[centerY] to the cursor acting as the
/// trial first vertex - see [SketchController._polygonVertices], the same
/// helper [SketchController._clickPolygonTool] uses for the real
/// placement, so the ghost never disagrees with what a confirming tap
/// would create.
class PolygonGhost extends DrawGhost {
  final double centerX;
  final double centerY;
  final List<(double, double)> vertices;

  /// Feedback round: whether to also preview the circumscribed/inscribed
  /// guide circles every vertex/edge-midpoint lands on - see
  /// [SketchController.createPolygonReferenceCircles]'s own doc comment.
  final bool showGuideCircles;

  const PolygonGhost({
    required this.centerX,
    required this.centerY,
    required this.vertices,
    this.showGuideCircles = true,
  });
}

/// Previews a Slot's two semicircular caps (around [center1X]/[center1Y]
/// and [center2X]/[center2Y]) and two straight sides connecting [a]-[b]
/// (around center 1) and [c]-[d] (around center 2) - see
/// [SketchController._slotCorners]/[_clickSlotTool] for the CCW-outward-
/// bulge convention that fixes which of [a]/[b] is which.
class SlotGhost extends DrawGhost {
  final double center1X;
  final double center1Y;
  final double center2X;
  final double center2Y;
  final (double, double) a;
  final (double, double) b;
  final (double, double) c;
  final (double, double) d;

  const SlotGhost({
    required this.center1X,
    required this.center1Y,
    required this.center2X,
    required this.center2Y,
    required this.a,
    required this.b,
    required this.c,
    required this.d,
  });
}

/// Previews an Ellipse centered at [centerX]/[centerY] with its major-axis
/// Point at [majorX]/[majorY] (implying both the major radius and the
/// rotation, same as the real Ellipse a confirming tap would create) and
/// [minorRadius] - the perpendicular distance from the cursor to the
/// infinite line through the center along the major axis (see
/// [SketchController._perpendicularDistanceToLine], the same helper Slot's
/// width stage already uses), or `0` while only the center and major point
/// are placed and the cursor hasn't yet set a minor radius.
class EllipseGhost extends DrawGhost {
  final double centerX;
  final double centerY;
  final double majorX;
  final double majorY;
  final double minorRadius;

  const EllipseGhost({
    required this.centerX,
    required this.centerY,
    required this.majorX,
    required this.majorY,
    required this.minorRadius,
  });
}

/// Previews a partial ellipse - [EllipseGhost]'s shape fields
/// (center/major/minorRadius) plus [startAngle]/[endAngle], the ellipse's
/// own parametric angles (see [SketchController._ellipseParametricAngle])
/// bounding the swept range, mirroring [ArcGhost]'s role for Arc.
class EllipseArcGhost extends DrawGhost {
  final double centerX;
  final double centerY;
  final double majorX;
  final double majorY;
  final double minorRadius;
  final double startAngle;
  final double endAngle;

  const EllipseArcGhost({
    required this.centerX,
    required this.centerY,
    required this.majorX,
    required this.majorY,
    required this.minorRadius,
    required this.startAngle,
    required this.endAngle,
  });
}

/// Previews a Rectangle's 4 corners, in the same winding order
/// [SketchController._buildRectangle] would use to create its 4 Lines.
class RectGhost extends DrawGhost {
  final (double, double) corner0;
  final (double, double) corner1;
  final (double, double) corner2;
  final (double, double) corner3;

  const RectGhost({required this.corner0, required this.corner1, required this.corner2, required this.corner3});
}

/// Previews a Spline-in-progress: every through-point already tapped
/// ([throughPoints], real Points), plus the cursor as a trial next
/// through-point - rendered as a smooth [catmullRomPolyline] approximation
/// (see its own doc comment for why it's an approximation, not the exact
/// curve), so the shape reads clearly while placing points instead of the
/// straight-segment "rough outline" Slot/Polygon's own ghosts use. The real
/// smooth shape only exists once [SketchController.finishSpline] actually
/// creates the entity (control-handle positions are a backend
/// implementation detail of `Sketch.add_spline`, not something the client
/// computes ahead of time).
class SplineGhost extends DrawGhost {
  final List<(double, double)> throughPoints;
  final (double, double) cursor;

  const SplineGhost({required this.throughPoints, required this.cursor});
}

/// P17: [ghost]'s own preview outline, tessellated into sketch-local (x, y)
/// polylines - one polyline per open/closed curve making up the ghost (most
/// ghosts are a single polyline; [SlotGhost] is the one exception, at 4).
/// Deliberately returns plain local coordinates rather than 3D world points,
/// so this stays a pure sketch-package function with no dependency on
/// `viewport3d` - the 3D-embedded viewport (`sketch_screen.dart`, which
/// already imports both packages to bridge [SketchController] and
/// `PartViewport`) maps each point through its own `sketchPointToWorld`
/// separately. Segment counts/CCW-arc-sweep convention mirror
/// `viewport3d/sketch_geometry_3d.dart`'s `sketchGeometry3DFrom` (the
/// equivalent tessellation for already-*committed* Circle/Arc/Ellipse
/// entities), so a ghost never reads as a coarser/differently-shaped preview
/// of what a confirming tap would actually create. Rect/Polygon/Slot use a
/// straight-segment "rough outline" (mirroring `sketch_canvas.dart`'s own
/// 2D ghost painter, which does the same); Spline uses [catmullRomPolyline]
/// for the same reason that painter does (see [SplineGhost]'s own doc
/// comment).
List<List<(double, double)>> ghostPolylines(DrawGhost ghost) {
  const circleSegments = 32;
  const arcSegments = 24;

  List<(double, double)> arcPoints(
    double centerX,
    double centerY,
    double radius,
    double startAngle,
    double sweep,
    int segments,
  ) =>
      [
        for (var i = 0; i <= segments; i++)
          (
            centerX + radius * math.cos(startAngle + sweep * i / segments),
            centerY + radius * math.sin(startAngle + sweep * i / segments),
          ),
      ];

  double distance(double x0, double y0, double x1, double y1) => math.sqrt(math.pow(x1 - x0, 2) + math.pow(y1 - y0, 2));

  switch (ghost) {
    case LineGhost g:
      return [
        [(g.startX, g.startY), (g.endX, g.endY)],
      ];
    case CircleGhost g:
      final radius = distance(g.centerX, g.centerY, g.edgeX, g.edgeY);
      return [arcPoints(g.centerX, g.centerY, radius, 0, 2 * math.pi, circleSegments)];
    case ArcGhost g:
      final radius = distance(g.centerX, g.centerY, g.startX, g.startY);
      final startAngle = math.atan2(g.startY - g.centerY, g.startX - g.centerX);
      final endAngle = math.atan2(g.endY - g.centerY, g.endX - g.centerX);
      final sweep = normalizeSketchAngle(endAngle - startAngle);
      return [arcPoints(g.centerX, g.centerY, radius, startAngle, sweep, arcSegments)];
    case PolygonGhost g:
      if (g.vertices.isEmpty) return [];
      return [
        [...g.vertices, g.vertices.first],
      ];
    case SlotGhost g:
      final radius1 = distance(g.center1X, g.center1Y, g.a.$1, g.a.$2);
      final radius2 = distance(g.center2X, g.center2Y, g.c.$1, g.c.$2);
      final startAngle1 = math.atan2(g.a.$2 - g.center1Y, g.a.$1 - g.center1X);
      final endAngle1 = math.atan2(g.b.$2 - g.center1Y, g.b.$1 - g.center1X);
      final sweep1 = normalizeSketchAngle(endAngle1 - startAngle1);
      final startAngle2 = math.atan2(g.c.$2 - g.center2Y, g.c.$1 - g.center2X);
      final endAngle2 = math.atan2(g.d.$2 - g.center2Y, g.d.$1 - g.center2X);
      final sweep2 = normalizeSketchAngle(endAngle2 - startAngle2);
      return [
        arcPoints(g.center1X, g.center1Y, radius1, startAngle1, sweep1, arcSegments),
        [g.b, g.c],
        arcPoints(g.center2X, g.center2Y, radius2, startAngle2, sweep2, arcSegments),
        [g.d, g.a],
      ];
    case EllipseGhost g:
      final majorRadius = distance(g.centerX, g.centerY, g.majorX, g.majorY);
      final rotation = math.atan2(g.majorY - g.centerY, g.majorX - g.centerX);
      final cosR = math.cos(rotation);
      final sinR = math.sin(rotation);
      return [
        [
          for (var i = 0; i <= circleSegments; i++)
            () {
              final t = 2 * math.pi * i / circleSegments;
              final localX = majorRadius * math.cos(t);
              final localY = g.minorRadius * math.sin(t);
              return (
                g.centerX + localX * cosR - localY * sinR,
                g.centerY + localX * sinR + localY * cosR,
              );
            }(),
        ],
      ];
    case EllipseArcGhost g:
      final majorRadius = distance(g.centerX, g.centerY, g.majorX, g.majorY);
      final rotation = math.atan2(g.majorY - g.centerY, g.majorX - g.centerX);
      final cosR = math.cos(rotation);
      final sinR = math.sin(rotation);
      final sweep = normalizeSketchAngle(g.endAngle - g.startAngle);
      return [
        [
          for (var i = 0; i <= arcSegments; i++)
            () {
              final t = g.startAngle + sweep * i / arcSegments;
              final localX = majorRadius * math.cos(t);
              final localY = g.minorRadius * math.sin(t);
              return (
                g.centerX + localX * cosR - localY * sinR,
                g.centerY + localX * sinR + localY * cosR,
              );
            }(),
        ],
      ];
    case RectGhost g:
      return [
        [g.corner0, g.corner1, g.corner2, g.corner3, g.corner0],
      ];
    case SplineGhost g:
      return [catmullRomPolyline([...g.throughPoints, g.cursor])];
  }
}

/// P20 follow-up (2D-sketcher feature parity): [ghost]'s own secondary
/// "guide" geometry, tessellated the same way [ghostPolylines] tessellates
/// the shape's primary outline - empty for every ghost except
/// [PolygonGhost] with [PolygonGhost.showGuideCircles] set, which returns
/// the circumscribed circle (through the first vertex) and inscribed circle
/// (through the first edge's midpoint) every regular polygon's own geometry
/// always touches - mirrors `sketch_canvas.dart`'s own `_paintActiveDrawGhost`
/// `PolygonGhost` case exactly (same two distances), just computed in
/// sketch-local space instead of screen space. Kept as its own function
/// (not folded into [ghostPolylines]) since guide geometry is meant to
/// render with a visually distinct (fainter) style from the shape's own
/// outline - the caller renders the two return values through separate
/// GPU nodes/materials for exactly that reason.
List<List<(double, double)>> ghostGuidePolylines(DrawGhost ghost) {
  const circleSegments = 32;
  if (ghost is! PolygonGhost || !ghost.showGuideCircles || ghost.vertices.length < 3) return [];

  double distance(double x0, double y0, double x1, double y1) => math.sqrt(math.pow(x1 - x0, 2) + math.pow(y1 - y0, 2));
  List<(double, double)> circleAt(double radius) => [
        for (var i = 0; i <= circleSegments; i++)
          () {
            final angle = 2 * math.pi * i / circleSegments;
            return (ghost.centerX + radius * math.cos(angle), ghost.centerY + radius * math.sin(angle));
          }(),
      ];

  final v0 = ghost.vertices[0];
  final v1 = ghost.vertices[1];
  final circumradius = distance(ghost.centerX, ghost.centerY, v0.$1, v0.$2);
  final midX = (v0.$1 + v1.$1) / 2;
  final midY = (v0.$2 + v1.$2) / 2;
  final inradius = distance(ghost.centerX, ghost.centerY, midX, midY);
  return [circleAt(circumradius), circleAt(inradius)];
}

/// Normalizes [angle] (radians) into `[0, 2*pi)`.
double normalizeSketchAngle(double angle) {
  const twoPi = 2 * math.pi;
  final wrapped = angle % twoPi;
  return wrapped < 0 ? wrapped + twoPi : wrapped;
}

/// Whether [angle] falls within the counter-clockwise sweep from
/// [startAngle] to [endAngle] (all radians) - the shared definition of "on
/// this arc" used by both hit-testing ([SketchController._entityAt]) and
/// rendering (the canvas's real-Arc/[ArcGhost] painting), so what's drawn
/// and what's tappable never disagree about which of the two possible
/// arcs between two angles is "the" arc. Matches the backend's own
/// CCW-in-sketch-space convention (see the backend's `app.sketch.models.
/// Arc` docstring).
bool angleWithinArcSweep(double angle, double startAngle, double endAngle) {
  final offset = normalizeSketchAngle(angle - startAngle);
  final sweep = normalizeSketchAngle(endAngle - startAngle);
  return offset <= sweep;
}

/// Samples a smooth Catmull-Rom curve through [points] (at least 2, in
/// sketch-space coordinates) into a dense polyline - used for
/// [SplineGhost]'s live preview so it reads as a close approximation of the
/// eventual smooth curve while placing points, rather than a plain
/// straight-segment polyline connecting them literally. On-device feedback:
/// "the spline should preview as I drop points and move the cursor".
///
/// Purely a rendering approximation - the real Spline's own control-handle
/// positions are a backend implementation detail (see [SplineGhost]'s own
/// doc comment) this deliberately doesn't try to reproduce exactly, only to
/// look recognizably similar while the shape is still being placed.
///
/// Standard uniform Catmull-Rom-to-cubic-Bezier conversion: each span
/// between consecutive input points uses its two neighbours to shape the
/// curve, duplicating the first/last point as its own neighbour for the two
/// end spans (the common convention for an open curve). Passes through
/// every input point exactly; [segmentsPerSpan] straight sub-segments are
/// sampled per span (`points.length - 1` spans total).
List<(double, double)> catmullRomPolyline(List<(double, double)> points, {int segmentsPerSpan = 16}) {
  if (points.length < 2) return points;
  final result = <(double, double)>[points.first];
  for (var i = 0; i < points.length - 1; i++) {
    final p0 = points[i == 0 ? 0 : i - 1];
    final p1 = points[i];
    final p2 = points[i + 1];
    final p3 = points[i + 2 < points.length ? i + 2 : points.length - 1];
    final b1 = (p1.$1 + (p2.$1 - p0.$1) / 6, p1.$2 + (p2.$2 - p0.$2) / 6);
    final b2 = (p2.$1 - (p3.$1 - p1.$1) / 6, p2.$2 - (p3.$2 - p1.$2) / 6);
    for (var s = 1; s <= segmentsPerSpan; s++) {
      final t = s / segmentsPerSpan;
      final mt = 1 - t;
      final x = mt * mt * mt * p1.$1 + 3 * mt * mt * t * b1.$1 + 3 * mt * t * t * b2.$1 + t * t * t * p2.$1;
      final y = mt * mt * mt * p1.$2 + 3 * mt * mt * t * b1.$2 + 3 * mt * t * t * b2.$2 + t * t * t * p2.$2;
      result.add((x, y));
    }
  }
  return result;
}

/// Stage 13 item 3's feature-flag stub: scaffolds a future user preference
/// to revert tap-to-place back to Stage 12's explicit Click-button
/// placement. Always true for now - flipping it has no effect yet, since
/// nothing in this file branches on it.
const bool kTapToPlace = true;

/// The sketcher's top-level interaction mode (Stage 13 item 5). Distinct
/// from [SketchTool], which only matters while [draw] is active - picking a
/// tool from the FAB's "Sketch Entities" category both sets [SketchTool]
/// and enters [draw]; the FAB's "Dimensions" category enters [dimension]
/// directly, with no further tool choice. [convert] (Sketcher-roadmap
/// Phase 9 v2, Convert Entities) is the same "no further tool choice"
/// shape - every tap just picks a Body vertex/edge to bring in as real,
/// associative sketch geometry. [offset] (on-device feedback: "when I start
/// the offset tool, the cursor should be available so I can select the
/// entities to offset") is the cursor-driven sibling to the ribbon's own
/// single-selection "Offset" action - every tap picks a Line/Circle/Arc,
/// then [offsetPreviewTargets] hands off to the UI layer's own non-modal
/// value bar (with a live ghost preview - see [offsetPreviewGhosts]).
enum SketchMode { select, draw, dimension, trim, convert, offset, pattern }

/// Sketcher-roadmap Phase 7: which of the two operations [SketchMode.
/// pattern] is currently configuring - one mode entry, reusing Offset's
/// exact interaction shape, covers both (see `sketch_pattern_bar.dart`'s
/// own `SegmentedButton`), rather than two near-duplicate mode entries.
enum SketchPatternMirrorOperation { pattern, mirror }

/// The kind of entity a [SketchSelection] refers to. [constraint] covers
/// both Dimensions (Distance/Angle, which carry an editable numeric value)
/// and bare relational Constraints (Vertical/Horizontal, which don't) -
/// the ribbon distinguishes the two via [SketchController.selectedConstraintHasValue].
enum SelectionKind {
  point,
  line,
  circle,
  constraint,
  arc,
  ellipse,
  ellipseArc,
  spline,
  text,
  // Sketcher-roadmap Phase 7 follow-up (on-device feedback: "the patterned
  // entity is not selectable and therefore not deletable"): a tap on any
  // one of a Pattern/Mirror instance's own derived copies selects the
  // *whole owning instance* (its [SketchSelection.id] is the instance id,
  // never a specific synthetic sub-entity's own) - never independently
  // selectable per-copy, matching `SketchPatternInstance`'s own docstring.
  patternInstance,
  mirrorInstance,
}

/// The single hovered-or-selected entity, idle-state only (see
/// [SketchController.isIdle]) - distinct from the chain-start/circle-center
/// "in progress" highlighting, which applies only during active drawing.
class SketchSelection {
  final SelectionKind kind;
  final String id;

  const SketchSelection({required this.kind, required this.id});

  bool sameAs(SketchSelection other) => kind == other.kind && id == other.id;
}

/// The FAB's own open/closed/expanded state (Stage 13 item 4) - tracked on
/// the controller (rather than as `State` local to the FAB widget) so a
/// full-screen "tap outside closes it" barrier living elsewhere in the
/// widget tree can react to it via the same [SketchController]. [tools]
/// (on-device feedback: "the tools trim/extend, convert/offset, dimension
/// should be grouped together in a 'tools' fab similar to sketch entity
/// tools") mirrors [sketchEntities]'s own two-level shape - a category
/// button expands in place into that mode list, with its own "Back".
enum FabMenuState { closed, categories, sketchEntities, tools }

/// A constraint type the flyout (Stage 13 item 6) can offer for the current
/// multi-entity [SketchController.selectionSet]. [vertical], [horizontal],
/// [coincident], [parallel], [perpendicular], [equalLength], and [collinear]
/// are wired to the backend; [concentric]/[equalRadius]/[tangent] render as
/// greyed-out, non-tappable buttons - this Sketch model has no Arc/Concentric/
/// EqualRadius backend support yet, so the prompt's "1 arc + 1 line ->
/// Tangent" row is offered for "1 circle + 1 line" instead, the closest
/// available analog.
enum ConstraintOptionType {
  vertical,
  horizontal,
  parallel,
  perpendicular,
  equalLength,
  coincident,
  collinear,
  concentric,
  equalRadius,
  tangent,
  radius,
  diameter,
  pointOnLine,
  pointOnCircle,
  pointOnEllipse,
  fix,
  unfix,

  /// Point Merge: two or more Points become one (see [SketchController.mergeSelectedPoints]).
  merge,
}

class ConstraintOption {
  final ConstraintOptionType type;
  final String label;

  /// Whether the backend actually supports creating this constraint type
  /// yet - only Vertical/Horizontal are, per Stage 13 item 6.
  final bool wired;

  const ConstraintOption({required this.type, required this.label, required this.wired});
}

/// The kind of dimension a [DimensionGhost] previews. [diameter] is always
/// backed by the same radius `DistanceConstraint` as [radius] - see
/// [SketchController.confirmGhostValue]. [linear] is the direct point-to-point
/// distance alongside a pair's [vertical]/[horizontal] components. [lineDistance]
/// (two parallel Lines) and [angle] (two non-parallel Lines) are the
/// dimension-mode revamp's line-pair ghosts - see
/// [SketchController._buildLinePairGhosts].
///
/// [pointLine] is the perpendicular distance from a Point to a Line's infinite extension (a Circle's or Arc's centre stands in for the
/// Point when a Circle/Arc is dimensioned against a Line) - backed by a `PointLineDistanceConstraint`.
/// [typed]: a dimension type of bug report 2026-11-18 part D (see `dimension_types.dart`); the ghost carries the constraint it would make
/// as [DimensionGhost.template] and everything about it (value, placement, drawing, the create body) comes from there.
enum GhostKind { length, linear, vertical, horizontal, radius, diameter, lineDistance, angle, pointLine, typed }

/// Bug fix (on-device feedback: dragging a Circle with an already-confirmed
/// driving dimension used to silently overwrite that dimension's value
/// instead of respecting it) - see [SketchController._circleDragMode]'s own
/// doc comment for what each of these three outcomes means and when each
/// applies.
enum CircleDragMode { resize, translate, blocked }

/// [CircleDragMode]'s counterpart for Arc - same on-device bug ("an arc can
/// be resized when a dimension has been applied... the dimension is not
/// driving and should be"), same fix, same three outcomes - see
/// [SketchController._arcDragMode]'s own doc comment.
enum ArcDragMode { resize, translate, blocked }

/// [CircleDragMode]'s counterpart for a regular Polygon, decided before a drag starts (see
/// [SketchController._polygonDragMode]): `resize` (no driving dimension, the corner sets the
/// size), `rotateOnly` (a confirmed circumradius or inscribed radius drives the size, so the
/// corner only turns the polygon) or `blocked` (the centre is fully pinned, so a centre drag
/// has nowhere to go).
enum PolygonDragMode { resize, rotateOnly, blocked }

/// A client-side-only preview of a dimension that doesn't exist as a real
/// Constraint yet (or whose existing value hasn't been confirmed for
/// editing yet) - Stage 13 item 5. Nothing here is sent to the backend
/// until [SketchController.confirmGhostValue] runs; [key] is a stable
/// per-kind identifier the UI uses to address a specific ghost (e.g. which
/// one was tapped, which one to render active/dimmed). Every ghost is
/// either Point-anchored ([pointAId]/[pointBId]) or Line-anchored
/// ([lineAId]/[lineBId]) - never both - per [kind].
class DimensionGhost {
  final String key;
  final GhostKind kind;
  final String? pointAId;
  final String? pointBId;
  final String? lineAId;
  final String? lineBId;

  /// The text the dimension drawer ([SketchDimensionBar]) shows for this kind; null falls back to [displayLabel]'s default for [kind].
  final String? label;

  /// [GhostKind.typed] only: the constraint this ghost makes (its value is filled in from the geometry or the editor).
  final ConstraintDto? template;

  /// Set when every Point of the pick is pinned (the catalogue's `pinned` block): the reference (driven) dimension kind this preview keeps, as
  /// [SketchController.addReferenceDimension] takes it. A reference preview has no value to type; dropping or tapping it keeps it at once.
  final String? referenceKind;

  const DimensionGhost({
    required this.key,
    required this.kind,
    this.pointAId,
    this.pointBId,
    this.lineAId,
    this.lineBId,
    this.label,
    this.template,
    this.referenceKind,
  });

  /// This preview as the reference dimension of [kind]: same key, kind and anchors, labelled `Reference <its label>`.
  DimensionGhost asReference(String kind) => DimensionGhost(
        key: key,
        kind: this.kind,
        pointAId: pointAId,
        pointBId: pointBId,
        lineAId: lineAId,
        lineBId: lineBId,
        label: 'Reference ${displayLabel.toLowerCase()}',
        template: template,
        referenceKind: kind,
      );

  /// What the dimension drawer calls this kind.
  String get displayLabel =>
      label ??
      switch (kind) {
        GhostKind.length => 'Length',
        GhostKind.linear => 'Aligned',
        GhostKind.vertical => 'Vertical',
        GhostKind.horizontal => 'Horizontal',
        GhostKind.radius => 'Radius',
        GhostKind.diameter => 'Diameter',
        GhostKind.lineDistance => 'Distance',
        GhostKind.angle => 'Angle',
        GhostKind.pointLine => 'Perpendicular',
        GhostKind.typed => 'Dimension',
      };
}

/// Owns the sketch's client-side state (cursor, points, lines, the
/// in-progress chain) and talks to the backend via [SketchApiClient].
/// The backend's solved point positions are always treated as the source
/// of truth - see [_solveAndTrackDof], called after every mutation.
class SketchController extends ChangeNotifier {
  final SketchApiClient _api;

  /// The standalone "2D Drawing" tool's own Save/Open (`sketch_screen.dart`'s
  /// `_saveStandaloneSketch`/`_openStandaloneSketch`) needs direct access to
  /// [SketchApiClient.exportSketch]/`.importSketch` - neither has (or needs)
  /// a `SketchController`-level wrapper of its own, since both operate on a
  /// whole Sketch's serialized state, not this controller's live in-memory
  /// one.
  SketchApiClient get api => _api;

  /// [dragClampOverride] replaces the per-frame constraint step ([projectSketch]) - tests use it to run the real SolveSpace as a
  /// reference engine. Production never passes it: the client has no constraint solver in it.
  SketchController({SketchApiClient? api, SketchClampOverride? dragClampOverride})
      : _api = api ?? SketchApiClient(),
        _dragClampOverride = dragClampOverride;

  /// Touch drag moves the cursor relatively, scaled by this factor - not
  /// 1:1 with finger position, per the project brief's interaction model.
  static const double touchSensitivity = 0.05;

  /// How close (in sketch units) the cursor must be to a chain's start
  /// Point before a tap is treated as "close the loop" rather than "place
  /// a new point". Also [_existingPointIdNear]'s own merge radius (used by
  /// every tap-to-place path via [_pointIdAt]) and the floor
  /// [hitRadiusForPixelsPerUnit] clamps its own zoom-scaled radius to
  /// (`math.max(snapRadius, ...)`).
  ///
  /// Bug fix (on-device feedback: "sketching becomes very difficult at
  /// sub-millimetre scale... drawing a corner-to-corner rectangle results
  /// in an error"): this used to be `0.5`, a full sketch-unit - large
  /// enough that a small-but-not-tiny sub-mm rectangle's own corners could
  /// fall within it of one another, so [_pointIdAt] silently merged
  /// distinct corners into the same Point id, which then failed the
  /// backend's distinct-corners validation (`A rectangle's 4 corner Points
  /// must all be distinct`). Lowered - chosen to stay above every existing
  /// "near tap should still snap" test fixture in `sketch_controller_test
  /// .dart` (the widest of which taps ~0.14 sketch units off a target,
  /// e.g. `(0.1, 0.1)` from the origin), since this constant is also relied
  /// on for that legitimate "imprecise tap still finds the Point/closes the
  /// loop" convenience - shrinking it further without a zoom-relative
  /// tolerance (this file's other sessions own that deeper change, so it's
  /// out of scope here) would trade that convenience away instead of just
  /// fixing small geometry. Not a complete fix for arbitrarily tiny
  /// (sub-0.2-unit) geometry - see [hitRadiusForPixelsPerUnit]'s own doc
  /// comment for the real, zoom-scaled fix this sets up but doesn't itself
  /// wire into [_existingPointIdNear].
  static const double snapRadius = 0.2;

  /// Phase 6.1: how many degrees off true horizontal/vertical a Line's
  /// in-progress angle can be before [_lineSnapAxis] stops reporting a
  /// snap - a few degrees either side of each axis, per the scope doc.
  static const double lineSnapAngleDegrees = 4.0;

  /// Session N: the parallel/perpendicular counterpart to
  /// [lineSnapAngleDegrees] - how many degrees off parallel (or off
  /// perpendicular) to an existing Line the in-progress segment can be
  /// before [_parallelOrPerpendicularInference] stops reporting a
  /// candidate. Same value, same "a few degrees of slack" reasoning, but
  /// kept as its own constant rather than reusing [lineSnapAngleDegrees]
  /// directly - product decision was independent, per-kind tuning knobs
  /// (angle-based inference reuses this same *value* today only because
  /// it's the same kind of measurement, not because the two are meant to
  /// always move together).
  static const double parallelPerpendicularSnapAngleDegrees = 4.0;

  /// Session N: [parallelPerpendicularSnapAngleDegrees]'s own collinear
  /// counterpart - how many degrees off dead straight a chain continuation
  /// can be from the Line it's actually connected to before
  /// [_collinearInference] stops reporting a candidate. Kept independent
  /// (product decision, per-kind tuning knobs) even though it starts at the
  /// same value.
  static const double collinearSnapAngleDegrees = 4.0;

  /// Session N: how many degrees the in-progress segment's own direction
  /// can be from the true tangent-line direction (computed from the fixed
  /// anchor to a nearby Circle/Arc's centre - see [_tangentSnapPoint])
  /// before [_tangentOrPointOnCurveInference] treats it as a tangent
  /// candidate rather than falling back to a plain point-on-curve one.
  /// Wider than [parallelPerpendicularSnapAngleDegrees] - tangency is a
  /// harder target to land on by eye (a moving reference angle, not a
  /// fixed axis or an on-screen line) than either of those, so it gets
  /// more forgiveness.
  static const double tangentSnapAngleDegrees = 6.0;

  /// Session N: how close (in *screen* pixels, converted to sketch units
  /// via the canvas's current zoom - see [_curveInferenceHitRadius], the
  /// same [minTapHitRadiusPixels]/[hitRadiusForPixelsPerUnit] pattern, not
  /// [snapRadius]'s flat sketch-unit one - proximity to a curve during
  /// placement is a screen-space/visual judgement that should stay a
  /// fixed pixel size regardless of zoom) the Line tool's free end must be
  /// to an existing Circle/Arc's boundary before
  /// [_tangentOrPointOnCurveInference] considers it a tangent candidate at
  /// all (the angle check in [tangentSnapAngleDegrees] narrows it further
  /// from there). Independent of [pointOnCurveSnapPixelRadius] - a
  /// separate per-kind knob, per product decision, even though both start
  /// at the same value.
  static const double tangentSnapPixelRadius = 18.0;

  /// Session N: the point-on-curve counterpart to
  /// [tangentSnapPixelRadius] - how close the Line tool's free end must be
  /// to an existing Line/Circle/Arc/Ellipse's curve (not one of its
  /// defining Points - see [_existingPointIdNear], which already owns
  /// that, tighter, case) before [_tangentOrPointOnCurveInference] snaps
  /// the ghost onto it and would add a PointOnLine/PointOnCircle/
  /// PointOnEllipse constraint on placement.
  static const double pointOnCurveSnapPixelRadius = 18.0;

  /// Session N: the concentric counterpart to [pointOnCurveSnapPixelRadius]
  /// - how close a new Circle/Arc's centre placement must land to an
  /// existing Circle/Arc's own centre Point (beyond [snapRadius], which
  /// [_existingPointIdNear] already covers with a literal same-Point-id
  /// merge - a tap that close is already perfectly concentric, structurally,
  /// with no Constraint needed at all) before [_concentricTarget] offers a
  /// ConcentricConstraint against a *distinct* new centre Point instead of a
  /// genuinely unrelated one.
  static const double concentricSnapPixelRadius = 18.0;

  /// The minimum tap hit target, in logical pixels, expressed as a radius.
  /// Entity hit-testing for a discrete tap (select, dimension-target
  /// picking) uses whichever is larger of this - converted to sketch units
  /// via the canvas's current zoom, see [hitRadiusForPixelsPerUnit] - or
  /// [snapRadius], so small/zoomed-out entities stay tappable on touch
  /// without shrinking precise mouse hover.
  ///
  /// Bug-fix round 3: was 22.0 (44px min touch target) - reduced after
  /// on-device feedback that the hit box felt too large, the same
  /// complaint (and roughly the same kind of fix) as the 3D viewport's
  /// `kSelectionHitRadiusPixels`/`kVertexSelectionHitRadiusPixels` unification.
  static const double minTapHitRadiusPixels = 14.0;

  /// How much wider than [minTapHitRadiusPixels]/[snapRadius] a Point's own
  /// hit-test radius is, in [_entityAt] - see that method's doc comment for
  /// why a single point needs the extra forgiveness a line/circle doesn't.
  ///
  /// Reduced from 1.6 after feedback that points were producing too many
  /// false-positive selections (a point's effective hit-circle overlapping
  /// nearby geometry it shouldn't). Still a first-pass value pending
  /// on-device tuning, not a final number.
  static const double pointHitRadiusMultiplier = 1.2;

  /// Converts [minTapHitRadiusPixels] into sketch-space units for the
  /// current zoom level - the canvas passes its [ViewTransform.pixelsPerUnit]
  /// in here before calling [handleCanvasTap].
  double hitRadiusForPixelsPerUnit(double pixelsPerUnit) {
    if (pixelsPerUnit <= 0) return snapRadius;
    return math.max(snapRadius, minTapHitRadiusPixels / pixelsPerUnit);
  }

  /// Session N: the canvas's most recently reported
  /// [ViewTransform.pixelsPerUnit], cached here purely so
  /// [_curveInferenceHitRadius] - read every frame by the no-argument
  /// [activeLineInference] getter, the same shape [activeLineSnapAxis]
  /// already has - can convert its pixel-based radii into sketch units
  /// without every cursor-movement entry point needing to thread a zoom
  /// value through. Updated from [moveCursorAbsoluteScreen] (the one entry
  /// point that's always handed a fresh [ViewTransform]); left stale
  /// during a pan/zoom-free relative drag, same "not worth plumbing
  /// further" tradeoff [moveCursorToSketchPoint] (the 3D-embedded case)
  /// already accepts by never updating it at all. Starts at
  /// `SketchViewport.basePixelsPerUnit`'s own default (zoom 1) so the very
  /// first frame, before any real cursor move, still has a sane radius.
  double _lastKnownPixelsPerUnit = 20.0;

  /// Session N: [tangentSnapPixelRadius]/[pointOnCurveSnapPixelRadius]
  /// converted to sketch units at the canvas's current zoom - the same
  /// pixels-then-convert shape [hitRadiusForPixelsPerUnit] already
  /// establishes for [minTapHitRadiusPixels], just fed by
  /// [_lastKnownPixelsPerUnit] instead of a parameter, since
  /// [_tangentOrPointOnCurveInference] is only ever called from
  /// no-argument getters/methods.
  /// How close, in screen pixels, the cursor must be to an existing Point (or to the Line chain's first Point) for a placement to
  /// land on it. Scaled to the zoom the view last reported, so it stays about the size of the cursor's hover ring: zooming in makes
  /// it smaller in sketch units and zooming out makes it larger.
  static const double pointSnapPixels = 14.0;

  /// The zoom (pixels per sketch unit) the view last reported, or null until one has. Until then [_pointSnapRadius] is the flat
  /// [snapRadius].
  double? _reportedPixelsPerUnit;

  /// The zoom the view last reported (pixels per sketch unit), or null until one has.
  double? get reportedPixelsPerUnit => _reportedPixelsPerUnit;

  /// Tells the controller the current zoom of the view the cursor is in. The flat canvas reports it with every cursor move, Orbit
  /// View with every draw-cursor move and commit.
  void reportPixelsPerUnit(double pixelsPerUnit) {
    if (pixelsPerUnit <= 0 || !pixelsPerUnit.isFinite) return;
    _reportedPixelsPerUnit = pixelsPerUnit;
    _lastKnownPixelsPerUnit = pixelsPerUnit;
  }

  /// [pointSnapPixels] in sketch units at the reported zoom - the merge radius for an existing Point and for closing a Line chain.
  /// Unlike [_curveInferenceHitRadius] it has no [snapRadius] floor, so zooming in shrinks it.
  double get _pointSnapRadius {
    final pixelsPerUnit = _reportedPixelsPerUnit;
    return pixelsPerUnit == null ? snapRadius : pointSnapPixels / pixelsPerUnit;
  }

  double _curveInferenceHitRadius(double pixelRadius) {
    if (_lastKnownPixelsPerUnit <= 0) return snapRadius;
    return math.max(snapRadius, pixelRadius / _lastKnownPixelsPerUnit);
  }

  String? _sketchId;
  String? get sketchId => _sketchId;

  // Sketcher-roadmap Phase 4.3 v1 - see [adoptSketch]'s own doc comment.
  String? _documentPartId;
  String? _documentSketchFeatureId;

  String? _originPointId;

  /// The id of this Sketch's real backend origin Point (0, 0) - null until
  /// [ensureSketch] completes. Used both to render the origin marker and to
  /// snap onto it, the same way [chainFirstPointId] is used for chain-start
  /// snapping.
  String? get originPointId => _originPointId;

  /// docs/origin-scope.md 5.2 (O2): world axis (`'x'` / `'y'` / `'z'`) -> the id of the locked construction Line standing for it
  /// ([SketchDto.worldAxisLines]). The Line runs from the origin Point to a pinned tip; it means the whole axis, so it is drawn edge to
  /// edge, hit-tested and snapped onto along its whole length, and never trimmed, moved, deleted or restyled. Its tip is never drawn,
  /// picked, snapped to or numbered.
  final Map<String, String> _worldAxisLines = {};

  /// The axis Lines that exist, by axis (see [_worldAxisLines]).
  Map<String, String> get worldAxisLines => {
        for (final entry in _worldAxisLines.entries)
          if (lines.containsKey(entry.value)) entry.key: entry.value,
      };

  /// Whether [lineId] is a world axis Line.
  bool isWorldAxisLine(String lineId) => _worldAxisLines.containsValue(lineId) && lines.containsKey(lineId);

  /// The axis (`'x'` / `'y'` / `'z'`) whose Line [lineId] is, or null.
  String? worldAxisOf(String lineId) {
    for (final entry in _worldAxisLines.entries) {
      if (entry.value == lineId) return entry.key;
    }
    return null;
  }

  /// Whether [pointId] is an axis Line's tip (an implementation detail: never shown, picked, snapped to or numbered).
  bool isAxisTip(String pointId) {
    for (final lineId in _worldAxisLines.values) {
      if (lines[lineId]?.endPointId == pointId) return true;
    }
    return false;
  }

  /// The origin Point and every axis tip: the Points the backend always pins and refuses to move (docs/origin-scope.md 5.3).
  Set<String> get originGeometryPointIds => {
        if (_originPointId != null) _originPointId!,
        for (final lineId in _worldAxisLines.values)
          if (lines[lineId] != null) lines[lineId]!.endPointId,
      };

  /// Whether [id] is the origin Point, an axis tip or an axis Line.
  bool isOriginGeometry(String id) => id == _originPointId || isAxisTip(id) || isWorldAxisLine(id);

  /// On-device feedback ("converted edges... all the converted lines are
  /// completely mobile... should be locked"): whether [pointId] must be
  /// refused as a *drag* target - the sketch origin (already excluded from
  /// [_entityAt]'s own default hit-test), or anything in [_lockedPointIds].
  /// Deliberately not folded into [_entityAt] itself: that resolver also
  /// backs plain tap-to-*select* (e.g. picking a converted Point as a new
  /// dimension's own reference), which must keep working for a locked
  /// Point - only the drag-specific call sites ([dragTargetPointIdAt],
  /// [dragGrabTargetAt], [beginPointDrag], [beginLineDrag]) call this.
  bool _isPointDragLocked(String pointId) =>
      pointId == _originPointId || isAxisTip(pointId) || _lockedPointIds.contains(pointId);

  String? _plane;

  /// This Sketch's reference plane (`'XY'`/`'XZ'`/`'YZ'`) - null until
  /// [ensureSketch]/[adoptSketch] completes. Drives [SketchCanvas]'s small
  /// plane-indicator overlay; otherwise unused, since every Sketch entity
  /// is still stored/solved in its own local 2D coordinates regardless of
  /// which 3D plane it's actually on.
  String? get plane => _plane;

  bool _flip = false;
  int _rotationQuarterTurns = 0;

  /// Sketcher-roadmap Phase 5: this Sketch's own discrete orientation
  /// within [plane] - see the backend's `SketchDto.flip`/
  /// `rotationQuarterTurns` (mirroring `app.sketch.models.Sketch`'s own
  /// fields). Drives [PlaneIndicator]'s axis labels; the flat 2D canvas
  /// itself is unaffected (a Sketch's own Points are always rendered in
  /// local (x, y), regardless of orientation - only the 3D embedding
  /// moves).
  bool get flip => _flip;
  int get rotationQuarterTurns => _rotationQuarterTurns;

  /// Sets this Sketch's orientation via the backend's retrospective-
  /// redefine endpoint - see `SketchApiClient.updateSketchOrientation`'s
  /// own doc comment. A no-op (returns immediately) while [_sketchId] is
  /// unresolved (mirrors every other backend-touching method here).
  Future<void> setOrientation({required bool flip, required int rotationQuarterTurns}) async {
    if (_sketchId == null) return;
    await _runGuarded(() async {
      final updated = await _api.updateSketchOrientation(
        _sketchId!,
        flip: flip,
        rotationQuarterTurns: rotationQuarterTurns,
      );
      _flip = updated.flip;
      _rotationQuarterTurns = updated.rotationQuarterTurns;
    });
  }

  final Map<String, SketchPointView> points = {};

  /// On-device feedback ("converted edges... all the converted lines are
  /// completely mobile... the converted entities should be projected onto
  /// the sketch plane and locked at that projection point"): every Point
  /// id the backend currently reports as pinned (`PointResponse.
  /// is_locked` - a live external vertex reference or a statically
  /// `Sketch.pinned_point_ids` one, e.g. a converted Arc/Circle's own
  /// centre) - refreshed alongside [points] itself everywhere that gets
  /// bulk-replaced from the backend ([_solveAndTrackDof], initial sketch
  /// load), so [dragTargetPointIdAt] can exclude these the same way it
  /// already excludes the sketch origin, regardless of which flow
  /// materialized them. A dedicated `Set` rather than a field on
  /// [SketchPointView] itself - the dozens of call sites throughout this
  /// file that materialize a fresh [SketchPointView] from a freshly-
  /// created Point (drawing tools, offsets, ...) would otherwise all need
  /// updating to thread a flag through that is `false` for every one of
  /// them; refreshing this one `Set` at the handful of bulk-refresh points
  /// instead keeps it authoritative without touching any of those.
  final Set<String> _lockedPointIds = {};

  /// DIDSA-VR plan, phase 2: the ids of the Points, Lines, Circles and Arcs the backend made only so this Sketch can point at the part's own geometry
  /// (`Sketch.reference_ids`: made by [ensureReferencePoint] / [ensureReferenceEdge] / [ensureReferenceFace], flagged `is_reference` on the wire). They are
  /// drawn quietly ([isReferenceHelper]), never offered for selection ([_entityAt]) or deletion, and cleaned up by the backend once nothing depends on
  /// them. A dedicated `Set` for the same reason as [_lockedPointIds].
  final Set<String> _referenceIds = {};

  /// Whether [id] (a Point, Line, Circle, Arc, Ellipse, elliptical Arc or Spline) is a reference helper (see [_referenceIds]).
  bool isReferenceHelper(String id) => _referenceIds.contains(id);

  /// DIDSA-VR plan, phase 3: the sketch's persistent reference (driven) dimensions with their current values, as the backend last said (every solve brings them
  /// fresh, so a value follows the part when the part is edited). They measure and never drive: nothing here reaches the solver.
  List<ReferenceDimensionDto> _referenceDimensions = const [];
  List<ReferenceDimensionDto> get referenceDimensions => List.unmodifiable(_referenceDimensions);

  // --- Bug report 2026-12-16 W1: linked offset groups ---------------------------------------------------------------------------------------

  /// The sketch's linked offsets as the backend last said (every solve brings them fresh, so a group the backend dissolved - a member trimmed, split,
  /// extended or deleted - is gone after the next refresh, with its label). Keyed by group id, in the backend's order.
  Map<String, OffsetGroupDto> _offsetGroups = const {};
  Map<String, OffsetGroupDto> get offsetGroups => Map.unmodifiable(_offsetGroups);

  /// Whether [id] names a linked offset group: its dimension label is selected as a [SelectionKind.constraint] with the group's own id (the backend's
  /// ids never collide), so it rides the same tap, ribbon value editor and Delete paths as every other dimension.
  bool isOffsetGroupId(String id) => _offsetGroups.containsKey(id);

  /// The linked offset group [entityId] is a member of (an offset entity, not a source), or null.
  OffsetGroupDto? offsetGroupOfMember(String entityId) {
    for (final group in _offsetGroups.values) {
      if (group.offsetEntityIds.contains(entityId)) return group;
    }
    return null;
  }

  /// The one group "Dissolve offset" acts on for the current selection: exactly one thing selected, and it is a group's dimension label or one of a
  /// group's members. Null otherwise.
  String? get selectedOffsetGroupId {
    if (_selectionSet.length != 1) return null;
    final single = _selectionSet.first;
    if (single.kind == SelectionKind.constraint) return isOffsetGroupId(single.id) ? single.id : null;
    if (single.kind == SelectionKind.line || single.kind == SelectionKind.arc || single.kind == SelectionKind.circle) {
      return offsetGroupOfMember(single.id)?.id;
    }
    return null;
  }

  void _setOffsetGroups(Iterable<OffsetGroupDto> groups) {
    _offsetGroups = {for (final group in groups) group.id: group};
    // A group the backend dissolved takes its selected label with it (nothing left to edit or delete).
    final before = _selectionSet.length;
    _selectionSet.removeWhere(
        (s) => s.kind == SelectionKind.constraint && _knownOffsetGroupLabelIds.contains(s.id) && !_offsetGroups.containsKey(s.id));
    if (_selectionSet.length != before && _selectionSet.isEmpty) _ribbonVisible = false;
    _knownOffsetGroupLabelIds
      ..clear()
      ..addAll(_offsetGroups.keys);
  }

  /// Every group id this controller has shown a label for since the last refresh - lets [_setOffsetGroups] drop a selected label whose group has gone
  /// without touching a selected id it never knew (a constraint the test doubles do not list, say).
  final Set<String> _knownOffsetGroupLabelIds = {};

  /// The group's ONE dimension label, laid out at its first member: from the member to the source, measured where the member is, in sketch units.
  /// A Line member: from the member's midpoint to its foot on the source Line (the source's infinite extension). An Arc: along the radial ray through
  /// the member's mid-sweep, from the source radius to the member's. A Circle: the same along the ray through the member's radius Point. The text is
  /// the distance's size; the side is the geometry's (a typed minus sign flips it - see [updateOffsetGroupDistance]). Null when the member or its
  /// source is not known here.
  ({String id, String text, (double, double) anchorA, (double, double) anchorB})? offsetGroupLabel(OffsetGroupDto group) {
    if (group.offsetEntityIds.isEmpty || group.sourceEntityIds.isEmpty) return null;
    final memberId = group.offsetEntityIds.first;
    final sourceId = group.sourceEntityIds.first;
    final text = dimensionValueText(group.distance.abs());
    final memberLine = lines[memberId];
    if (memberLine != null) {
      final a = points[memberLine.startPointId], b = points[memberLine.endPointId];
      final sourceLine = lines[sourceId];
      if (a == null || b == null || sourceLine == null) return null;
      final s0 = points[sourceLine.startPointId], s1 = points[sourceLine.endPointId];
      if (s0 == null || s1 == null) return null;
      final mid = ((a.x + b.x) / 2, (a.y + b.y) / 2);
      final dx = s1.x - s0.x, dy = s1.y - s0.y;
      final lengthSq = dx * dx + dy * dy;
      if (lengthSq < 1e-18) return null;
      final t = ((mid.$1 - s0.x) * dx + (mid.$2 - s0.y) * dy) / lengthSq;
      return (id: group.id, text: text, anchorA: mid, anchorB: (s0.x + t * dx, s0.y + t * dy));
    }
    final String centerId;
    final (double, double)? rimDirectionFrom;
    final double? sourceRadius;
    final memberArc = arcs[memberId];
    final memberCircle = circles[memberId];
    if (memberArc != null) {
      centerId = memberArc.centerPointId;
      final c = points[centerId], start = points[memberArc.startPointId], end = points[memberArc.endPointId];
      if (c == null || start == null || end == null) return null;
      final a0 = math.atan2(start.y - c.y, start.x - c.x);
      final sweep = normalizeSketchAngle(math.atan2(end.y - c.y, end.x - c.x) - a0);
      final mid = a0 + sweep / 2;
      final radius = math.sqrt(math.pow(start.x - c.x, 2) + math.pow(start.y - c.y, 2));
      rimDirectionFrom = (c.x + math.cos(mid) * radius, c.y + math.sin(mid) * radius);
    } else if (memberCircle != null) {
      centerId = memberCircle.centerPointId;
      final rim = points[memberCircle.radiusPointId];
      if (rim == null) return null;
      rimDirectionFrom = (rim.x, rim.y);
    } else {
      return null;
    }
    final center = points[centerId];
    if (center == null) return null;
    final sourceArc = arcs[sourceId];
    final sourceCircle = circles[sourceId];
    final sourceRimId = sourceArc?.startPointId ?? sourceCircle?.radiusPointId;
    final sourceCenter = points[sourceArc?.centerPointId ?? sourceCircle?.centerPointId ?? ''];
    final sourceRim = sourceRimId == null ? null : points[sourceRimId];
    if (sourceRim == null || sourceCenter == null) return null;
    sourceRadius = math.sqrt(math.pow(sourceRim.x - sourceCenter.x, 2) + math.pow(sourceRim.y - sourceCenter.y, 2));
    final rx = rimDirectionFrom.$1 - center.x, ry = rimDirectionFrom.$2 - center.y;
    final memberRadius = math.sqrt(rx * rx + ry * ry);
    if (memberRadius < 1e-12) return null;
    final ux = rx / memberRadius, uy = ry / memberRadius;
    return (
      id: group.id,
      text: text,
      anchorA: rimDirectionFrom,
      anchorB: (center.x + ux * sourceRadius, center.y + uy * sourceRadius),
    );
  }

  /// [offsetGroupLabel] for every group that can be laid out, in the backend's order: both renderers draw these (`SketchCanvas` in 2D, the
  /// [constraintOverlayItems] in Orbit View).
  List<({String id, String text, (double, double) anchorA, (double, double) anchorB})> get offsetGroupLabels => [
        for (final group in _offsetGroups.values)
          if (offsetGroupLabel(group) case final label?) label,
      ];

  /// The selected group's distance, for the ribbon's value editor: its size, as the label shows it (a typed minus sign flips the side).
  double? get _selectedOffsetGroupValue {
    if (_selectionSet.length != 1 || _selectionSet.first.kind != SelectionKind.constraint) return null;
    return _offsetGroups[_selectionSet.first.id]?.distance.abs();
  }

  /// Edits a linked offset's distance: [typed] is a size, as every dimension's editor takes it, so it keeps the side the members are on, and a leading
  /// minus moves them to the other side of their sources ([resolveDimensionSign]). The backend moves the members, holds the sources and solves. One
  /// undo step (the old signed distance PATCHed back).
  Future<void> updateOffsetGroupDistance(String groupId, double typed) async {
    final group = _offsetGroups[groupId];
    if (group == null || _busy || _sketchId == null || typed == 0) return;
    final sketchId = _sketchId!;
    final oldDistance = group.distance;
    final newDistance = resolveDimensionSign(typed, oldDistance);
    await _runGuarded(() async {
      // W1b review: the members' old places, for an undo that finds the group gone (dissolved since by a route whose own undo could not
      // re-make it): a PATCH has nothing to act on then, and returning quietly would leave the members at the new distance.
      String? before;
      try {
        before = jsonEncode(await _api.exportSketch(sketchId));
      } on ApiException {
        before = null; // the edit still goes ahead; only the rare undo below needs it
      }
      await _api.updateOffsetGroupDistance(sketchId, groupId, newDistance);
      _offsetGroups = {..._offsetGroups, groupId: group.withDistance(newDistance)};
      _pushUndo(() async {
        if (_offsetGroups.containsKey(groupId)) {
          await _api.updateOffsetGroupDistance(sketchId, groupId, oldDistance);
        } else if (before != null) {
          await _api.restoreSketchState(sketchId, before);
          await _reloadLocalSketch();
        } else {
          throw ApiException('This offset was dissolved since, so its old distance cannot be put back.');
        }
      });
      await _solveAndTrackDof();
    });
  }

  /// "Dissolve offset": the link is dropped and the members stay exactly where they are, as plain geometry. Undo puts the whole sketch back from a
  /// snapshot taken just before (`GET .../export`, then `PUT .../state` - the Point merge's undo), so the link comes back: there is no route that
  /// re-makes a group. Clears a selected label of this group.
  Future<void> dissolveOffsetGroup(String groupId) async {
    if (_busy || _sketchId == null || !_offsetGroups.containsKey(groupId)) return;
    final sketchId = _sketchId!;
    await _runGuarded(() async {
      await _dissolveOffsetGroupWithUndo(sketchId, groupId);
      _selectionSet.removeWhere((s) => s.kind == SelectionKind.constraint && s.id == groupId);
      if (_selectionSet.isEmpty) _ribbonVisible = false;
      await _solveAndTrackDof();
    });
  }

  Future<void> _dissolveOffsetGroupWithUndo(String sketchId, String groupId) async {
    final before = jsonEncode(await _api.exportSketch(sketchId));
    await _api.dissolveOffsetGroup(sketchId, groupId);
    _offsetGroups = {for (final entry in _offsetGroups.entries) if (entry.key != groupId) entry.key: entry.value};
    _pushUndo(() async {
      await _api.restoreSketchState(sketchId, before);
      await _reloadLocalSketch();
    });
  }

  /// W1b review: [body] is an edit whose backend route may dissolve linked offsets (a trim, split or extend of a member or source; a delete).
  /// Its own undo entries re-make geometry but cannot re-make a group (there is no such route), so when the edit did dissolve one, they are
  /// swapped for one snapshot restore (`GET .../export` before, `PUT .../state` on undo, as Dissolve offset's undo) and the link comes back.
  /// An edit that dissolved nothing keeps its own entries. Costs one export per such edit, and only in a sketch that has linked offsets.
  ///
  /// The controller is held busy while the snapshot is fetched (`/code-review medium`), so no other action, undo or selection-driven edit runs
  /// in between and the undo stack's tail is this edit's own; [restoreInputs] puts back what the edit reads (the cursor, the selection) as they
  /// were when the user acted, since hover keeps moving the cursor meanwhile.
  Future<void> _undoRestoresDissolvedOffsets(Future<void> Function() body, {void Function()? restoreInputs}) async {
    final sketchId = _sketchId;
    if (sketchId == null || _busy || _offsetGroups.isEmpty) return body();
    String? before;
    _busy = true;
    try {
      before = jsonEncode(await _api.exportSketch(sketchId));
    } on ApiException {
      before = null; // the edit still runs; its undo is the old one
    } finally {
      _busy = false;
    }
    restoreInputs?.call();
    final groupsBefore = _offsetGroups.keys.toSet();
    final marker = _undoStack.isEmpty ? null : _undoStack.last;
    await body();
    final snapshot = before;
    if (snapshot == null || groupsBefore.every(_offsetGroups.containsKey)) return;
    final firstNew = marker == null ? 0 : _undoStack.lastIndexOf(marker) + 1;
    if (marker != null && firstNew == 0) return; // the marker was pushed out of the capped stack: leave the entries as they are
    if (firstNew >= _undoStack.length) return; // the edit was refused and pushed nothing
    _undoStack.removeRange(firstNew, _undoStack.length);
    _pushUndo(() async {
      await _api.restoreSketchState(sketchId, snapshot);
      await _reloadLocalSketch();
    });
  }

  /// Keeps a group an offset route just made (the next solve lists it too).
  void _noteOffsetGroup(OffsetGroupDto? group) {
    if (group == null) return;
    _offsetGroups = {..._offsetGroups, group.id: group};
    _knownOffsetGroupLabelIds.add(group.id);
  }

  /// Whether the Offset tool makes linked offsets: [OffsetPreferences.linked], remembered between uses (the value bar's "Linked" switch sets it).
  bool get offsetLinked => OffsetPreferences.linked;

  Future<void> setOffsetLinked(bool value) async {
    if (value == OffsetPreferences.linked) return;
    final saving = OffsetPreferences.setLinked(value);
    notifyListeners();
    await saving;
  }

  static const Map<SelectionKind, String> _referenceDimensionTypes = {
    SelectionKind.point: 'point',
    SelectionKind.line: 'line',
    SelectionKind.circle: 'circle',
    SelectionKind.arc: 'arc',
  };

  /// Which kinds of reference dimension the Dimension tool's current picks can make (the `pinned` block of `docs/sketch-dimension-catalogue.json`, which
  /// `sketch_dimension_catalogue_test.dart` holds this to): `distance` for two points, a point and a line, one line or two parallel lines; `horizontal` /
  /// `vertical` for two points or a line; `horizontal_angle` for a line; `radius` / `diameter` for a circle or an arc, and `arc_length` for an arc; `angle`
  /// for two lines; `point_angle` for three Points (the vertex picked first); `min_distance` / `max_distance` for a curve (circle or arc) with a Point, a line
  /// or another curve, in either pick order. Empty for anything else.
  List<String> get referenceDimensionKinds {
    final types = [for (final s in _dimensionSelection) _referenceDimensionTypes[s.kind]];
    if (types.isEmpty || types.contains(null)) return const [];
    final shape = types.join('+');
    if (types.length == 2 && types.any((t) => t == 'circle' || t == 'arc')) return const ['min_distance', 'max_distance'];
    return switch (shape) {
      'point+point' => const ['distance', 'horizontal', 'vertical'],
      'point+line' || 'line+point' => const ['distance'],
      'line' => const ['distance', 'horizontal', 'vertical', 'horizontal_angle'],
      'line+line' => const ['angle', 'distance'],
      'circle' => const ['radius', 'diameter'],
      'arc' => const ['radius', 'diameter', 'arc_length'],
      'point+point+point' => const ['point_angle'],
      _ => const [],
    };
  }

  /// Adds a reference dimension of [kind] to what the Dimension tool has picked (see [referenceDimensionKinds]), then clears the picks. The backend answers
  /// an identical one that already exists instead of a second; a refusal (two lines that are not parallel have no distance) lands in [errorMessage].
  /// No undo entry: removing it is [deleteReferenceDimension].
  Future<bool> addReferenceDimension(String kind) async {
    final sketchId = _sketchId;
    if (sketchId == null || !referenceDimensionKinds.contains(kind)) return false;
    final refs = [for (final s in _dimensionSelection) (_referenceDimensionTypes[s.kind]!, s.id)];
    var made = false;
    await _runGuarded(() async {
      final dimension = await _api.createReferenceDimension(sketchId, kind, refs);
      _referenceDimensions = [..._referenceDimensions.where((d) => d.id != dimension.id), dimension];
      _dimensionSelection.clear();
      _ghosts = [];
      _activeGhostKey = null;
      _pendingKey = null;
      _frozenPlacement = null;
      _cursorChoosesKind = false;
      made = true;
    });
    if (made) notifyListeners();
    return made;
  }

  /// Removes a reference dimension; a reference helper only it kept alive goes with it (the backend cleans up). The sketch is solved and read again so the local
  /// picture drops what went.
  Future<void> deleteReferenceDimension(String dimensionId) async {
    final sketchId = _sketchId;
    if (sketchId == null) return;
    await _runGuarded(() async {
      await _api.deleteReferenceDimension(sketchId, dimensionId);
      _referenceDimensions = [for (final d in _referenceDimensions) if (d.id != dimensionId) d];
      await _solveAndTrackDof();
    });
  }

  /// The anchors a reference dimension's bracketed label is drawn between, in sketch coordinates: the two points, a point and the foot of its perpendicular on the
  /// line, a line's ends, two lines' middles, a circle's centre and rim. Null when something it names is not (or no longer) here.
  ((double, double), (double, double))? _referenceDimensionAnchors(ReferenceDimensionDto d) {
    (double, double)? at(String id) => points[id] == null ? null : (points[id]!.x, points[id]!.y);
    ((double, double), (double, double))? ends(String lineId) {
      final line = lines[lineId];
      if (line == null) return null;
      final a = at(line.startPointId);
      final b = at(line.endPointId);
      return a == null || b == null ? null : (a, b);
    }

    (double, double) mid(((double, double), (double, double)) e) => ((e.$1.$1 + e.$2.$1) / 2, (e.$1.$2 + e.$2.$2) / 2);
    final types = [for (final r in d.refs) r.$1];
    final ids = [for (final r in d.refs) r.$2];
    switch (types.join('+')) {
      case 'point+point':
        final a = at(ids[0]);
        final b = at(ids[1]);
        return a == null || b == null ? null : (a, b);
      case 'line':
        return ends(ids[0]);
      case 'point+line' || 'line+point':
        final p = at(ids[types.indexOf('point')]);
        final e = ends(ids[types.indexOf('line')]);
        if (p == null || e == null) return null;
        final dx = e.$2.$1 - e.$1.$1;
        final dy = e.$2.$2 - e.$1.$2;
        final length2 = dx * dx + dy * dy;
        final t = length2 < 1e-12 ? 0.0 : ((p.$1 - e.$1.$1) * dx + (p.$2 - e.$1.$2) * dy) / length2;
        return (p, (e.$1.$1 + dx * t, e.$1.$2 + dy * t));
      case 'line+line':
        final e1 = ends(ids[0]);
        final e2 = ends(ids[1]);
        return e1 == null || e2 == null ? null : (mid(e1), mid(e2));
      case 'point+point+point':
        final v = at(ids[0]);
        final a = at(ids[1]);
        final b = at(ids[2]);
        return v == null || a == null || b == null ? null : (v, ((a.$1 + b.$1) / 2, (a.$2 + b.$2) / 2));
      case 'circle':
        final circle = circles[ids[0]];
        final c = circle == null ? null : at(circle.centerPointId);
        final r = circle == null ? null : at(circle.radiusPointId);
        return c == null || r == null ? null : (c, r);
      case 'arc':
        final arc = arcs[ids[0]];
        final c = arc == null ? null : at(arc.centerPointId);
        final r = arc == null ? null : at(arc.startPointId);
        return c == null || r == null ? null : (c, r);
    }
    // Minimum / maximum distance (part D): from a Point, a line's foot or another curve's centre to the curve's centre.
    if (types.length == 2 && types.any((t) => t == 'circle' || t == 'arc')) {
      (double, double)? centre(String type, String id) {
        final centreId = type == 'circle' ? circles[id]?.centerPointId : arcs[id]?.centerPointId;
        return centreId == null ? null : at(centreId);
      }

      (double, double)? anchor(int i, (double, double)? other) {
        switch (types[i]) {
          case 'point':
            return at(ids[i]);
          case 'line':
            final e = ends(ids[i]);
            if (e == null || other == null) return null;
            final dx = e.$2.$1 - e.$1.$1;
            final dy = e.$2.$2 - e.$1.$2;
            final length2 = dx * dx + dy * dy;
            final t = length2 < 1e-12 ? 0.0 : ((other.$1 - e.$1.$1) * dx + (other.$2 - e.$1.$2) * dy) / length2;
            return (e.$1.$1 + dx * t, e.$1.$2 + dy * t);
          default:
            return centre(types[i], ids[i]);
        }
      }

      final c0 = types[0] == 'line' ? null : anchor(0, null);
      final c1 = types[1] == 'line' ? null : anchor(1, null);
      final a = types[0] == 'line' ? anchor(0, c1) : c0;
      final b = types[1] == 'line' ? anchor(1, c0) : c1;
      return a == null || b == null ? null : (a, b);
    }
    return null;
  }

  /// The label a reference dimension shows: the value in brackets, `(12.5)`, `(R6)`, `(⌀12)`, `(45°)`; `(?)` when the geometry has no such value.
  String _referenceDimensionText(ReferenceDimensionDto d) {
    final value = d.value;
    if (value == null) return '(?)';
    final number = value == value.roundToDouble() ? value.toStringAsFixed(0) : value.toStringAsFixed(2).replaceFirst(RegExp(r'0+$'), '').replaceFirst(RegExp(r'\.$'), '');
    return switch (d.kind) {
      'radius' => '(R$number)',
      'diameter' => '(⌀$number)',
      'angle' || 'horizontal_angle' || 'point_angle' => '($number°)',
      'arc_length' => '(⌒$number)',
      _ => '($number)',
    };
  }

  /// The bracketed text of one reference dimension (by id), for the Dimension bar's chips; empty for an unknown id.
  String referenceDimensionLabelText(String dimensionId) {
    for (final d in _referenceDimensions) {
      if (d.id == dimensionId) return _referenceDimensionText(d);
    }
    return '';
  }

  /// The reference dimensions as bracketed labels in sketch coordinates, for the 2D canvas: id, text and the two anchors (the label sits at their middle).
  List<({String id, String text, (double, double) anchorA, (double, double) anchorB})> get referenceDimensionLabels => [
        for (final d in _referenceDimensions)
          if (_referenceDimensionAnchors(d) case (final a, final b))
            (id: d.id, text: _referenceDimensionText(d), anchorA: a, anchorB: b),
      ];

  final Map<String, SketchLineView> lines = {};
  final Map<String, SketchCircleView> circles = {};
  final Map<String, SketchArcView> arcs = {};
  final Map<String, SketchEllipseView> ellipses = {};
  final Map<String, SketchEllipseArcView> ellipseArcs = {};
  final Map<String, SketchPolygonView> polygons = {};
  final Map<String, SketchSlotView> slots = {};
  final Map<String, SketchRectangleView> rectangles = {};
  final Map<String, SketchSplineView> splines = {};
  final Map<String, SketchTextView> texts = {};
  final Map<String, SketchPatternInstanceView> patternInstances = {};
  final Map<String, SketchMirrorInstanceView> mirrorInstances = {};

  /// Stage 23b: the sketch-space bounding box of every Point, plus every
  /// Circle's full extent (center +/- radius, since a circle's own Points
  /// are just its center and radius handle, not its rim) - null when the
  /// sketch has no geometry at all. Feeds [SketchViewport.zoomToFit]; has
  /// no opinion on padding or screen size, just the raw geometry extents.
  Rect? get geometryBoundingBox {
    if (points.isEmpty) return null;

    double minX = double.infinity;
    double minY = double.infinity;
    double maxX = -double.infinity;
    double maxY = -double.infinity;

    void include(double x, double y) {
      if (x < minX) minX = x;
      if (x > maxX) maxX = x;
      if (y < minY) minY = y;
      if (y > maxY) maxY = y;
    }

    for (final point in points.values) {
      include(point.x, point.y);
    }
    for (final circle in circles.values) {
      final center = points[circle.centerPointId];
      final radiusPoint = points[circle.radiusPointId];
      if (center == null || radiusPoint == null) continue;
      final radius = math.sqrt(
        math.pow(radiusPoint.x - center.x, 2) + math.pow(radiusPoint.y - center.y, 2),
      );
      include(center.x - radius, center.y - radius);
      include(center.x + radius, center.y + radius);
    }
    for (final arc in arcs.values) {
      final center = points[arc.centerPointId];
      final start = points[arc.startPointId];
      if (center == null || start == null) continue;
      final radius = math.sqrt(math.pow(start.x - center.x, 2) + math.pow(start.y - center.y, 2));
      // Conservative: the full circle's bounding box, same simplification
      // [selectInRect] uses - a superset of the arc's actual (smaller)
      // extent, so zoom-to-fit always shows the whole arc even though it
      // may include a little extra margin from the unswept side.
      include(center.x - radius, center.y - radius);
      include(center.x + radius, center.y + radius);
    }
    for (final ellipse in ellipses.values) {
      final center = points[ellipse.centerPointId];
      if (center == null) continue;
      // Conservative: a square of half-width majorRadius around the
      // center, same simplification the Arc case above uses - the major
      // radius is always >= the actual bounding-box half-width along
      // either axis regardless of rotation, since majorRadius >=
      // minorRadius (enforced at creation/update time).
      final major = points[ellipse.majorPointId];
      if (major == null) continue;
      final majorRadius = math.sqrt(
        math.pow(major.x - center.x, 2) + math.pow(major.y - center.y, 2),
      );
      include(center.x - majorRadius, center.y - majorRadius);
      include(center.x + majorRadius, center.y + majorRadius);
    }
    for (final ellipseArc in ellipseArcs.values) {
      // Same conservative majorRadius-square as the Ellipse case above - a
      // partial ellipse's own curve is always fully contained within its
      // full ellipse's square regardless of which portion is swept, so
      // this stays a safe (if occasionally oversized) superset without
      // needing the swept range's own exact parametric extent.
      final center = points[ellipseArc.centerPointId];
      final major = points[ellipseArc.majorPointId];
      if (center == null || major == null) continue;
      final majorRadius = math.sqrt(
        math.pow(major.x - center.x, 2) + math.pow(major.y - center.y, 2),
      );
      include(center.x - majorRadius, center.y - majorRadius);
      include(center.x + majorRadius, center.y + majorRadius);
    }
    for (final spline in splines.values) {
      // A cubic Bezier curve never leaves its own control polygon's convex
      // hull, so including every through-point and control-handle Point
      // is an exact (not just conservative) bound - no sampling needed,
      // unlike Ellipse's own approximation above.
      for (final id in [...spline.throughPointIds, ...spline.controlPointIds]) {
        final point = points[id];
        if (point == null) continue;
        include(point.x, point.y);
      }
    }
    for (final text in texts.values) {
      // Every contour's own outer boundary already fully encloses its
      // holes, so only outer points are needed for a bound - exact once
      // the preview has loaded, simply skipped (falls back to whatever
      // the anchor Point alone already contributed above) before then.
      final contours = textAbsoluteContours(text);
      if (contours == null) continue;
      for (final contour in contours) {
        for (final p in contour.outer) {
          include(p.$1, p.$2);
        }
      }
    }

    return Rect.fromLTRB(minX, minY, maxX, maxY);
  }

  /// Every Constraint currently on this Sketch, keyed by id - the dimension
  /// overlays (Stage 12 item 10) read straight from this, and Stage 13's
  /// dimension-ghost confirm flow consults it (via [_findDistanceConstraint])
  /// to decide whether to PATCH an existing value or POST a new Constraint.
  final Map<String, ConstraintDto> constraints = {};

  /// Mirrors the backend's own `_is_length_dimension` (see
  /// `backend/app/sketch/router.py`) - true for a Constraint that pins a
  /// real-world *size*, as opposed to a purely geometric relationship
  /// (Parallel, Coincident, ...) or an Angle (fixes proportions, never
  /// absolute scale). A provisional [DistanceConstraintDto] (a shape tool's
  /// own placement rigidity, not a user-confirmed dimension - see that
  /// field's own doc comment) doesn't count.
  bool _isLengthDimension(ConstraintDto c) {
    if (c is DistanceConstraintDto) return !c.provisional;
    return c is LineDistanceConstraintDto || c is PointLineDistanceConstraintDto;
  }

  /// True when no *other* length-defining dimension (see
  /// [_isLengthDimension]) exists in this sketch yet - i.e. confirming
  /// [excludeId] (pass `''` for a not-yet-created Constraint) as a real
  /// value is about to be the sketch's first one, which the backend
  /// responds to by scaling every Point in the sketch to match (see
  /// `_scale_sketch_for_first_dimension` server-side) rather than moving
  /// just the one dimension's own free point. Drives [autoFitRequestToken].
  bool _isFirstDimension(String excludeId) =>
      !constraints.values.any((c) => c.id != excludeId && _isLengthDimension(c));

  /// Bumped whenever confirming a dimension value just re-scaled the whole
  /// sketch (see [_isFirstDimension]) - [SketchCanvas] watches this to
  /// auto-trigger its own [SketchViewport.zoomToFit] the same way tapping
  /// the "Zoom to fit" button does, so the view catches up with geometry
  /// that just changed size dramatically instead of leaving most of it out
  /// of frame. [SketchCanvas.onViewportChanged]'s existing sync to the 3D
  /// backdrop (`PartViewportState.syncToSketchViewport`) then carries this
  /// through to the 3D "Orbit View" camera automatically, with no separate
  /// 3D-specific handling needed here.
  int autoFitRequestToken = 0;

  /// Prompt B item B4: the id of the Point most recently auto-linked to an
  /// existing Point by a [CoincidentConstraint] (see [_clickPointTool]), or
  /// null - a brief, one-shot indicator the canvas highlights, cleared by
  /// the next [handleCanvasTap] (the next user action after the one that
  /// set it).
  String? _autoCoincidentIndicatorPointId;
  String? get autoCoincidentIndicatorPointId => _autoCoincidentIndicatorPointId;

  double cursorX = 0;
  double cursorY = 0;

  SketchTool _activeTool = SketchTool.line;
  SketchTool get activeTool => _activeTool;

  LineConstructionMethod _lineMethod = LineConstructionMethod.endToEnd;
  LineConstructionMethod get lineConstructionMethod => _lineMethod;

  /// Switches how the next Line is built - from
  /// [SketchConstructionMethodBar]. Abandons any in-progress chain/anchor,
  /// same as switching tools entirely, so a half-placed line under one
  /// method is never finished under the other.
  void setLineConstructionMethod(LineConstructionMethod method) {
    _lineMethod = method;
    _resetTransientDrawState();
    notifyListeners();
  }

  CircleConstructionMethod _circleMethod = CircleConstructionMethod.centerRadius;
  CircleConstructionMethod get circleConstructionMethod => _circleMethod;

  /// Switches how the next Circle is built - see
  /// [setLineConstructionMethod]'s doc comment, same reasoning.
  void setCircleConstructionMethod(CircleConstructionMethod method) {
    _circleMethod = method;
    _resetTransientDrawState();
    notifyListeners();
  }

  RectangleConstructionMethod _rectangleMethod = RectangleConstructionMethod.twoCorner;
  RectangleConstructionMethod get rectangleConstructionMethod => _rectangleMethod;

  /// Switches how the next Rectangle is built - see
  /// [setLineConstructionMethod]'s doc comment, same reasoning.
  void setRectangleConstructionMethod(RectangleConstructionMethod method) {
    _rectangleMethod = method;
    _resetTransientDrawState();
    notifyListeners();
  }

  SketchMode _mode = SketchMode.select;
  SketchMode get mode => _mode;

  /// A short label for the sketcher toolbar (Stage 13 item 5: "Show the
  /// current mode clearly in the sketcher toolbar label").
  String get modeLabel {
    switch (_mode) {
      case SketchMode.select:
        return 'Select';
      case SketchMode.draw:
        switch (_activeTool) {
          case SketchTool.line:
            return 'Draw: Line';
          case SketchTool.circle:
            return 'Draw: Circle';
          case SketchTool.point:
            return 'Draw: Point';
          case SketchTool.rectangle:
            return 'Draw: Rectangle';
          case SketchTool.arc:
            return 'Draw: Arc';
          case SketchTool.polygon:
            return 'Draw: Polygon';
          case SketchTool.slot:
            return 'Draw: Slot';
          case SketchTool.ellipse:
            return 'Draw: Ellipse';
          case SketchTool.ellipseArc:
            return 'Draw: Ellipse Arc';
          case SketchTool.spline:
            return 'Draw: Spline';
          case SketchTool.text:
            return 'Draw: Text';
        }
      case SketchMode.dimension:
        return 'Dimension';
      case SketchMode.trim:
        return 'Trim/Extend';
      case SketchMode.convert:
        return 'Convert Entities';
      case SketchMode.offset:
        return 'Offset';
      case SketchMode.pattern:
        return _patternMirrorOperation == SketchPatternMirrorOperation.pattern ? 'Pattern' : 'Mirror';
    }
  }

  FabMenuState _fabMenu = FabMenuState.closed;
  FabMenuState get fabMenu => _fabMenu;

  void openFabMenu() {
    _fabMenu = FabMenuState.categories;
    notifyListeners();
  }

  void closeFabMenu() {
    _fabMenu = FabMenuState.closed;
    notifyListeners();
  }

  void showSketchEntitiesCategory() {
    _fabMenu = FabMenuState.sketchEntities;
    notifyListeners();
  }

  /// On-device feedback: expands the FAB's "Tools" category in place -
  /// Dimensions/Trim/Extend/Convert Entities/Offset, mirrors
  /// [showSketchEntitiesCategory]'s own shape exactly.
  void showToolsCategory() {
    _fabMenu = FabMenuState.tools;
    notifyListeners();
  }

  /// Back navigation from the expanded "Sketch Entities"/"Tools" list to
  /// the top-level category list (Stage 13 item 4).
  void backToFabCategories() {
    _fabMenu = FabMenuState.categories;
    notifyListeners();
  }

  /// Picks a draw tool from the FAB's "Sketch Entities" category - enters
  /// [SketchMode.draw], closes the FAB (Stage 13 item 4: "FAB closes on
  /// tool selection"), and abandons any other in-progress mode state
  /// (selection, dimension picks) so the new tool starts clean.
  void selectDrawTool(SketchTool tool) {
    // Switching away from select mode mid-grab (e.g. tapping a draw tool
    // in the speed dial while a Point/Line is still grabbed via drag mode)
    // would otherwise leave it dangling - grabbing only ever happens in
    // select mode, but nothing previously stopped the *mode* from changing
    // out from under an active grab. Finalizes wherever it currently sits,
    // same as a normal drop.
    dropGrabbedEntity();
    _activeTool = tool;
    _mode = SketchMode.draw;
    _fabMenu = FabMenuState.closed;
    _resetTransientDrawState();
    _selectionSet.clear();
    _ribbonVisible = false;
    _dimensionSelection.clear();
    _ghosts = [];
    _activeGhostKey = null;
    notifyListeners();
  }

  /// FAB → Dimensions: enters [SketchMode.dimension] directly, with no
  /// further tool choice (Stage 13 item 5).
  void enterDimensionMode() {
    // Same dangling-grab guard as [selectDrawTool] - see its comment.
    dropGrabbedEntity();
    _mode = SketchMode.dimension;
    _fabMenu = FabMenuState.closed;
    _resetTransientDrawState();
    _selectionSet.clear();
    _ribbonVisible = false;
    _dimensionSelection.clear();
    _ghosts = [];
    _activeGhostKey = null;
    notifyListeners();
  }

  /// FAB → Trim/Extend (Phase 11): enters [SketchMode.trim] directly, same
  /// no-further-tool-choice shape as [enterDimensionMode] - every tap just
  /// picks a Line to trim/extend, there's nothing to pre-select.
  void enterTrimMode() {
    dropGrabbedEntity();
    _mode = SketchMode.trim;
    _trimCornerMode = false;
    _fabMenu = FabMenuState.closed;
    _resetTransientDrawState();
    _selectionSet.clear();
    _ribbonVisible = false;
    _dimensionSelection.clear();
    _ghosts = [];
    _activeGhostKey = null;
    notifyListeners();
  }

  /// FAB → Convert Entities (Sketcher-roadmap Phase 9 v2): enters
  /// [SketchMode.convert], same no-further-tool-choice shape as
  /// [enterTrimMode] - every tap picks a Body vertex/edge (via the same
  /// ghost-overlay hit test [enterDimensionMode] already uses) and
  /// immediately brings it in as a real, associative Point/Line, see
  /// [pickConvertEntityVertex]/[pickConvertEntityEdge].
  void enterConvertEntitiesMode() {
    dropGrabbedEntity();
    _mode = SketchMode.convert;
    _fabMenu = FabMenuState.closed;
    _resetTransientDrawState();
    _selectionSet.clear();
    _ribbonVisible = false;
    _dimensionSelection.clear();
    _pendingConvertVertices.clear();
    _pendingConvertEdges.clear();
    _ghosts = [];
    _activeGhostKey = null;
    notifyListeners();
  }

  /// FAB → Offset (on-device feedback): enters [SketchMode.offset], same
  /// no-further-tool-choice shape as [enterTrimMode]/[enterConvertEntitiesMode]
  /// - every tap picks a Line/Circle/Arc under the cursor (see
  /// [_handleOffsetTap]), surfaced via [offsetPreviewTargets] for the UI
  /// layer's value bar to prompt for a distance and call [confirmOffsetPreview].
  void enterOffsetMode() {
    dropGrabbedEntity();
    _mode = SketchMode.offset;
    _fabMenu = FabMenuState.closed;
    _resetTransientDrawState();
    _selectionSet.clear();
    _ribbonVisible = false;
    _dimensionSelection.clear();
    _ghosts = [];
    _activeGhostKey = null;
    _offsetPreviewTargets = null;
    _offsetPreviewDistance = null;
    notifyListeners();
  }

  /// The only way back to [SketchMode.select] from [draw] or [dimension] -
  /// driven by tapping the mode label in the toolbar, tapping empty canvas
  /// with nothing selected (dimension mode only - see
  /// [_handleDimensionTap]), or the device back button (Stage 13 item 5).
  void exitToSelectMode() {
    _mode = SketchMode.select;
    _resetTransientDrawState();
    _selectionSet.clear();
    _dimensionSelection.clear();
    _trimCornerMode = false;
    _pendingConvertVertices.clear();
    _pendingConvertEdges.clear();
    _ghosts = [];
    _activeGhostKey = null;
    // 3D-viewport Text tool round: a stale-selection guard mirroring every
    // other bit of state cleared above - without this, switching draw
    // tools (or entering Dimension mode) while [TextValueBar] was open
    // left it showing, now completely disconnected from the selection
    // that opened it. [_clickTextTool] itself calls this *before*
    // reopening the bar for the newly-placed Text, so the auto-open flow
    // is unaffected by clearing it here first.
    _dropTextDraft();
    _textBarTextId = null;
    notifyListeners();
  }

  void _resetTransientDrawState() {
    _discardOrphanTransientPoints();
    _chainStartPointId = null;
    _chainFirstPointId = null;
    _circleCenterPointId = null;
    _arcCenterPointId = null;
    _arcStartPointId = null;
    _resetArcSweepTracking();
    _polygonCenterPointId = null;
    _slotCenter1PointId = null;
    _slotCenter2PointId = null;
    _ellipseCenterPointId = null;
    _ellipseMajorPointId = null;
    _ellipseArcCenterPointId = null;
    _ellipseArcMajorPointId = null;
    _ellipseArcMinorRadius = null;
    _ellipseArcStartAngle = null;
    _resetEllipseArcSweepTracking();
    _splineThroughPointIds.clear();
    _midpointAnchorX = null;
    _midpointAnchorY = null;
    _midpointAnchorPointId = null;
    _threePointFirstX = null;
    _threePointFirstY = null;
    _threePointSecondX = null;
    _threePointSecondY = null;
    _rectFirstX = null;
    _rectFirstY = null;
    _rectFirstPointId = null;
    _rectSecondX = null;
    _rectSecondY = null;
    _rectSecondPointId = null;
  }

  String? _chainStartPointId;
  String? _chainFirstPointId;

  String? _circleCenterPointId;

  /// The center Point of a Circle placed but not yet completed (waiting on
  /// the radius-defining tap) - null if no Circle is in progress.
  String? get circleCenterPointId => _circleCenterPointId;
  bool get circleInProgress => _circleCenterPointId != null;

  /// Session N: the existing Circle/Arc (if any) [_concentricTarget] found
  /// for this Circle's centre tap, captured at that tap and applied once
  /// the Circle itself exists (see [_clickCircleTool]'s own two branches -
  /// [_api.createConcentricConstraint] needs a real Circle id on both
  /// sides, which doesn't exist yet at centre-placement time).
  SketchSelection? _circleConcentricTarget;

  String? _arcCenterPointId;
  String? _arcStartPointId;

  /// [_circleConcentricTarget]'s own Arc-tool counterpart.
  SketchSelection? _arcConcentricTarget;

  /// The center/start Points of an Arc placed but not yet completed
  /// (waiting on the end-defining tap) - mirrors [circleCenterPointId],
  /// one tap stage further along. [arcStartPointId] is null while only
  /// the center has been placed (the in-progress ghost is then a plain
  /// [CircleGhost], same as the Circle tool's own first stage - see
  /// [_arcDrawGhost]).
  String? get arcCenterPointId => _arcCenterPointId;
  String? get arcStartPointId => _arcStartPointId;
  bool get arcInProgress => _arcCenterPointId != null;

  /// Net signed angle (radians, unwrapped - can exceed +-pi) the cursor has
  /// swept around [_arcCenterPointId] since [_arcStartPointId] was placed -
  /// positive is counter-clockwise (this app's sketch-space convention, see
  /// [normalizeSketchAngle]'s own doc comment), negative clockwise. Tracked
  /// incrementally (see [_trackArcSweep]) rather than derived from a single
  /// start-to-cursor snapshot, so a small clockwise swing reads as a small
  /// clockwise arc rather than always being (mis)interpreted as its
  /// complementary near-360-degree counter-clockwise sweep, which is what
  /// the backend's always-CCW-from-start-to-end Arc convention would
  /// otherwise produce from just the two endpoint angles alone. On-device
  /// feedback: "the direction of the arc should depend on the direction the
  /// user moves the cursor after placing the first point".
  double _arcSweepAccumulator = 0;
  double? _arcSweepLastAngle;

  /// Updates [_arcSweepAccumulator] for the current cursor position - a
  /// no-op unless an Arc's start Point is already placed and its end isn't
  /// yet (see [_arcStartPointId]). Called from every cursor-movement entry
  /// point ([moveCursorRelative]/[moveCursorAbsoluteScreen]), mirroring how
  /// those are already this class's sole "the cursor visibly moved" hooks.
  void _trackArcSweep() {
    final centerId = _arcCenterPointId;
    final startId = _arcStartPointId;
    if (centerId == null || startId == null) return;
    final center = points[centerId];
    if (center == null) return;
    final dx = cursorX - center.x;
    final dy = cursorY - center.y;
    if (dx * dx + dy * dy < 1e-18) return; // cursor exactly on center: no defined angle
    final angle = math.atan2(dy, dx);
    final lastAngle = _arcSweepLastAngle;
    if (lastAngle != null) {
      // Minimal signed delta, wrapped to (-pi, pi] - accumulating this
      // (rather than just diffing against the start angle each time) is
      // what lets the total tracked sweep exceed a single lap in either
      // direction, and correctly keeps accumulating even as the cursor
      // crosses the atan2 wrap-around seam.
      var delta = angle - lastAngle;
      delta -= 2 * math.pi * (delta / (2 * math.pi)).roundToDouble();
      _arcSweepAccumulator += delta;
    }
    _arcSweepLastAngle = angle;
  }

  void _resetArcSweepTracking() {
    _arcSweepAccumulator = 0;
    _arcSweepLastAngle = null;
  }

  String? _polygonCenterPointId;

  /// The center Point of a Polygon placed but not yet completed (waiting
  /// on the first-vertex-defining tap) - mirrors [circleCenterPointId];
  /// self-terminating in exactly 2 taps, same as
  /// [CircleConstructionMethod.centerRadius].
  String? get polygonCenterPointId => _polygonCenterPointId;
  bool get polygonInProgress => _polygonCenterPointId != null;

  int _polygonSides = 6;

  /// How many sides the next Polygon placement creates - a plain session
  /// setting (like [labelOffsetFor]'s drag offsets), not itself persisted
  /// per-Polygon, so changing it only affects Polygons drawn from then on.
  int get polygonSides => _polygonSides;

  /// Clamped to [3, 20] - fewer than 3 sides isn't a polygon, and there's
  /// no real use case above 20 for a sketch tool (it would just look like
  /// a circle at that point).
  void setPolygonSides(int sides) {
    _polygonSides = sides.clamp(3, 20);
    notifyListeners();
  }

  // Defaults to off (unlike the old preview-only toggle it replaces,
  // which defaulted on): creating real solver-tracked geometry is a
  // bigger, more consequential action than a harmless dashed preview, so
  // it shouldn't happen unless the user actually asks for it.
  bool _createPolygonReferenceCircles = false;

  /// On-device feedback ("when the toggle in the polygon tool is on, the 2
  /// construction circles should be drawn and visible to the user to
  /// dimension and use in the sketch - at the moment they are not shown
  /// after placing the polygon. it should be renamed as appropriately"):
  /// this used to only gate a dashed, paint-only preview overlay
  /// (recomputed live from the Polygon's own vertex Points, never a real
  /// entity) that vanished the instant the Polygon was actually placed -
  /// renamed from `showPolygonGuideCircles`/`togglePolygonGuideCircles` to
  /// reflect what it now does: when true, [_clickPolygonTool] asks the
  /// backend to create two real, independently addressable, solver-tracked
  /// Circles (`add_polygon`'s own `reference_circles` - see that method's
  /// doc comment) alongside the Polygon, selectable/dimensionable/
  /// deletable exactly like any other Circle. While defining a Polygon,
  /// [_polygonDrawGhost] still additionally previews both circles as
  /// dashed construction-line guides ahead of placement (background only,
  /// not itself persisted) - this flag drives that preview too, via
  /// [PolygonGhost.showGuideCircles].
  bool get createPolygonReferenceCircles => _createPolygonReferenceCircles;

  void togglePolygonReferenceCircles() {
    _createPolygonReferenceCircles = !_createPolygonReferenceCircles;
    notifyListeners();
  }

  String? _slotCenter1PointId;
  String? _slotCenter2PointId;

  /// The two centerline-endpoint Points of a Slot placed but not yet
  /// completed (waiting on the width-defining tap) - one stage further
  /// than a Circle's own single center, mirroring Arc's center-then-start
  /// shape. [slotCenter2PointId] is null while only the first center has
  /// been placed (the in-progress ghost is then a plain [LineGhost]
  /// previewing the centerline - see [_slotDrawGhost]).
  String? get slotCenter1PointId => _slotCenter1PointId;
  String? get slotCenter2PointId => _slotCenter2PointId;
  bool get slotInProgress => _slotCenter1PointId != null;

  String? _ellipseCenterPointId;
  String? _ellipseMajorPointId;
  /// Whether [_ellipseMajorPointId] reused an already-existing Point
  /// (rather than being freshly created for this placement) - captured at
  /// tap-2 time, before [_pointIdAtCursor] resolves it, since afterwards
  /// there is no way to tell the two cases apart from the id alone. Used by
  /// [_clickEllipseTool]'s own axis-swap fix (see [_resolveEllipseAxes]'s
  /// doc comment): relocating a *freshly created* major Point to the real
  /// (longer) axis is always safe - nothing else in the Sketch references
  /// it yet - but relocating a *reused* one could silently drag along
  /// whatever other Line/Circle/entity already relies on its exact
  /// position, an unrelated side effect purely from this Ellipse's own
  /// internal axis relabeling. The swap falls back to the old clamped
  /// behaviour whenever this is true, same as the origin case.
  bool _ellipseMajorPointIsReused = false;

  /// The center/major-axis Points of an Ellipse placed but not yet
  /// completed (waiting on the minor-radius-defining tap) - mirrors
  /// [arcCenterPointId]/[arcStartPointId], one tap stage further than a
  /// Circle's own single center. [ellipseMajorPointId] is null while only
  /// the center has been placed (the in-progress ghost is then a plain
  /// [CircleGhost], same as Arc's own first stage - see
  /// [_ellipseDrawGhost]).
  String? get ellipseCenterPointId => _ellipseCenterPointId;
  String? get ellipseMajorPointId => _ellipseMajorPointId;
  bool get ellipseInProgress => _ellipseCenterPointId != null;

  String? _ellipseArcCenterPointId;
  String? _ellipseArcMajorPointId;
  double? _ellipseArcMinorRadius;
  double? _ellipseArcStartAngle;

  /// The centre/major-axis Points, minor radius, and start angle of a
  /// partial ellipse placed but not yet completed - one tap stage further
  /// than Ellipse's own 3-stage sequence (center, major-axis point, minor
  /// radius), mirroring how Arc adds one stage on top of Circle:
  /// [ellipseArcMajorPointId] null means only the centre is placed (ghost:
  /// plain [CircleGhost], same as Ellipse's own first stage);
  /// [ellipseArcMinorRadius] null means the shape isn't fixed yet (ghost:
  /// plain [EllipseGhost], same as Ellipse's own second stage);
  /// [ellipseArcStartAngle] null means the shape is fixed but the sweep
  /// hasn't started yet (ghost: [EllipseArcGhost] with both angles at the
  /// cursor's own current parametric angle - a zero-sweep preview) - see
  /// [_ellipseArcDrawGhost].
  String? get ellipseArcCenterPointId => _ellipseArcCenterPointId;
  String? get ellipseArcMajorPointId => _ellipseArcMajorPointId;
  double? get ellipseArcMinorRadius => _ellipseArcMinorRadius;
  bool get ellipseArcInProgress => _ellipseArcCenterPointId != null;

  /// The ellipse-arc analogue of [_arcSweepAccumulator]/[_arcSweepLastAngle]
  /// - tracks the cumulative signed sweep in the ellipse's own *parametric*
  /// angle (see [_ellipseParametricAngle]) since the start angle was fixed,
  /// rather than a plain polar angle, so CW-vs-CCW cursor-sweep direction
  /// still reads correctly on a squished/rotated ellipse where polar and
  /// parametric angle diverge off the 4 axis points.
  double _ellipseArcSweepAccumulator = 0;
  double? _ellipseArcSweepLastAngle;

  void _trackEllipseArcSweep() {
    final centerId = _ellipseArcCenterPointId;
    final majorId = _ellipseArcMajorPointId;
    final minorRadius = _ellipseArcMinorRadius;
    if (centerId == null || majorId == null || minorRadius == null || _ellipseArcStartAngle == null) return;
    final center = points[centerId];
    final major = points[majorId];
    if (center == null || major == null) return;
    final angle = _ellipseParametricAngle(center.x, center.y, major.x, major.y, minorRadius, cursorX, cursorY);
    final lastAngle = _ellipseArcSweepLastAngle;
    if (lastAngle != null) {
      var delta = angle - lastAngle;
      delta -= 2 * math.pi * (delta / (2 * math.pi)).roundToDouble();
      _ellipseArcSweepAccumulator += delta;
    }
    _ellipseArcSweepLastAngle = angle;
  }

  void _resetEllipseArcSweepTracking() {
    _ellipseArcSweepAccumulator = 0;
    _ellipseArcSweepLastAngle = null;
  }

  final List<String> _splineThroughPointIds = [];

  /// The through-point Points tapped so far for a Spline-in-progress, in
  /// tap order - unlike every other draw tool's in-progress state (all
  /// capped at a fixed tap count), this can grow indefinitely; the spline
  /// is only actually created (one entity, all points at once) by
  /// [finishSpline]. Mirrors [LineConstructionMethod.endToEnd]'s chain in
  /// spirit (open-ended repeated taps, an explicit Finish action) but not
  /// in mechanism - a Line chain creates one new Line entity per tap,
  /// while a Spline creates nothing at all until [finishSpline] commits
  /// the whole accumulated list as a single entity.
  List<String> get splineThroughPointIds => List.unmodifiable(_splineThroughPointIds);
  bool get splineInProgress => _splineThroughPointIds.isNotEmpty;

  double? _midpointAnchorX;
  double? _midpointAnchorY;

  /// The existing Point (if any) the first tap of a midpoint-method Line snapped to - the
  /// Line's midpoint is then tied to it with a native `at_midpoint` constraint on the second tap.
  String? _midpointAnchorPointId;

  /// The first tap's sketch-space location under
  /// [LineConstructionMethod.midpoint] - the line's eventual center, not
  /// itself a real Point - or null if no midpoint-line pick is in progress.
  double? get midpointAnchorX => _midpointAnchorX;
  double? get midpointAnchorY => _midpointAnchorY;
  bool get midpointLineInProgress => _midpointAnchorX != null;

  double? _threePointFirstX;
  double? _threePointFirstY;
  double? _threePointSecondX;
  double? _threePointSecondY;

  /// The taps picked so far under [CircleConstructionMethod.threePoint] (0,
  /// 1, or 2 entries) - none of these are real Points until the third tap
  /// completes the Circle.
  List<(double, double)> get threePointCirclePicksSoFar {
    final picks = <(double, double)>[];
    if (_threePointFirstX != null) picks.add((_threePointFirstX!, _threePointFirstY!));
    if (_threePointSecondX != null) picks.add((_threePointSecondX!, _threePointSecondY!));
    return picks;
  }

  double? _rectFirstX;
  double? _rectFirstY;
  String? _rectFirstPointId;
  double? _rectSecondX;
  double? _rectSecondY;
  String? _rectSecondPointId;

  /// The first tap's sketch-space location under any
  /// [RectangleConstructionMethod] - the picked corner/center for
  /// [RectangleConstructionMethod.twoCorner]/[RectangleConstructionMethod.centreCorner],
  /// or the first side-endpoint for [RectangleConstructionMethod.threePoint] -
  /// or null if no rectangle pick is in progress.
  double? get rectangleAnchorX => _rectFirstX;
  double? get rectangleAnchorY => _rectFirstY;
  bool get rectangleInProgress => _rectFirstX != null;

  /// The second tap's sketch-space location under
  /// [RectangleConstructionMethod.threePoint] only - the first side's other
  /// endpoint, picked before the third (height-defining) tap - or null.
  double? get rectangleSecondX => _rectSecondX;
  double? get rectangleSecondY => _rectSecondY;

  /// The Point id the *next* line segment will start from, or null if no
  /// chain is currently in progress.
  String? get currentChainStartPointId => _chainStartPointId;

  /// The first Point of the current chain - the one a tap can snap back
  /// onto to close the loop.
  String? get chainFirstPointId => _chainFirstPointId;

  bool get chainInProgress => _chainStartPointId != null;

  bool _busy = false;
  bool get busy => _busy;

  bool _disposed = false;

  String? errorMessage;

  /// The whole-sketch degrees-of-freedom count from the most recent solve that carried an answer - 0 until the first solve
  /// runs. The backend's own number (exact unless [_dofIsLowerBound]; structural pins only), never a client count. The
  /// per-entity colours and the drag gates read [_freePointIds], not this.
  int _dof = 0;

  /// True when [_dof] is only a lower bound (the backend's analysis could not decide): never "fully constrained".
  bool _dofIsLowerBound = false;

  /// The Points the last solve that carried an answer said can still move (`free_point_ids`). A Point is *known* only if
  /// that solve listed it ([_freedomKnownPointIds]); one it did not list (just drawn, response in flight, or a response
  /// from a backend that sends no set) counts as free, so nothing is ever green on doubt. See [isPointFree].
  Set<String> _freePointIds = const {};
  Set<String> _freedomKnownPointIds = const {};

  /// Test hook: pretend the backend's last solve reported [dof] degrees of freedom (a sketch built straight into the maps
  /// has had no solve, and a converged 0 would read as "fully constrained" and refuse every grab).
  @visibleForTesting
  void debugSetBackendDof(int dof) => _dof = dof;

  /// Test hook: pretend the last solve answered with this freedom (what a fake API's response would have set). [knownPointIds]
  /// are the Points that solve listed; [freePointIds] the ones it said can move (the rest of the known ones are pinned).
  @visibleForTesting
  void debugSetFreedom({
    required int dof,
    bool converged = true,
    bool dofIsLowerBound = false,
    required Iterable<String> knownPointIds,
    required Iterable<String> freePointIds,
  }) {
    _dof = dof;
    _lastSolveConverged = converged;
    _dofIsLowerBound = dofIsLowerBound;
    _freedomKnownPointIds = knownPointIds.toSet();
    _freePointIds = freePointIds.toSet();
  }

  /// Bug-fix round 2: whether the most recent solve actually converged.
  /// `dof` is only meaningful when it did - py-slvs can (and does, for a
  /// genuinely redundant-but-consistent constraint set, e.g. two
  /// AtMidpoint constraints on the same Point that are only independent
  /// before a solve resolves them - see the rectangle tool's fix for
  /// exactly this) fail to converge (`result_code != 0`) while still
  /// reporting `dof == 0`, which - trusted blindly - showed a visibly
  /// under-constrained sketch as "fully constrained".
  bool _lastSolveConverged = true;

  /// Whether this Sketch has any drawn entity at all (Lines/Circles) -
  /// bug-fix round: a brand-new, empty Sketch has `dof == 0` too (nothing
  /// but the pinned origin Point has any freedom to report), which used to
  /// make the "fully constrained" indicator light up before the user had
  /// drawn anything. That indicator should only ever appear once there's
  /// actually something to be fully constrained.
  bool get hasGeometry =>
      lines.isNotEmpty ||
      circles.isNotEmpty ||
      arcs.isNotEmpty ||
      ellipses.isNotEmpty ||
      splines.isNotEmpty ||
      texts.isNotEmpty;

  /// Whole-sketch "fully constrained" - what the padlock icon (sketch_screen.dart) shows, and (via [isUnderConstrained]) what
  /// gates a few whole-sketch actions. All of it is the backend's word: something is drawn, the last solve converged, and
  /// its exact count is 0 (`dof == 0` and not a lower bound). The count already means "grounded": the backend counts with
  /// the origin, external references and Fixed points pinned, so a floating rigid shape reports its translation and
  /// rotation, not 0. Exactly 0, as the plan says: a count above or below 0 both read as not fully constrained. The mid-drag solve's answer is never read, so neither moves during a drag. The padlock follows the newest solve; the per-Point answer below follows the last one that carried a
  /// set (an answer without one, from an older backend, leaves it unchanged, by the plan), so they can differ until the next
  /// answer with a set.
  bool get isFullyConstrained => hasGeometry && _lastSolveConverged && _dof == 0 && !_dofIsLowerBound;

  /// The inverse of [isFullyConstrained].
  bool get isUnderConstrained => !isFullyConstrained;

  /// Whether the last solve that carried an answer said [pointId] can still move. A Point that solve did not list (just
  /// drawn, response in flight, an older backend that sends no set) is free: never green on doubt.
  ///
  /// The set is the last solve's: it does not react to an edit before that edit's own solve-and-refresh answers (every mutation
  /// ends in one), so a Point an edit just freed reads pinned for that round trip.
  bool isPointFree(String pointId) => !_freedomKnownPointIds.contains(pointId) || _freePointIds.contains(pointId);

  /// [pointId] cannot move (the backend listed it and did not name it free): the drag gates' test. Says nothing about
  /// convergence, see [isPointFullyConstrained] for the colour.
  bool isPointPinned(String pointId) => !isPointFree(pointId);

  /// Green for one Point: the last solve converged and the Point is not free.
  bool isPointFullyConstrained(String pointId) => _lastSolveConverged && isPointPinned(pointId);

  /// Green for an entity: the last solve converged and none of its defining Points ([pointIds]: a line's two ends, a circle's
  /// centre and radius Point, an arc's centre, start and end, ...) is free. An empty list is not green.
  bool isEntityFullyConstrained(Iterable<String> pointIds) {
    if (!_lastSolveConverged) return false;
    var any = false;
    for (final id in pointIds) {
      if (isPointFree(id)) return false;
      any = true;
    }
    return any;
  }

  /// py-slvs's own report of which Constraints were implicated the last
  /// time a solve failed to converge (empty on a converged solve) - see
  /// `SolveResultDto.solverReportedFailedConstraintIds`'s doc comment.
  List<String> _solverReportedFailedConstraintIds = [];

  /// Phase 3 bug-fix round: the Point ids referenced by whichever
  /// Constraints py-slvs itself blamed for the most recent non-convergent
  /// solve - e.g. a rectangle dimensioned with mutually-impossible width/
  /// height/diagonal values (confirmed directly against py-slvs: this
  /// converges to `converged: false`, and [isUnderConstrained] already
  /// reflects that, but only this list says *which* entities). `sketch_canvas.dart`
  /// colours any Line/Circle/Point referencing one of these ids red.
  Set<String> get backendFlaggedOverConstrainedPointIds {
    final lineStartPointId = {for (final line in lines.values) line.id: line.startPointId};
    final lineEndPointId = {for (final line in lines.values) line.id: line.endPointId};
    final ids = <String>{};
    for (final constraintId in _solverReportedFailedConstraintIds) {
      final constraint = constraints[constraintId];
      if (constraint == null) continue;
      ids.addAll(describeConstraint(constraint, lineStartPointId, lineEndPointId).pointIds);
    }
    return ids;
  }

  /// Phase 3 bug-fix round: a Line carrying *both* a Vertical and a
  /// Horizontal Constraint is geometrically nonsensical (its two endpoints
  /// would have to share both their x and their y - a zero-length Line) -
  /// confirmed directly against py-slvs that this *does* still converge
  /// (it just collapses the Line to a degenerate point, `dof: 2`, not a
  /// solve failure), so [backendFlaggedOverConstrainedPointIds] above does not catch it. Same for a
  /// Line pair carrying both a Parallel and a Perpendicular Constraint
  /// between them - two Lines cannot be both. Both are flagged red
  /// unconditionally, independent of whatever the solver actually does
  /// with them.
  Set<String> get degenerateConstraintPointIds {
    final verticalLineIds = <String>{};
    final horizontalLineIds = <String>{};
    final parallelPairs = <String>{};
    final perpendicularPairs = <String>{};
    String pairKey(String a, String b) => ([a, b]..sort()).join('|');
    for (final constraint in constraints.values) {
      if (constraint is VerticalConstraintDto) verticalLineIds.add(constraint.lineId);
      if (constraint is HorizontalConstraintDto) horizontalLineIds.add(constraint.lineId);
      if (constraint is ParallelConstraintDto) {
        parallelPairs.add(pairKey(constraint.line1Id, constraint.line2Id));
      }
      if (constraint is PerpendicularConstraintDto) {
        perpendicularPairs.add(pairKey(constraint.line1Id, constraint.line2Id));
      }
    }
    final degenerateLineIds = verticalLineIds.intersection(horizontalLineIds);
    final degeneratePairKeys = parallelPairs.intersection(perpendicularPairs);

    final ids = <String>{};
    for (final lineId in degenerateLineIds) {
      final line = lines[lineId];
      if (line == null) continue;
      ids.addAll([line.startPointId, line.endPointId]);
    }
    if (degeneratePairKeys.isNotEmpty) {
      for (final line in lines.values) {
        for (final otherLine in lines.values) {
          if (line.id == otherLine.id) continue;
          if (degeneratePairKeys.contains(pairKey(line.id, otherLine.id))) {
            ids.addAll([line.startPointId, line.endPointId, otherLine.startPointId, otherLine.endPointId]);
          }
        }
      }
    }
    return ids;
  }

  /// Whether [pointId] should be treated as over-constrained by either of
  /// the two red sources `sketch_canvas.dart` renders from -
  /// [backendFlaggedOverConstrainedPointIds] or
  /// [degenerateConstraintPointIds] (there is no client-side count any more). The single check [beginPointDrag]/
  /// [beginLineDrag] use to refuse a grab, kept in sync with whatever the
  /// canvas colours red so a Point is never draggable while it's visibly
  /// flagged.
  bool isPointForcedOverConstrained(String pointId) =>
      backendFlaggedOverConstrainedPointIds.contains(pointId) || degenerateConstraintPointIds.contains(pointId);

  /// [anchorPointIds] passes through to [SketchApiClient.solveAndRefresh] -
  /// see that method's doc comment. Defaults to none, which every call site
  /// except the drag-drop endings below wants (equal freedom for every
  /// Point).
  ///
  /// Phase 0 round-trip reduction: this is the finish-tail's single call -
  /// every prior `_solveAndTrackDof` + [_refreshAllPoints] +
  /// [_refreshConstraints] triple collapses into this one request, since
  /// [SketchApiClient.solveAndRefresh] already returns the post-solve
  /// Points/Constraints/profile alongside the solve result itself.
  Future<void> _solveAndTrackDof({
    List<String> anchorPointIds = const [],
    Map<String, (double, double)> pointUpdates = const {},
  }) async {
    // A Point an entity now uses is no longer a loose draw-tool Point to take
    // back if the tool is cancelled (see [_transientPointUndo]).
    _transientPointUndo.removeWhere((id, _) => !points.containsKey(id) || _pointOwnsEntities(id));
    _unsolvedConstraintUndo.clear();
    final result =
        await _api.solveAndRefresh(_sketchId!, anchorPointIds: anchorPointIds, pointUpdates: pointUpdates);
    _dof = result.solve.dof;
    _lastSolveConverged = result.solve.converged;
    _dofIsLowerBound = result.solve.dofIsLowerBound;
    // The freedom answer: a response without a set (an older backend, or an opted-out solve) leaves the last one unchanged; the
    // Points this solve listed are the ones it knows, any other counts as free (see [isPointFree]).
    final freePointIds = result.solve.freePointIds;
    if (freePointIds != null) {
      _freePointIds = freePointIds.toSet();
      _freedomKnownPointIds = {for (final p in result.points) p.id};
    }
    _solverReportedFailedConstraintIds = result.solve.solverReportedFailedConstraintIds;
    final freshIds = result.points.map((p) => p.id).toSet();
    points
      ..removeWhere((id, _) => !freshIds.contains(id))
      ..addEntries(result.points.map((p) => MapEntry(p.id, SketchPointView(id: p.id, x: p.x, y: p.y))));
    _lockedPointIds
      ..clear()
      ..addAll(result.points.where((p) => p.isLocked).map((p) => p.id));
    _referenceDimensions = result.referenceDimensions;
    // W1: a group the backend dissolved (a member or source trimmed, split, extended or deleted) is simply not listed any more: its label goes.
    _setOffsetGroups(result.offsetGroups);
    // A helper the backend cleaned up (nothing depended on it any more) takes its shape out of the local picture too.
    _referenceIds.removeWhere((id) =>
        points.containsKey(id) == false &&
        !lines.containsKey(id) &&
        !circles.containsKey(id) &&
        !arcs.containsKey(id) &&
        !ellipses.containsKey(id) &&
        !ellipseArcs.containsKey(id) &&
        !splines.containsKey(id));
    for (final id in _referenceIds.where((id) => lines.containsKey(id)).toList()) {
      final line = lines[id]!;
      if (!points.containsKey(line.startPointId) || !points.containsKey(line.endPointId)) {
        lines.remove(id);
        _referenceIds.remove(id);
      }
    }
    for (final p in result.points) {
      if (p.isReference) {
        _referenceIds.add(p.id);
      } else {
        _referenceIds.remove(p.id);
      }
    }
    constraints
      ..clear()
      ..addEntries(result.constraints.map((c) => MapEntry(c.id, c)));
    _absorbLabelPlacements(result.constraints);
    _absorbShows(result.constraints);
    // `pointIds.length >= 2` alone (a standalone Circle profile is exactly
    // 2 points: center, radius point) used to also drop every Text-contour
    // loop, since a Text loop's own `pointIds` is always empty (see
    // `ProfileLoopDto.textVertices`'s own doc comment) - `isTextLoop`
    // recognizes those separately now, so a closed Text profile gets the
    // same "ready to extrude" fill overlay every other closed loop does
    // (see `SketchCanvas._paintClosedProfileFill`/`_addLoopBoundary`).
    _closedProfileFills = result.profile.fillableLoops
        .expand((loop) => [loop, ...loop.islands])
        .where((loop) => loop.pointIds.length >= 2 || loop.isTextLoop)
        .toList();
    _profileBranchPointIds = result.profile.branchPointIds;
  }

  /// The conflict rule (DIDSA-VR parity plan 3.3, scope decision 1): solves after [madeIds] (constraints or dimensions the user just made) were created,
  /// and when the solve does not converge takes them straight back out, solves again and puts the reason in [errorMessage]. Returns whether they were kept.
  /// The caller pushes its undo entry only after a true answer, so a taken-back constraint leaves no undo step. [restore] puts back anything the creation
  /// replaced (a linear dimension a horizontal one superseded). A conflict that appears later (a changed value, a moved reference) is not this method's:
  /// it stays, and the failed ids colour the geometry red. A sketch that already failed to solve keeps a new constraint the solver does not blame.
  /// Constraints a drawing path made (an inferred Horizontal, a snap onto a Point or curve, a tangent arc, a concentric tie) whose single finishing solve
  /// has not run yet, each with the undo entry it pushed: [_solveKeeping] takes them back with their entries. Any other solve forgets them (kept).
  final Map<String, Future<void> Function()> _unsolvedConstraintUndo = {};

  /// [_pushUndo] for a constraint a drawing path just made, which that path's finishing [_solveKeeping] may still take back. [inverse] is the
  /// entry when it is more than deleting the constraint.
  void _pushConstraintUndo(String constraintId, [Future<void> Function()? inverse]) {
    final entry = inverse ?? () async => _api.deleteConstraint(_sketchId!, constraintId);
    _pushUndo(entry);
    _unsolvedConstraintUndo[constraintId] = entry;
  }

  Future<bool> _solveKeeping(
    Iterable<String> madeIds, {
    String what = 'constraint',
    Future<void> Function()? restore,
    List<String> anchorPointIds = const [],
    Map<String, (double, double)> pointUpdates = const {},
  }) async {
    final wasConverged = _lastSolveConverged;
    final registered = Map.of(_unsolvedConstraintUndo);
    await _solveAndTrackDof(anchorPointIds: anchorPointIds, pointUpdates: pointUpdates);
    if (_lastSolveConverged) return true;
    final made = [...madeIds, ...registered.keys];
    if (made.isEmpty) return true;
    if (!wasConverged && !_solverReportedFailedConstraintIds.any(made.contains)) return true;
    for (final id in made) {
      await _api.deleteConstraint(_sketchId!, id);
      constraints.remove(id);
    }
    // The drawing paths pushed their undo entries as they went: a taken-back constraint leaves none.
    registered.values.forEach(_undoStack.remove);
    await restore?.call();
    await _solveAndTrackDof();
    // Plain words only: the solver's own `detail` is developer text ("blamed_constraint_ids names the most-recently-added constraint by convention
    // only ...") and is not shown (parity follow-ups F4).
    errorMessage = "The sketch can't satisfy that $what together with the rest, so it was not added.";
    return false;
  }

  /// True when the cursor is close enough to the chain's start Point that
  /// the next tap will close the loop using that Point's id, rather than
  /// creating a new coincident Point.
  bool get isHoveringChainStart {
    if (!chainInProgress || _chainFirstPointId == null) return false;
    if (_chainStartPointId == _chainFirstPointId) {
      return false; // First segment - nothing to close onto yet.
    }
    final start = points[_chainStartPointId];
    if (start == null) return false;
    return _resolveLineEnd(
      start.x,
      start.y,
      anchorPointId: _chainStartPointId,
      excludeId: _chainStartPointId,
      closeOntoId: _chainFirstPointId,
    ).closing;
  }

  /// True when the cursor is close enough to the Sketch's real origin Point
  /// that the next tap should land exactly on it, rather than creating a
  /// new coincident Point - the same snap-radius pattern as
  /// [isHoveringChainStart], applied to the origin instead of a chain start.
  bool get isHoveringOrigin {
    final origin = points[_originPointId];
    if (origin == null) return false;
    final dx = cursorX - origin.x;
    final dy = cursorY - origin.y;
    final radius = _pointSnapRadius;
    return (dx * dx + dy * dy) <= radius * radius;
  }

  final List<SketchSelection> _selectionSet = [];

  /// Every entity in the current multi-entity selection (Stage 13 item 6) -
  /// empty when nothing is selected. Populated by [_handleSelectTap].
  List<SketchSelection> get selectionSet => List.unmodifiable(_selectionSet);

  /// The first entity in [selectionSet], or null if it's empty - kept for
  /// every Stage 12-era single-selection consumer (ribbon heading, the
  /// canvas's selected-entity highlight to a `.contains`-style check, etc.)
  /// that only ever cared about one entity at a time.
  SketchSelection? get selection => _selectionSet.isEmpty ? null : _selectionSet.first;

  bool _ribbonVisible = false;

  /// Whether the contextual flyout panel should be showing - opened by any
  /// qualifying tap (see [_handleSelectTap]), closed as soon as drawing or
  /// dimensioning starts, since the flyout is for acting on a selection/idle
  /// canvas, not for drawing.
  bool get ribbonVisible => _ribbonVisible;

  String? _textBarTextId;

  /// The Text id [TextValueBar] (`sketch_text_bar.dart`) is showing the fields of - null when the bar should be hidden. Its own bit
  /// of state rather than [selection]: the bar stays open if the selection is cleared under it.
  String? get textBarTextId => _textBarTextId;

  void openTextBar(String textId) {
    _dropTextDraft();
    _textBarTextId = textId;
    notifyListeners();
  }

  /// Closes the bar. Whatever it had not saved is dropped.
  void closeTextBar() {
    _dropTextDraft();
    _textBarTextId = null;
    notifyListeners();
  }

  /// The fonts a Text can have, in the order to show them: empty until [loadTextFonts] has an answer.
  List<TextFontDto> textFonts = const [];
  Future<List<TextFontDto>>? _textFontsRequest;

  /// Asks the server for its fonts, once; the answer is kept. A failed request is asked again the next time.
  Future<void> loadTextFonts() async {
    if (textFonts.isNotEmpty) return;
    try {
      final fonts = await (_textFontsRequest ??= _api.listTextFonts());
      if (_disposed) return;
      textFonts = fonts;
    } on ApiException catch (e) {
      _textFontsRequest = null;
      if (_disposed) return;
      errorMessage = e.message;
    }
    notifyListeners();
  }

  // --- The Text bar's live preview --------------------------------------
  //
  // What is typed in the bar is not saved until Done. Meanwhile the server is asked what it would look like, a little after the last
  // change, and that outline is drawn in place of the saved one.

  static const Duration textPreviewDelay = Duration(milliseconds: 250);

  Timer? _textDraftTimer;
  int _textDraftSequence = 0;

  /// What was last given to [previewTextDraft], and the saved fields it was a change of.
  String? _textDraftId;
  TextFields? _textDraft;
  TextFields? _textDraftSaved;

  /// The last answer: the outline, the fields it is of, and the saved fields at the time. It is shown only while the Text is still
  /// saved as that, so an undo or a resize behind the bar is seen at once.
  SketchTextOutline? _textDraftOutline;
  TextFields? _textDraftOutlineFields;
  TextFields? _textDraftOutlineSaved;

  String? _textDraftError;

  /// Why the server will not draw (or save) what is in the bar, such as characters no font has.
  String? get textDraftError => _textDraftError;

  void _dropTextDraft() {
    _textDraftTimer?.cancel();
    _textDraftSequence++; // an answer still on its way is no longer wanted
    _textDraftId = null;
    _textDraft = null;
    _textDraftSaved = null;
    _textDraftOutline = null;
    _textDraftOutlineFields = null;
    _textDraftOutlineSaved = null;
    _textDraftError = null;
  }

  /// Shows [textId] as it would be with [draft], saving nothing. The server is asked [textPreviewDelay] after the last change.
  void previewTextDraft(String textId, TextFields draft) {
    final text = texts[textId];
    if (text == null) return;
    if (textId == _textDraftId && draft == _textDraft && text.fields == _textDraftSaved) return;
    if (draft == text.fields) {
      final wasShown = _textDraftOutline != null || _textDraftError != null;
      _dropTextDraft();
      if (wasShown) notifyListeners();
      return;
    }
    _textDraftTimer?.cancel();
    _textDraftId = textId;
    _textDraft = draft;
    _textDraftSaved = text.fields;
    _textDraftTimer = Timer(textPreviewDelay, () => unawaited(_askTextPreview()));
  }

  Future<void> _askTextPreview() async {
    final textId = _textDraftId;
    final draft = _textDraft;
    final text = texts[textId];
    final anchor = text == null ? null : points[text.anchorPointId];
    if (_sketchId == null || draft == null || text == null || anchor == null) return;
    final sequence = ++_textDraftSequence;
    final saved = text.fields;
    // As an update does, the server refuses characters no font has only when what is drawn changes: a number lets them through.
    final redrawn = draft.changesFrom(saved).keys.any(const {'content', 'font', 'bold', 'italic'}.contains);
    try {
      final preview = await _api.previewText(
        _sketchId!,
        text.anchorPointId,
        draft,
        construction: text.construction,
        number: redrawn ? null : _api.numberOf(text.id),
      );
      if (sequence != _textDraftSequence) return; // a later question has been asked
      _textDraftOutline = _textOutlineFrom(preview, anchor);
      _textDraftOutlineFields = draft;
      _textDraftOutlineSaved = saved;
      _textDraftError = null;
    } on ApiException catch (e) {
      if (sequence != _textDraftSequence) return;
      _textDraftError = _textProblem(e);
    }
    notifyListeners();
  }

  String _textProblem(ApiException e) {
    final message = e.detail?['message'];
    return message is String ? message : e.message;
  }

  /// True while nothing is currently being drawn - no chain in progress, no
  /// circle mid-placement. Hovering/selecting an existing entity, and the
  /// flyout, only ever apply while idle; a bare tap during active drawing
  /// must not trigger either, per the Stage 6 interaction model.
  bool get isIdle =>
      !chainInProgress && !circleInProgress && !arcInProgress && !polygonInProgress && !slotInProgress;

  /// Stage 15 item 1: the live preview of whatever the next tap would
  /// commit, or null when there's nothing in progress to preview (idle, or
  /// [SketchTool.point], which is a single self-terminating tap with
  /// nothing to preview beforehand). Recomputed fresh from [cursorX]/
  /// [cursorY] on every read, so the canvas painter calling this once per
  /// frame is exactly how it stays live.
  DrawGhost? get activeDrawGhost {
    if (_mode != SketchMode.draw) return null;
    final (alignedX, alignedY, _) = _genericAlignment();
    if (alignedX == cursorX && alignedY == cursorY) return _activeToolGhost();
    // The tap will land on the aligned position, so the ghost is built from it: the tool ghosts all read the cursor fields, so they
    // are swapped for the duration of this synchronous call.
    final rawX = cursorX, rawY = cursorY;
    cursorX = alignedX;
    cursorY = alignedY;
    try {
      return _activeToolGhost();
    } finally {
      cursorX = rawX;
      cursorY = rawY;
    }
  }

  DrawGhost? _activeToolGhost() {
    switch (_activeTool) {
      case SketchTool.point:
        return null;
      case SketchTool.line:
        return _lineDrawGhost();
      case SketchTool.circle:
        return _circleDrawGhost();
      case SketchTool.rectangle:
        return _rectangleDrawGhost();
      case SketchTool.arc:
        return _arcDrawGhost();
      case SketchTool.polygon:
        return _polygonDrawGhost();
      case SketchTool.slot:
        return _slotDrawGhost();
      case SketchTool.ellipse:
        return _ellipseDrawGhost();
      case SketchTool.ellipseArc:
        return _ellipseArcDrawGhost();
      case SketchTool.spline:
        return _splineDrawGhost();
      case SketchTool.text:
        // A single, self-terminating tap (see _clickTextTool) - same
        // "nothing to preview beforehand" reasoning as SketchTool.point.
        return null;
    }
  }

  /// Spline's tap sequence is open-ended (see [splineThroughPointIds]'s
  /// own doc comment) - the ghost previews every through-point tapped so
  /// far plus the cursor as a trial next one, as a plain straight-segment
  /// polyline (see [SplineGhost]'s own doc comment for why this doesn't
  /// try to preview the real smooth curve). Null before the first
  /// through-point is placed - nothing to preview yet.
  DrawGhost? _splineDrawGhost() {
    if (_splineThroughPointIds.isEmpty) return null;
    final throughPoints = <(double, double)>[];
    for (final id in _splineThroughPointIds) {
      final point = points[id];
      if (point == null) return null;
      throughPoints.add((point.x, point.y));
    }
    return SplineGhost(throughPoints: throughPoints, cursor: (cursorX, cursorY));
  }

  /// Ellipse's tap sequence is center, then major-axis point, then minor
  /// radius - one stage further than Circle's center-then-radius,
  /// mirroring Arc's center-then-start-then-end shape. While only the
  /// center is placed, there's no major radius/rotation yet, so the
  /// preview is a plain [CircleGhost] (identical to Circle/Arc's own
  /// first stage). Once the major-axis point is also placed, the minor
  /// radius is set by the cursor's *perpendicular* distance from the
  /// major axis (see [_perpendicularDistanceToLine], the same helper
  /// Slot's width stage uses) - dragging along the major axis itself
  /// doesn't widen the ellipse, only moving away from it does. Clamped to
  /// never exceed the major radius, so the ghost never previews something
  /// a confirming tap couldn't actually create (`gp_Elips` - and the
  /// backend's own validation - requires majorRadius >= minorRadius).
  DrawGhost? _ellipseDrawGhost() {
    final centerId = _ellipseCenterPointId;
    if (centerId == null) return null;
    final center = points[centerId];
    if (center == null) return null;

    final majorId = _ellipseMajorPointId;
    if (majorId == null) {
      return CircleGhost(centerX: center.x, centerY: center.y, edgeX: cursorX, edgeY: cursorY);
    }
    final major = points[majorId];
    if (major == null) return null;

    final axes = _resolveEllipseAxes(center.x, center.y, major.x, major.y, cursorX, cursorY);
    if (axes == null) return null;
    final (majorX, majorY, minorRadius) = axes;
    return EllipseGhost(
      centerX: center.x,
      centerY: center.y,
      majorX: majorX,
      majorY: majorY,
      minorRadius: minorRadius,
    );
  }

  /// Bug fix (on-device feedback: "when placing an elipse, it's impossible
  /// for the second axis to be larger than the first axis - either axis
  /// should be able to be major or minor"): the tapped major-axis Point
  /// (`placedMajorX`/`placedMajorY`) always used to stay "major" no matter
  /// what, with the third tap's own perpendicular distance silently
  /// clamped down via `math.min` if it would have exceeded it - order-
  /// based labeling, not length-based. Returns the axis that should
  /// actually be treated as major (by length, not tap order) - unchanged
  /// (`placedMajorX`/`placedMajorY`, `rawMinorRadius`) when the placed axis
  /// is still the longer one, or the *perpendicular* axis (recomputed as a
  /// real point position, not just a swapped scalar - callers that create/
  /// move a real Point need the position, not only the value) when the
  /// cursor's own perpendicular distance turns out to be longer, with the
  /// originally-placed axis's own length becoming the new minor radius.
  /// `major ≥ minor` still holds either way - required downstream by
  /// OCCT's own `gp_Elips` (see the backend `Ellipse`/`add_ellipse`
  /// docstrings) - this only changes *which* axis satisfies it. Null if
  /// degenerate (placed axis or the perpendicular one is ~0).
  (double majorX, double majorY, double minorRadius)? _resolveEllipseAxes(
    double centerX,
    double centerY,
    double placedMajorX,
    double placedMajorY,
    double cursorXArg,
    double cursorYArg,
  ) {
    final placedDx = placedMajorX - centerX;
    final placedDy = placedMajorY - centerY;
    final placedRadius = math.sqrt(placedDx * placedDx + placedDy * placedDy);
    if (placedRadius < 1e-9) return null;
    final rawMinorRadius =
        _perpendicularDistanceToLine(cursorXArg, cursorYArg, centerX, centerY, placedMajorX, placedMajorY);
    if (rawMinorRadius == null || rawMinorRadius < 1e-9) return null;
    if (rawMinorRadius <= placedRadius) {
      return (placedMajorX, placedMajorY, rawMinorRadius);
    }
    // Swap: the perpendicular axis is actually the longer one - it becomes
    // the new major axis (the tapped Point's own axis becomes minor
    // instead). Recomputed as the actual perpendicular *projection* of the
    // cursor (not the raw cursor position itself), matching how
    // rawMinorRadius above was already derived via perpendicular
    // projection, not raw cursor-to-centre distance.
    final placedDirX = placedDx / placedRadius;
    final placedDirY = placedDy / placedRadius;
    final perpDirX = -placedDirY;
    final perpDirY = placedDirX;
    final cursorDx = cursorXArg - centerX;
    final cursorDy = cursorYArg - centerY;
    final perpComponent = cursorDx * perpDirX + cursorDy * perpDirY;
    return (centerX + perpDirX * perpComponent, centerY + perpDirY * perpComponent, placedRadius);
  }

  /// Ellipse-arc's tap sequence is center, then major-axis point, then
  /// minor radius, then start angle, then end angle - two stages further
  /// than Ellipse's own 3-stage sequence, the same "+2 for start/end" shape
  /// Arc adds on top of Circle's center-then-radius. The first two stages
  /// preview identically to Ellipse's own (plain [CircleGhost], then plain
  /// [EllipseGhost] once the shape is fixed); once the shape is fixed a
  /// third time (minor radius also placed), the preview becomes an
  /// [EllipseArcGhost] whose end angle tracks the cursor's own parametric
  /// angle (see [_ellipseParametricAngle]) - swapped with the fixed start
  /// angle on a net clockwise sweep, mirroring [_arcDrawGhost]'s identical
  /// swap via [_arcSweepAccumulator].
  DrawGhost? _ellipseArcDrawGhost() {
    final centerId = _ellipseArcCenterPointId;
    if (centerId == null) return null;
    final center = points[centerId];
    if (center == null) return null;

    final majorId = _ellipseArcMajorPointId;
    if (majorId == null) {
      return CircleGhost(centerX: center.x, centerY: center.y, edgeX: cursorX, edgeY: cursorY);
    }
    final major = points[majorId];
    if (major == null) return null;

    final majorRadius = math.sqrt(math.pow(major.x - center.x, 2) + math.pow(major.y - center.y, 2));
    if (majorRadius < 1e-9) return null;

    final fixedMinorRadius = _ellipseArcMinorRadius;
    if (fixedMinorRadius == null) {
      final rawMinorRadius = _perpendicularDistanceToLine(cursorX, cursorY, center.x, center.y, major.x, major.y);
      if (rawMinorRadius == null || rawMinorRadius < 1e-9) return null;
      return EllipseGhost(
        centerX: center.x,
        centerY: center.y,
        majorX: major.x,
        majorY: major.y,
        minorRadius: math.min(rawMinorRadius, majorRadius),
      );
    }

    final cursorAngle =
        _ellipseParametricAngle(center.x, center.y, major.x, major.y, fixedMinorRadius, cursorX, cursorY);
    final fixedStartAngle = _ellipseArcStartAngle;
    if (fixedStartAngle == null) {
      // Shape fixed, sweep not yet started: a zero-sweep preview at the
      // cursor's own current angle, mirroring how Arc's own first stage
      // (only center placed) shows a plain radius-only preview.
      return EllipseArcGhost(
        centerX: center.x,
        centerY: center.y,
        majorX: major.x,
        majorY: major.y,
        minorRadius: fixedMinorRadius,
        startAngle: cursorAngle,
        endAngle: cursorAngle,
      );
    }

    final sweptClockwise = _ellipseArcSweepAccumulator < 0;
    return EllipseArcGhost(
      centerX: center.x,
      centerY: center.y,
      majorX: major.x,
      majorY: major.y,
      minorRadius: fixedMinorRadius,
      startAngle: sweptClockwise ? cursorAngle : fixedStartAngle,
      endAngle: sweptClockwise ? fixedStartAngle : cursorAngle,
    );
  }

  /// Slot's tap sequence is centerline-start, then centerline-end, then
  /// width - one stage further than Arc's. While only the first center is
  /// placed, there's no orientation yet, so the preview is a plain
  /// [LineGhost] tracking the trial centerline (reusing that type rather
  /// than inventing a redundant one). Once both centers are placed, the
  /// width is set by the cursor's *perpendicular* distance from the
  /// centerline (see [_perpendicularDistanceToLine]) - dragging along the
  /// centerline itself doesn't widen the slot, only moving away from it
  /// does, matching how a real slot tool measures width.
  DrawGhost? _slotDrawGhost() {
    final c1Id = _slotCenter1PointId;
    if (c1Id == null) return null;
    final c1 = points[c1Id];
    if (c1 == null) return null;

    final c2Id = _slotCenter2PointId;
    if (c2Id == null) {
      return LineGhost(startX: c1.x, startY: c1.y, endX: cursorX, endY: cursorY);
    }
    final c2 = points[c2Id];
    if (c2 == null) return null;

    final radius = _perpendicularDistanceToLine(cursorX, cursorY, c1.x, c1.y, c2.x, c2.y);
    if (radius == null || radius < 1e-9) return null;
    final corners = _slotCorners(c1.x, c1.y, c2.x, c2.y, radius);
    if (corners == null) return null;
    return SlotGhost(
      center1X: c1.x,
      center1Y: c1.y,
      center2X: c2.x,
      center2Y: c2.y,
      a: corners.a,
      b: corners.b,
      c: corners.c,
      d: corners.d,
    );
  }

  /// The unsigned perpendicular distance from ([px], [py]) to the
  /// *infinite* line through ([ax], [ay])/([bx], [by]) - unlike
  /// [_distanceToSegment], this is never clamped to the segment's own
  /// endpoints, since a Slot's width is measured from the centerline's
  /// full extent, not just the nearer end. Null if `a`/`b` coincide (no
  /// line to measure against).
  double? _perpendicularDistanceToLine(
    double px,
    double py,
    double ax,
    double ay,
    double bx,
    double by,
  ) {
    final dx = bx - ax;
    final dy = by - ay;
    final length = math.sqrt(dx * dx + dy * dy);
    if (length < 1e-9) return null;
    final cross = (px - ax) * dy - (py - ay) * dx;
    return (cross / length).abs();
  }

  /// The 4 corners of a Slot's boundary - `a`/`b` are the near/far
  /// (relative to center 2) ends of the straight side on one side of the
  /// centerline through ([c1x], [c1y])/([c2x], [c2y]), `c`/`d` the other
  /// side's, each offset [radius] perpendicular to that centerline. Fixed
  /// so that Arc 1 (center 1, sweeping `a` -> `b`) and Arc 2 (center 2,
  /// sweeping `c` -> `d`) each bulge *away* from the other center under
  /// this file's CCW-in-sketch-space Arc convention (see the backend's
  /// `app.sketch.models.Arc` docstring) - [_clickSlotTool] relies on this
  /// exact pairing, verified against a real OCC extrude of the same
  /// construction in the backend's own Arc tests. Null if the centerline
  /// is degenerate (the two centers coincide) or [radius] is zero.
  ({(double, double) a, (double, double) b, (double, double) c, (double, double) d})? _slotCorners(
    double c1x,
    double c1y,
    double c2x,
    double c2y,
    double radius,
  ) {
    if (radius < 1e-9) return null;
    final dx = c2x - c1x;
    final dy = c2y - c1y;
    final length = math.sqrt(dx * dx + dy * dy);
    if (length < 1e-9) return null;
    final dirX = dx / length;
    final dirY = dy / length;
    final normalX = -dirY;
    final normalY = dirX;
    return (
      a: (c1x + normalX * radius, c1y + normalY * radius),
      b: (c1x - normalX * radius, c1y - normalY * radius),
      c: (c2x - normalX * radius, c2y - normalY * radius),
      d: (c2x + normalX * radius, c2y + normalY * radius),
    );
  }

  /// Polygon's tap sequence is center, then first vertex - self-terminating
  /// in exactly 2 taps, same as [CircleConstructionMethod.centerRadius].
  /// While only the center is placed, there's no radius/rotation yet, so
  /// there's nothing to preview at all (unlike Arc/Circle, which show a
  /// plain circle first - a Polygon has no meaningful "just a center"
  /// preview shape). Once aiming the first vertex, the full N-vertex
  /// outline previews live via [_polygonVertices].
  DrawGhost? _polygonDrawGhost() {
    final centerId = _polygonCenterPointId;
    if (centerId == null) return null;
    final center = points[centerId];
    if (center == null) return null;
    final dx = cursorX - center.x;
    final dy = cursorY - center.y;
    if (math.sqrt(dx * dx + dy * dy) < 1e-9) return null;
    return PolygonGhost(
      centerX: center.x,
      centerY: center.y,
      vertices: _polygonVertices(center.x, center.y, cursorX, cursorY, _polygonSides),
      showGuideCircles: _createPolygonReferenceCircles,
    );
  }

  /// [sides] vertices of a regular polygon centered at ([centerX],
  /// [centerY]), starting at ([firstX], [firstY]) - which fixes both the
  /// circumradius and rotation - and proceeding counter-clockwise at even
  /// `360/sides` degree increments. Shared by [_polygonDrawGhost]'s live
  /// preview and [_clickPolygonTool]'s actual placement, so the Polygon
  /// that gets created always exactly matches whatever the ghost last
  /// showed. Callers are responsible for checking ([firstX], [firstY]) is
  /// not coincident with the center themselves (a zero radius has no
  /// defined rotation) - this always returns [sides] entries, degenerate
  /// (all at center) or not.
  List<(double, double)> _polygonVertices(
    double centerX,
    double centerY,
    double firstX,
    double firstY,
    int sides,
  ) {
    final dx = firstX - centerX;
    final dy = firstY - centerY;
    final radius = math.sqrt(dx * dx + dy * dy);
    final baseAngle = math.atan2(dy, dx);
    return [
      for (var i = 0; i < sides; i++)
        (
          centerX + radius * math.cos(baseAngle + 2 * math.pi * i / sides),
          centerY + radius * math.sin(baseAngle + 2 * math.pi * i / sides),
        ),
    ];
  }

  /// Arc's tap sequence is center, then start, then end - one stage
  /// further than Circle's center-then-radius. While only the center is
  /// placed, the radius isn't fixed yet, so the preview is a plain
  /// [CircleGhost] (identical to Circle's own first stage - reusing that
  /// type rather than inventing a redundant one). Once the start Point is
  /// also placed, the radius is fixed and the preview becomes an
  /// [ArcGhost] whose end is the cursor's direction from center projected
  /// onto that same circle (see [_pointOnCircleTowardCursor]) - never the
  /// raw cursor position, so what's previewed always matches what a
  /// confirming tap would actually create.
  DrawGhost? _arcDrawGhost() {
    final centerId = _arcCenterPointId;
    if (centerId == null) return null;
    final center = points[centerId];
    if (center == null) return null;

    final startId = _arcStartPointId;
    if (startId == null) {
      return CircleGhost(centerX: center.x, centerY: center.y, edgeX: cursorX, edgeY: cursorY);
    }
    final start = points[startId];
    if (start == null) return null;

    final end = _pointOnCircleTowardCursor(center.x, center.y, start.x, start.y);
    if (end == null) return null;
    // On-device feedback: a net clockwise sweep since the start Point was
    // placed (see [_arcSweepAccumulator]) swaps which end reads as
    // "start"/"end" for preview purposes - matching [_clickArcTool]'s own
    // swap - so the ghost always shows the same small clockwise-looking arc
    // a confirming tap would actually create, not its complementary
    // near-360-degree counter-clockwise sweep.
    final sweptClockwise = _arcSweepAccumulator < 0;
    return ArcGhost(
      centerX: center.x,
      centerY: center.y,
      startX: sweptClockwise ? end.$1 : start.x,
      startY: sweptClockwise ? end.$2 : start.y,
      endX: sweptClockwise ? start.x : end.$1,
      endY: sweptClockwise ? start.y : end.$2,
    );
  }

  /// A point on the circle centered at ([centerX], [centerY]) with radius
  /// `dist(center, start)`, in the direction of the current cursor from
  /// center - or null if the radius is degenerate (start coincides with
  /// center) or the cursor is exactly on center (no defined direction).
  /// Shared by [_arcDrawGhost]'s live preview and [_clickArcTool]'s actual
  /// placement, so the Arc that gets created always exactly matches
  /// whatever the ghost last showed.
  (double, double)? _pointOnCircleTowardCursor(double centerX, double centerY, double startX, double startY) {
    final radius = math.sqrt(math.pow(startX - centerX, 2) + math.pow(startY - centerY, 2));
    if (radius < 1e-9) return null;
    final dx = cursorX - centerX;
    final dy = cursorY - centerY;
    final cursorDistance = math.sqrt(dx * dx + dy * dy);
    if (cursorDistance < 1e-9) return null;
    return (centerX + radius * dx / cursorDistance, centerY + radius * dy / cursorDistance);
  }

  /// The ellipse's own parametric angle (radians, 0 at the major axis,
  /// increasing counter-clockwise in the ellipse's own rotated frame -
  /// matching the backend's `EllipseArc.local_angle`) that ([x], [y])
  /// radially projects to - shared by the ellipse-arc draw tool's ghost
  /// preview, its actual placement, and [_entityAt]'s own EllipseArc hit-
  /// test block. Not a plain polar `atan2` - see that method's own
  /// EllipseArc block for why the two differ off the 4 axis points.
  double _ellipseParametricAngle(
    double centerX,
    double centerY,
    double majorX,
    double majorY,
    double minorRadius,
    double x,
    double y,
  ) {
    final majorRadius = math.sqrt(math.pow(majorX - centerX, 2) + math.pow(majorY - centerY, 2));
    final rotation = math.atan2(majorY - centerY, majorX - centerX);
    final dx = x - centerX, dy = y - centerY;
    final cosR = math.cos(-rotation), sinR = math.sin(-rotation);
    final u = dx * cosR - dy * sinR;
    final v = dx * sinR + dy * cosR;
    return math.atan2(v / minorRadius, u / majorRadius);
  }

  DrawGhost? _lineDrawGhost() {
    switch (_lineMethod) {
      case LineConstructionMethod.endToEnd:
        final startId = _chainStartPointId;
        if (startId == null) return null;
        final start = points[startId];
        if (start == null) return null;
        if (_tangentArcModeEnabled) {
          final continuation = _tangentArcContinuation(startId, cursorX, cursorY);
          if (continuation != null) {
            final (_, centerX, centerY, anchorX, anchorY) = continuation;
            return ArcGhost(
              centerX: centerX,
              centerY: centerY,
              startX: anchorX,
              startY: anchorY,
              endX: cursorX,
              endY: cursorY,
            );
          }
        }
        final target = _lineEndTarget()!;
        return LineGhost(startX: start.x, startY: start.y, endX: target.x, endY: target.y);
      case LineConstructionMethod.midpoint:
        final midX = _midpointAnchorX;
        final midY = _midpointAnchorY;
        if (midX == null || midY == null) return null;
        // Mirrors the real Line _clickMidpointLineTool would create: the
        // cursor becomes one end, its mirror image through the anchor the
        // other.
        final target = _lineEndTarget()!;
        return LineGhost(
          startX: 2 * midX - target.x,
          startY: 2 * midY - target.y,
          endX: target.x,
          endY: target.y,
        );
    }
  }

  /// Phase 6.1: the axis a Line from ([x0], [y0]) to the cursor at
  /// ([x1], [y1]) would snap to, or null if its angle is more than
  /// [lineSnapAngleDegrees] from both horizontal and vertical. Degenerate
  /// (near-zero-length) segments never snap - there's no meaningful angle
  /// to measure yet.
  LineSnapAxis? _lineSnapAxis(double x0, double y0, double x1, double y1) {
    final dx = x1 - x0;
    final dy = y1 - y0;
    if (math.sqrt(dx * dx + dy * dy) < 1e-9) return null;
    final angleFromHorizontal = math.atan2(dy.abs(), dx.abs()) * 180 / math.pi;
    if (angleFromHorizontal <= lineSnapAngleDegrees) return LineSnapAxis.horizontal;
    if (angleFromHorizontal >= 90 - lineSnapAngleDegrees) return LineSnapAxis.vertical;
    return null;
  }

  /// The cursor position to actually draw/place the line's free end at,
  /// snapped onto ([x0], [y0])'s horizontal/vertical line through it when
  /// [_lineSnapAxis] reports one - otherwise the raw cursor position.
  (double, double) _snappedLineEnd(double x0, double y0, double x1, double y1) {
    switch (_lineSnapAxis(x0, y0, x1, y1)) {
      case LineSnapAxis.horizontal:
        return (x1, y0);
      case LineSnapAxis.vertical:
        return (x0, y1);
      case null:
        return (x1, y1);
    }
  }

  /// Phase 6.1: which axis the Line tool's current in-progress segment (if
  /// any) is snapped to - the canvas reads this to color the ghost
  /// preview, mirroring the existing point/chain-start snap-highlight
  /// pattern ([isHoveringChainStart]).
  LineSnapAxis? get activeLineSnapAxis {
    if (_mode != SketchMode.draw || _activeTool != SketchTool.line) return null;
    switch (_lineMethod) {
      case LineConstructionMethod.endToEnd:
        final startId = _chainStartPointId;
        if (startId == null) return null;
        final start = points[startId];
        if (start == null) return null;
        return _lineSnapAxis(start.x, start.y, cursorX, cursorY);
      case LineConstructionMethod.midpoint:
        final midX = _midpointAnchorX;
        final midY = _midpointAnchorY;
        if (midX == null || midY == null) return null;
        return _lineSnapAxis(midX, midY, cursorX, cursorY);
    }
  }

  /// Session N: [_combinedLineInference] for the Line tool's current
  /// in-progress segment - exactly [activeLineSnapAxis]'s own shape
  /// (recomputed fresh from the anchor + cursor on every read), extended
  /// to also report the newer parallel/perpendicular/tangent/point-on-
  /// curve candidates. The canvas reads this - not [activeLineSnapAxis]
  /// directly - to color/decorate the live ghost preview, since this is
  /// the superset that already folds H/V in at the bottom of the priority
  /// order; [activeLineSnapAxis] itself stays exactly as it was, both for
  /// its own existing test coverage and because [_combinedLineInference]
  /// is built directly on top of it.
  LineInference? get activeLineInference {
    if (_mode != SketchMode.draw || _activeTool != SketchTool.line) return null;
    switch (_lineMethod) {
      case LineConstructionMethod.endToEnd:
        final startId = _chainStartPointId;
        if (startId == null) return null;
        if (points[startId] == null) return null;
        return _lineEndTarget()?.inference;
      case LineConstructionMethod.midpoint:
        if (_midpointAnchorX == null || _midpointAnchorY == null) return null;
        return _lineEndTarget()?.inference;
    }
  }

  /// How close, in screen pixels, the cursor must be to the x or y of another Point for an alignment guide to engage.
  static const double alignmentSnapPixels = 7.0;

  /// [alignmentSnapPixels] in sketch units at the reported zoom, or the flat [snapRadius] until a view reports one.
  double get _alignmentRadius {
    final pixelsPerUnit = _reportedPixelsPerUnit;
    return pixelsPerUnit == null ? snapRadius : alignmentSnapPixels / pixelsPerUnit;
  }

  /// Points that never act as an alignment reference: circle and ellipse cardinal points would only add noise.
  Set<String> get _alignmentExcludedPointIds => {
        for (final circle in circles.values) ...circle.cardinalPointIds,
        for (final ellipse in ellipses.values) ...[
          ellipse.majorPointId,
          ellipse.majorPointNegId,
          ellipse.minorPointId,
          ellipse.minorPointNegId,
        ],
      };

  /// Lines ([x], [y]) up with the nearest existing Points: vertically with the Point whose x is within [_alignmentRadius] of [x]
  /// (nearest along y wins), horizontally likewise, each axis independent and both able to apply at once from two different
  /// Points. [alignX]/[alignY] switch an axis off (a Line's own H/V already fixes one). Returns the snapped position and the guides;
  /// no guides when nothing lines up or inference is suppressed.
  (double, double, List<AlignmentGuide>) _alignToPoints(
    double x,
    double y, {
    Set<String> excludeIds = const {},
    bool alignX = true,
    bool alignY = true,
  }) {
    if (_inferenceSuppressed) return (x, y, const []);
    final radius = _alignmentRadius;
    final skip = _alignmentExcludedPointIds;
    SketchPointView? vertical; // shares x
    SketchPointView? horizontal; // shares y
    for (final point in points.values) {
      if (excludeIds.contains(point.id) || skip.contains(point.id)) continue;
      if (alignX && (point.x - x).abs() <= radius) {
        if (vertical == null || (point.y - y).abs() < (vertical.y - y).abs()) vertical = point;
      }
      if (alignY && (point.y - y).abs() <= radius) {
        if (horizontal == null || (point.x - x).abs() < (horizontal.x - x).abs()) horizontal = point;
      }
    }
    final alignedX = vertical?.x ?? x;
    final alignedY = horizontal?.y ?? y;
    return (alignedX, alignedY, [
      if (vertical != null) AlignmentGuide(vertical.x, vertical.y, alignedX, alignedY),
      if (horizontal != null) AlignmentGuide(horizontal.x, horizontal.y, alignedX, alignedY),
    ]);
  }

  /// Where a Line's first point or a Point-tool Point is placed from the cursor: the raw cursor when it lands on an existing Point, a
  /// Line midpoint or a curve (those snaps win), otherwise lined up with other Points ([_alignToPoints]).
  (double, double, List<AlignmentGuide>) _placementTarget() {
    if (_existingPointIdNear(cursorX, cursorY) != null ||
        _nearestLineMidpointId(cursorX, cursorY, snapRadius) != null ||
        _pointOnCurveTarget(cursorX, cursorY) != null) {
      return (cursorX, cursorY, const []);
    }
    return _alignToPoints(cursorX, cursorY);
  }

  /// Whether the active tool's next tap places a Point that lines up with other Points through [_genericAlignment]: every draw tool but
  /// Point and Line (which do it in their own paths, [_placementTarget] and [_resolveLineEnd]) and Text, plus the midpoint-method
  /// Line's anchor. Taps that only measure (a radius, a sweep end, a width, the minor radius) never align.
  bool get _usesGenericAlignment {
    switch (_activeTool) {
      case SketchTool.circle:
        // Centre-radius: only the centre is a point placement (the second tap measures a radius).
        return _circleMethod == CircleConstructionMethod.threePoint || !circleInProgress;
      case SketchTool.rectangle:
        return _rectangleMethod != RectangleConstructionMethod.threePoint || _rectSecondPointId == null;
      case SketchTool.arc:
        // Centre and start Point; the end tap only picks the sweep.
        return _arcCenterPointId == null || _arcStartPointId == null;
      case SketchTool.polygon:
        return true;
      case SketchTool.slot:
        // Both centres; the third tap only sets the width.
        return _slotCenter1PointId == null || _slotCenter2PointId == null;
      case SketchTool.ellipse:
        return _ellipseCenterPointId == null || _ellipseMajorPointId == null;
      case SketchTool.ellipseArc:
        return _ellipseArcCenterPointId == null || _ellipseArcMajorPointId == null;
      case SketchTool.spline:
        return true;
      case SketchTool.line:
        return _lineMethod == LineConstructionMethod.midpoint && _midpointAnchorX == null;
      case SketchTool.point:
      case SketchTool.text:
        return false;
    }
  }

  /// The cursor lined up with other Points for the tools in [_usesGenericAlignment], else the raw cursor. A Point, Line-midpoint or
  /// curve snap under the raw cursor wins (see [_placementTarget]).
  (double, double, List<AlignmentGuide>) _genericAlignment() =>
      _usesGenericAlignment ? _placementTarget() : (cursorX, cursorY, const []);

  /// The alignment guides the active draw tool shows right now: dashed lines from the Points the cursor
  /// lines up with to the position a tap would place. Empty outside draw mode.
  List<AlignmentGuide> get activeAlignmentGuides {
    if (_mode != SketchMode.draw) return const [];
    switch (_activeTool) {
      case SketchTool.line:
        final anchored = _lineMethod == LineConstructionMethod.endToEnd
            ? chainInProgress
            : _midpointAnchorX != null && _midpointAnchorY != null;
        return anchored ? (_lineEndTarget()?.guides ?? const []) : _placementTarget().$3;
      case SketchTool.point:
        return _placementTarget().$3;
      default:
        return _genericAlignment().$3;
    }
  }

  /// Where the Line tool's in-progress segment ends right now, for the current [_lineMethod]: null before the first tap. The ghost
  /// ([activeDrawGhost]), the snap markers ([isHoveringChainStart], [snapCandidatePointId], [activeLineInference]) and the commit all
  /// read this, so what is drawn and what is placed always agree.
  _LineEndTarget? _lineEndTarget() {
    switch (_lineMethod) {
      case LineConstructionMethod.endToEnd:
        final startId = _chainStartPointId;
        final start = startId == null ? null : points[startId];
        if (start == null) return null;
        return _resolveLineEnd(
          start.x,
          start.y,
          anchorPointId: startId,
          excludeId: startId,
          closeOntoId: startId == _chainFirstPointId ? null : _chainFirstPointId,
        );
      case LineConstructionMethod.midpoint:
        final midX = _midpointAnchorX;
        final midY = _midpointAnchorY;
        if (midX == null || midY == null) return null;
        return _resolveLineEnd(midX, midY);
    }
  }

  /// The free end of a Line from ([x0], [y0]) to the cursor, in priority order:
  ///  1. The cursor is within [_pointSnapRadius] of [closeOntoId] (the chain's first Point: close the loop) or of another existing
  ///     Point other than [excludeId]: that Point wins.
  ///  2. Otherwise the [_combinedLineInference] (or plain H/V) snapped end; if that lands within [_pointSnapRadius] of the first or
  ///     another existing Point, that Point wins, else a new Point goes at the snapped position (not the raw cursor).
  /// Closing the loop adds Horizontal/Vertical when the closing segment is within [lineSnapAngleDegrees] of an axis; nothing else is
  /// inferred for it (its slope is dictated by the loop).
  _LineEndTarget _resolveLineEnd(
    double x0,
    double y0, {
    String? anchorPointId,
    String? excludeId,
    String? closeOntoId,
  }) {
    final radius = _pointSnapRadius;
    final first = closeOntoId == null ? null : points[closeOntoId];
    bool near(SketchPointView p, double x, double y) => (x - p.x) * (x - p.x) + (y - p.y) * (y - p.y) <= radius * radius;

    _LineEndTarget closing(SketchPointView first) {
      LineInference? inference;
      final axis = _inferenceSuppressed ? null : _lineSnapAxis(x0, y0, first.x, first.y);
      if (axis != null) {
        inference = LineInference(
          kind: axis == LineSnapAxis.horizontal ? LineInferenceKind.horizontal : LineInferenceKind.vertical,
          snappedX: first.x,
          snappedY: first.y,
          markerX: first.x,
          markerY: first.y,
        );
      }
      return _LineEndTarget(first.x, first.y, pointId: first.id, closing: true, inference: inference);
    }

    if (first != null && near(first, cursorX, cursorY)) return closing(first);
    final rawId = _existingPointIdNear(cursorX, cursorY, excludeId: excludeId);
    if (rawId != null) {
      final p = points[rawId]!;
      return _LineEndTarget(p.x, p.y, pointId: rawId);
    }

    final inference = _combinedLineInference(x0, y0, cursorX, cursorY, anchorPointId: anchorPointId);
    final (snappedX, snappedY) = inference != null
        ? (inference.snappedX, inference.snappedY)
        : (_inferenceSuppressed ? (cursorX, cursorY) : _snappedLineEnd(x0, y0, cursorX, cursorY));
    // Alignment with other Points ranks above parallel/perpendicular/collinear and below tangent/point-on-curve; a Line's own H/V
    // already fixes one axis, so alignment only adds the other.
    var endX = snappedX;
    var endY = snappedY;
    var endInference = inference;
    var guides = const <AlignmentGuide>[];
    final kind = inference?.kind;
    if (kind != LineInferenceKind.tangent && kind != LineInferenceKind.pointOnCurve) {
      final (alignedX, alignedY, alignedGuides) = _alignToPoints(
        snappedX,
        snappedY,
        excludeIds: {if (excludeId != null) excludeId},
        alignX: kind != LineInferenceKind.vertical,
        alignY: kind != LineInferenceKind.horizontal,
      );
      if (alignedGuides.isNotEmpty) {
        endX = alignedX;
        endY = alignedY;
        guides = alignedGuides;
        if (kind != LineInferenceKind.horizontal && kind != LineInferenceKind.vertical) endInference = null;
      }
    }
    if (first != null && near(first, endX, endY)) return closing(first);
    final snappedId = _existingPointIdNear(endX, endY, excludeId: excludeId);
    if (snappedId != null) {
      final p = points[snappedId]!;
      return _LineEndTarget(p.x, p.y, pointId: snappedId);
    }
    return _LineEndTarget(endX, endY, inference: endInference, guides: guides);
  }

  /// Session N: the single highest-priority auto-constraint candidate for
  /// a Line from ([x0], [y0]) to the cursor at ([x1], [y1]) - the
  /// generalization of [_lineSnapAxis] this feature adds. Fixed priority
  /// order (product decision - no disambiguation picker): an
  /// existing-Point merge wins outright and is never reported here at all
  /// (it's handled upstream, structurally, by [_pointIdAtCursor]/
  /// [_existingPointIdNear] reusing the same Point id rather than this
  /// class ever creating a competing constraint - stronger than any
  /// constraint this method could add, so a real candidate here would be
  /// actively misleading); then tangent/point-on-curve; then Horizontal/
  /// Vertical; then collinear; then plain parallel/perpendicular last.
  /// Never more than one constraint auto-applied per placement. Null while
  /// [inferenceSuppressed] is on (the FAB toggle suppresses every kind
  /// here, H/V included - see that getter's own doc comment) or once
  /// nothing at all qualifies.
  ///
  /// [anchorPointId] is the real, already-placed Point id at ([x0], [y0])
  /// - only ever non-null for [LineConstructionMethod.endToEnd]'s chain
  /// continuation (the anchor is a genuinely real Point there; the
  /// midpoint method's own anchor is a construction aid that's never
  /// itself a Point - see [_midpointAnchorX]'s own doc comment). Needed
  /// only for [_collinearInference], which has to check which existing
  /// Lines this exact Point id is an endpoint of - a coordinate-proximity
  /// check wouldn't do, since collinear specifically means "continuing
  /// *this* Line's own chain", not merely "some Line happens to end near
  /// here".
  ///
  /// Horizontal/Vertical outranking parallel/perpendicular here (unlike
  /// tangent/point-on-curve, which outrank both) is a deliberate fix, not
  /// the original design: any two Lines that are each individually H/V are
  /// - trivially - also parallel to each other, which is by far the most
  /// common way for a parallel/perpendicular candidate and an H/V one to
  /// both apply to the same placement at once (drawing a rectangle's
  /// second horizontal side, say). Confirmed by a real regression the
  /// original "parallel/perpendicular above H/V" ordering caused: six
  /// existing tests around the lineDistance-ghost-implies-Parallel feature
  /// (`confirming a fresh lineDistance ghost also creates a real
  /// ParallelConstraint...` and its siblings) draw two separately-Horizontal
  /// Lines and expect exactly one ParallelConstraint, added later by that
  /// unrelated feature when the dimension is confirmed - with parallel/
  /// perpendicular ranked above H/V, placing the *second* Line already
  /// added its own redundant ParallelConstraint against the first, so the
  /// later feature's own `.single` lookup found two. Giving each
  /// axis-aligned Line its own independent Horizontal/Vertical Constraint
  /// is also simply more robust than tying it to another Line's own
  /// orientation via Parallel - delete/alter that other Line's H/V later
  /// and a merely-Parallel Line would drift with it, where an
  /// independently-H/V one wouldn't. Tangent/point-on-curve don't have
  /// this problem (there's no meaningful sense in which a Point landing on
  /// a Circle/curve is "redundant" with the segment also looking near
  /// axis-aligned), so they keep outranking H/V unconditionally. Collinear
  /// inherits the exact same "outranked by H/V" reasoning as plain
  /// parallel/perpendicular - a chain continuing straight in a direction
  /// that also happens to be horizontal is exactly as common as any other
  /// H/V-vs-parallel overlap, and an independent Horizontal/Vertical
  /// Constraint on the new segment is just as robust a choice there as it
  /// is for a bare Parallel.
  LineInference? _combinedLineInference(
    double x0,
    double y0,
    double x1,
    double y1, {
    String? anchorPointId,
  }) {
    if (_inferenceSuppressed) return null;
    final dx = x1 - x0;
    final dy = y1 - y0;
    if (math.sqrt(dx * dx + dy * dy) < 1e-9) return null;
    if (_existingPointIdNear(x1, y1) != null) return null;

    final curveMatch = _tangentOrPointOnCurveInference(x0, y0, x1, y1);
    if (curveMatch != null) return curveMatch;

    final axis = _lineSnapAxis(x0, y0, x1, y1);
    if (axis != null) {
      final snapped = _snappedLineEnd(x0, y0, x1, y1);
      return LineInference(
        kind: axis == LineSnapAxis.horizontal ? LineInferenceKind.horizontal : LineInferenceKind.vertical,
        snappedX: snapped.$1,
        snappedY: snapped.$2,
        markerX: snapped.$1,
        markerY: snapped.$2,
      );
    }

    if (anchorPointId != null) {
      final collinear = _collinearInference(anchorPointId, x0, y0, x1, y1);
      if (collinear != null) return collinear;
    }

    return _parallelOrPerpendicularInference(x0, y0, x1, y1);
  }

  /// How many degrees apart two undirected angles (radians in, degrees
  /// out) are - folded into `[0, 180]` first (a segment's direction and
  /// its exact reverse are the same undirected line), so e.g. 179 degrees
  /// apart is treated as 1 degree apart, matching how [_lineSnapAxis]
  /// already only cares about a segment's *axis*, never which way along
  /// it the cursor happens to be.
  double _undirectedAngleDeltaDegrees(double a, double b) {
    var diff = ((a - b) * 180 / math.pi).abs() % 360;
    if (diff > 180) diff = 360 - diff;
    if (diff > 90) diff = 180 - diff;
    return diff;
  }

  /// How many degrees apart two *directed* angles (radians in, degrees
  /// out) are, folded into `[0, 180]` - unlike
  /// [_undirectedAngleDeltaDegrees], 179 degrees apart stays 179 degrees
  /// apart. [_tangentSnapPoint] needs this directed version - the two true
  /// tangent lines from an external point face specific, opposite-ish
  /// directions relative to the cursor, not an undirected axis.
  double _directedAngleDeltaDegrees(double a, double b) {
    var diff = ((a - b) * 180 / math.pi) % 360;
    if (diff > 180) diff -= 360;
    if (diff < -180) diff += 360;
    return diff.abs();
  }

  /// The centre/radius of [target] (a Circle or Arc selection) - Arc uses
  /// its own circle (centre to its start Point), same radius definition
  /// [_entityAt]'s own Arc branch already uses. Null for any other
  /// [SelectionKind], or if [target]'s referenced entity/Points no longer
  /// resolve.
  (double, double, double)? _circleGeometryFor(SketchSelection target) {
    switch (target.kind) {
      case SelectionKind.circle:
        final circle = circles[target.id];
        if (circle == null) return null;
        final center = points[circle.centerPointId];
        final radiusPoint = points[circle.radiusPointId];
        if (center == null || radiusPoint == null) return null;
        final r = math.sqrt(math.pow(radiusPoint.x - center.x, 2) + math.pow(radiusPoint.y - center.y, 2));
        return (center.x, center.y, r);
      case SelectionKind.arc:
        final arc = arcs[target.id];
        if (arc == null) return null;
        final center = points[arc.centerPointId];
        final start = points[arc.startPointId];
        if (center == null || start == null) return null;
        final r = math.sqrt(math.pow(start.x - center.x, 2) + math.pow(start.y - center.y, 2));
        return (center.x, center.y, r);
      default:
        return null;
    }
  }

  /// The point on [target]'s own curve nearest ([x], [y]) - a Line's
  /// nearest point on its segment (clamped to the two endpoints, same
  /// projection [_distanceToSegment] itself computes but doesn't return),
  /// a Circle/Arc's nearest point on its full circle (projected radially
  /// from the centre - deliberately not clamped to an Arc's own sweep,
  /// since [_tangentOrPointOnCurveInference] only ever calls this once
  /// [_entityAt] has already confirmed ([x], [y]) is within its sweep), or
  /// an Ellipse's nearest boundary point via
  /// [_nearestPointOnEllipseBoundary]. Null for any other [SelectionKind]
  /// (this sketcher's backend has no PointOnEllipseArc/PointOnSpline
  /// constraint to apply even if one were found - see this feature's own
  /// scope note on that gap) or if [target]'s geometry doesn't resolve.
  (double, double)? _nearestPointOnCurve(SketchSelection target, double x, double y) {
    switch (target.kind) {
      case SelectionKind.line:
        final line = lines[target.id];
        if (line == null) return null;
        final a = points[line.startPointId];
        final b = points[line.endPointId];
        if (a == null || b == null) return null;
        final abx = b.x - a.x;
        final aby = b.y - a.y;
        final lengthSquared = abx * abx + aby * aby;
        if (lengthSquared < 1e-12) return null;
        final along = ((x - a.x) * abx + (y - a.y) * aby) / lengthSquared;
        // An axis Line is the whole axis: snap onto it anywhere along it (docs/origin-scope.md 5.4).
        final t = isWorldAxisLine(line.id) ? along : along.clamp(0.0, 1.0);
        return (a.x + t * abx, a.y + t * aby);
      case SelectionKind.circle:
      case SelectionKind.arc:
        final circle = _circleGeometryFor(target);
        if (circle == null) return null;
        final (centerX, centerY, r) = circle;
        final dx = x - centerX;
        final dy = y - centerY;
        final dist = math.sqrt(dx * dx + dy * dy);
        if (dist < 1e-9) return null;
        return (centerX + r * dx / dist, centerY + r * dy / dist);
      case SelectionKind.ellipse:
        final ellipse = ellipses[target.id];
        if (ellipse == null) return null;
        final center = points[ellipse.centerPointId];
        final major = points[ellipse.majorPointId];
        final minor = points[ellipse.minorPointId];
        if (center == null || major == null || minor == null) return null;
        final minorRadius = math.sqrt(math.pow(minor.x - center.x, 2) + math.pow(minor.y - center.y, 2));
        return _nearestPointOnEllipseBoundary(x, y, center.x, center.y, major.x, major.y, minorRadius);
      default:
        return null;
    }
  }

  /// The point on an Ellipse's boundary (centre at [centerX]/[centerY],
  /// major-axis Point at [majorX]/[majorY], semi-minor radius
  /// [minorRadius]) nearest ([x], [y]) - the same local-frame/normalized-
  /// radial-position approach [_approxDistanceToEllipseBoundary] already
  /// uses to measure the *distance*, just mapped back into world space
  /// instead of reduced to a scalar, so hit-testing and this feature's own
  /// point-on-curve snap agree pixel-for-pixel on where "the boundary"
  /// actually is. Null under the exact same degenerate conditions that
  /// method already documents.
  (double, double)? _nearestPointOnEllipseBoundary(
    double x,
    double y,
    double centerX,
    double centerY,
    double majorX,
    double majorY,
    double minorRadius,
  ) {
    final majorRadius = math.sqrt(math.pow(majorX - centerX, 2) + math.pow(majorY - centerY, 2));
    if (majorRadius < 1e-9 || minorRadius < 1e-9) return null;
    final rotation = math.atan2(majorY - centerY, majorX - centerX);
    final dx = x - centerX;
    final dy = y - centerY;
    final cosR = math.cos(-rotation);
    final sinR = math.sin(-rotation);
    final localX = dx * cosR - dy * sinR;
    final localY = dx * sinR + dy * cosR;
    final normalized = math.sqrt(math.pow(localX / majorRadius, 2) + math.pow(localY / minorRadius, 2));
    if (normalized < 1e-9) return null;
    final boundaryLocalX = localX / normalized;
    final boundaryLocalY = localY / normalized;
    final cosF = math.cos(rotation);
    final sinF = math.sin(rotation);
    return (centerX + boundaryLocalX * cosF - boundaryLocalY * sinF, centerY + boundaryLocalX * sinF + boundaryLocalY * cosF);
  }

  /// Whether a Line from the fixed anchor ([x0], [y0]) toward the cursor
  /// at ([x1], [y1]) is currently aimed close to one of the two true
  /// tangent lines from ([x0], [y0]) to [target]'s circle (standard
  /// external-point tangent-line construction: the tangent line's own
  /// direction is the anchor-to-centre direction rotated by
  /// `± asin(radius / distance-to-centre)`) - and if so, the free end's
  /// snapped position along that exact tangent direction, preserving the
  /// segment's current length (mirrors [_snappedLineEnd]'s own "only the
  /// angle snaps, not the length" behaviour for H/V). Null if ([x0], [y0])
  /// is inside or on [target]'s circle (no real external tangent line
  /// exists to aim at) or the cursor's current direction isn't within
  /// [tangentSnapAngleDegrees] of either tangent line.
  (double, double)? _tangentSnapPoint(double x0, double y0, double x1, double y1, SketchSelection target) {
    final circle = _circleGeometryFor(target);
    if (circle == null) return null;
    final (centerX, centerY, r) = circle;
    final toCenterX = centerX - x0;
    final toCenterY = centerY - y0;
    final d = math.sqrt(toCenterX * toCenterX + toCenterY * toCenterY);
    if (d <= r + 1e-9) return null;
    final phi = math.atan2(toCenterY, toCenterX);
    final theta = math.asin((r / d).clamp(-1.0, 1.0));
    final cursorAngle = math.atan2(y1 - y0, x1 - x0);
    final len = math.sqrt(math.pow(x1 - x0, 2) + math.pow(y1 - y0, 2));
    for (final tangentAngle in [phi - theta, phi + theta]) {
      if (_directedAngleDeltaDegrees(cursorAngle, tangentAngle) <= tangentSnapAngleDegrees) {
        return (x0 + len * math.cos(tangentAngle), y0 + len * math.sin(tangentAngle));
      }
    }
    return null;
  }

  /// The tangent point itself - where a tangent line at [tangentAngle]
  /// radians from ([x0], [y0]) actually touches [target]'s circle (the
  /// foot of the perpendicular from the centre onto that line) - distinct
  /// from [_tangentSnapPoint]'s own returned position (the *free end*,
  /// which preserves the segment's current length rather than stopping
  /// exactly at the circle). Used only to place the tangent glyph the
  /// canvas paints, at the geometrically exact spot the relation is really
  /// about.
  (double, double)? _tangentTouchPoint(double x0, double y0, double tangentAngle, SketchSelection target) {
    final circle = _circleGeometryFor(target);
    if (circle == null) return null;
    final (centerX, centerY, _) = circle;
    final dirX = math.cos(tangentAngle);
    final dirY = math.sin(tangentAngle);
    final projection = (centerX - x0) * dirX + (centerY - y0) * dirY;
    return (x0 + projection * dirX, y0 + projection * dirY);
  }

  /// Session N (#7): the existing Line or Arc (if any) [anchorPointId] is
  /// itself an endpoint of, plus that entity's own tangent direction at
  /// that exact point (an arbitrary-sign direction vector - a tangent line
  /// has no inherent "forward", see [_tangentArcCenterFrom]'s own doc
  /// comment for why that's fine here) - what
  /// [tangentArcModeEnabled] continues tangent *from*. A Line's own
  /// direction is unambiguous; an Arc's tangent at a rim Point is
  /// perpendicular to that Point's own radius vector, regardless of which
  /// of the Arc's two endpoints [anchorPointId] happens to be or which way
  /// its sweep runs (a circle's tangent line at a given point never
  /// depends on that). Checks Lines before Arcs when (implausibly) both
  /// share this exact Point - an arbitrary but consistent tie-break, not a
  /// meaningful priority choice.
  (SketchSelection, double, double)? _tangentContinuationSource(String anchorPointId) {
    final anchor = points[anchorPointId];
    if (anchor == null) return null;
    for (final line in lines.values) {
      final String otherId;
      if (line.startPointId == anchorPointId) {
        otherId = line.endPointId;
      } else if (line.endPointId == anchorPointId) {
        otherId = line.startPointId;
      } else {
        continue;
      }
      final other = points[otherId];
      if (other == null) continue;
      final dirX = anchor.x - other.x;
      final dirY = anchor.y - other.y;
      if (dirX * dirX + dirY * dirY < 1e-12) continue;
      return (SketchSelection(kind: SelectionKind.line, id: line.id), dirX, dirY);
    }
    for (final arc in arcs.values) {
      if (arc.startPointId != anchorPointId && arc.endPointId != anchorPointId) continue;
      final center = points[arc.centerPointId];
      if (center == null) continue;
      final radiusX = anchor.x - center.x;
      final radiusY = anchor.y - center.y;
      if (radiusX * radiusX + radiusY * radiusY < 1e-12) continue;
      // Perpendicular to the radius vector - a 90-degree rotation, either
      // sign (see this method's own doc comment on why direction sign
      // doesn't matter here).
      return (SketchSelection(kind: SelectionKind.arc, id: arc.id), -radiusY, radiusX);
    }
    return null;
  }

  /// Session N (#7): the centre of the unique circle through both
  /// ([px], [py]) and ([qx], [qy]) that's tangent to direction
  /// ([tx], [ty]) at ([px], [py]) - the standard external tangent-arc
  /// construction every "line then tangent arc" CAD tool uses. Solves the
  /// two linear equations a centre [C] must satisfy: perpendicular to the
  /// tangent direction at P (`(C-P)-T = 0`, i.e. `C-T = P-T`), and
  /// equidistant from both P and Q (`|C-P| = |C-Q|`, expanded to
  /// `C-(Q-P) = (Q-Q - P-P) / 2`) - two equations, two unknowns (`C.x`,
  /// `C.y`), solved directly rather than iteratively. Neither equation
  /// distinguishes [tx]/[ty] from its own negation, so the result is
  /// identical regardless of which of the two directions along the
  /// tangent line it's given - there is only ever one such circle for an
  /// *undirected* tangent line, matching how [_tangentContinuationSource]
  /// itself never picks a particular sign either.
  ///
  /// Null when the two equations are (near-)parallel - `det` near zero -
  /// which happens exactly when Q sits (almost) exactly on the tangent
  /// line through P itself: geometrically, continuing *exactly* straight
  /// has no meaningful finite-radius tangent arc (the "circle" degenerates
  /// to the line itself, infinite radius) - callers fall back to an
  /// ordinary straight Line in that case, which is the correct behaviour
  /// for that degenerate direction anyway.
  (double, double)? _tangentArcCenterFrom(double px, double py, double tx, double ty, double qx, double qy) {
    final a1 = tx;
    final b1 = ty;
    final c1 = px * tx + py * ty;
    final a2 = qx - px;
    final b2 = qy - py;
    final c2 = ((qx * qx + qy * qy) - (px * px + py * py)) / 2;
    final det = a1 * b2 - a2 * b1;
    if (det.abs() < 1e-9) return null;
    final centerX = (c1 * b2 - c2 * b1) / det;
    final centerY = (a1 * c2 - a2 * c1) / det;
    return (centerX, centerY);
  }

  /// Session N (#7): the tangent-Arc ghost/commit geometry for continuing
  /// from [anchorPointId] toward the cursor at ([qx], [qy]), or null if
  /// [tangentArcModeEnabled] doesn't apply here - no tangent source at
  /// this exact Point ([_tangentContinuationSource]), or the cursor is
  /// (near-)exactly along that source's own tangent direction
  /// ([_tangentArcCenterFrom]'s own degenerate case, correctly left to an
  /// ordinary Line instead). Returns the source entity (for the eventual
  /// Tangent/CurveTangent Constraint), the computed Arc centre, and the
  /// anchor's own coordinates (so callers building an [ArcGhost] don't
  /// need to re-fetch the anchor Point separately).
  (SketchSelection, double, double, double, double)? _tangentArcContinuation(
    String anchorPointId,
    double qx,
    double qy,
  ) {
    final source = _tangentContinuationSource(anchorPointId);
    if (source == null) return null;
    final (target, tx, ty) = source;
    final anchor = points[anchorPointId];
    if (anchor == null) return null;
    final center = _tangentArcCenterFrom(anchor.x, anchor.y, tx, ty, qx, qy);
    if (center == null) return null;
    return (target, center.$1, center.$2, anchor.x, anchor.y);
  }

  /// Session N: the tangent or point-on-curve candidate (whichever, if
  /// either, applies) for a Line from ([x0], [y0]) to the cursor at
  /// ([x1], [y1]) - the higher-priority half of
  /// [_combinedLineInference]'s geometry tier. Finds the single
  /// edge-like entity nearest the free end within
  /// [_curveInferenceHitRadius] of [tangentSnapPixelRadius]/
  /// [pointOnCurveSnapPixelRadius] (both the same value today, but kept as
  /// independent per-kind constants - see their own doc comments) by
  /// reusing [_entityAt] itself, so this candidate search never disagrees
  /// with ordinary hit-testing/selection about what counts as "near".
  /// Circle/Arc targets try tangency first (the more specific, more
  /// deliberate-looking match - a segment whose direction happens to line
  /// up with a true tangent line, not just any point near the boundary),
  /// falling back to plain point-on-curve when the angle doesn't line up;
  /// Line/Ellipse targets only ever offer point-on-curve (a Line has no
  /// meaningful "tangent" relation in this sketcher's constraint set, and
  /// the backend's TangentConstraint has no ellipse support - see this
  /// feature's own scope note on that gap). Every other [SelectionKind]
  /// (EllipseArc, Spline, Text, ...) has no backend point-on-curve
  /// constraint to apply and is skipped.
  LineInference? _tangentOrPointOnCurveInference(double x0, double y0, double x1, double y1) {
    final radius = _curveInferenceHitRadius(math.max(tangentSnapPixelRadius, pointOnCurveSnapPixelRadius));
    final hit = _entityAt(x1, y1, radius);
    if (hit == null) return null;

    if (hit.kind == SelectionKind.circle || hit.kind == SelectionKind.arc) {
      final tangentRadius = _curveInferenceHitRadius(tangentSnapPixelRadius);
      if (_entityAt(x1, y1, tangentRadius)?.sameAs(hit) == true) {
        final tangentSnap = _tangentSnapPoint(x0, y0, x1, y1, hit);
        if (tangentSnap != null) {
          // The exact angle [_tangentSnapPoint] snapped to, recovered from
          // its own returned position rather than threaded out as a
          // separate return value - `tangentSnap == (x0 + len*cos(angle),
          // y0 + len*sin(angle))`, so this atan2 is exactly that angle.
          final tangentAngle = math.atan2(tangentSnap.$2 - y0, tangentSnap.$1 - x0);
          final touch = _tangentTouchPoint(x0, y0, tangentAngle, hit) ?? tangentSnap;
          return LineInference(
            kind: LineInferenceKind.tangent,
            target: hit,
            snappedX: tangentSnap.$1,
            snappedY: tangentSnap.$2,
            markerX: touch.$1,
            markerY: touch.$2,
          );
        }
      }
    }

    final pointOnCurve = _pointOnCurveTarget(x1, y1);
    if (pointOnCurve == null) return null;
    final (target, onCurveX, onCurveY) = pointOnCurve;
    return LineInference(
      kind: LineInferenceKind.pointOnCurve,
      target: target,
      snappedX: onCurveX,
      snappedY: onCurveY,
      markerX: onCurveX,
      markerY: onCurveY,
    );
  }

  /// The Line/Circle/Arc/Ellipse (if any) whose curve ([x], [y]) is within
  /// [pointOnCurveSnapPixelRadius] of, and the nearest point on that curve
  /// to snap onto - the standalone half of [_tangentOrPointOnCurveInference]
  /// (which additionally tries tangency first, and only for a Circle/Arc,
  /// before falling back to this), factored out so any single-point
  /// placement can offer the same inference without needing a direction to
  /// test tangency against. Line/Circle/Arc/Ellipse are the only kinds
  /// offered - the only three with a backend PointOnLine/PointOnCircle/
  /// PointOnEllipse constraint (see [_pointOnCurveConstraintFor]).
  ///
  /// Falls back to [_pointOnLineExtensionTarget] - a Line's own *infinite*
  /// extension beyond its drawn endpoints, not just the segment itself -
  /// when nothing at all is found the ordinary way. Only when [_entityAt]
  /// found nothing, deliberately: if some *other* entity (even one this
  /// method doesn't itself offer a Constraint for, like a Spline or Text)
  /// already won the ordinary hit-test, this leaves that alone rather than
  /// second-guessing it with an extension match from a different Line
  /// entirely.
  (SketchSelection, double, double)? _pointOnCurveTarget(double x, double y) {
    final hit = _entityAt(x, y, _curveInferenceHitRadius(pointOnCurveSnapPixelRadius));
    if (hit == null) return _pointOnLineExtensionTarget(x, y);
    if (hit.kind != SelectionKind.line &&
        hit.kind != SelectionKind.circle &&
        hit.kind != SelectionKind.arc &&
        hit.kind != SelectionKind.ellipse) {
      return null;
    }
    final onCurve = _nearestPointOnCurve(hit, x, y);
    if (onCurve == null) return null;
    return (hit, onCurve.$1, onCurve.$2);
  }

  /// [_pointOnCurveTarget]'s own fallback: is ([x], [y]) within
  /// [pointOnCurveSnapPixelRadius] of some existing Line's *infinite*
  /// extension - the same straight line its drawn segment sits on,
  /// projected out past whichever endpoint is nearer - rather than the
  /// segment itself (which [_entityAt]/[_nearestPointOnCurve] already
  /// cover; this method only ever considers the projection parameter `t`
  /// *outside* `[0, 1]`, to avoid the two disagreeing about a point that's
  /// already on the drawn segment). [PointOnLineConstraintDto]'s own doc
  /// comment already documents the backend constraint as pinning a Point
  /// onto a Line's own infinite extension, not just its drawn segment - so
  /// this is a detection-side widening only, no new Constraint semantics.
  ///
  /// Deliberately has no separate cap on *how far* past the endpoint an
  /// extension match can reach, unlike the segment case's own implicit
  /// bound (its own length): the perpendicular-distance-to-the-infinite-
  /// line criterion this already reduces to is self-limiting in practice -
  /// landing precisely on a distant Line's exact extension by accident
  /// gets rapidly less likely the further out it is, while a genuinely
  /// deliberate "continue this Line's own direction" placement, however
  /// far along it, is exactly the "on extension of" cue real CAD tools
  /// offer with no artificial distance ceiling either.
  (SketchSelection, double, double)? _pointOnLineExtensionTarget(double x, double y) {
    final radius = _curveInferenceHitRadius(pointOnCurveSnapPixelRadius);
    SketchSelection? best;
    var bestDistSq = double.infinity;
    double bestX = 0, bestY = 0;
    for (final line in lines.values) {
      final a = points[line.startPointId];
      final b = points[line.endPointId];
      if (a == null || b == null) continue;
      final abx = b.x - a.x;
      final aby = b.y - a.y;
      final lengthSquared = abx * abx + aby * aby;
      if (lengthSquared < 1e-12) continue;
      final t = ((x - a.x) * abx + (y - a.y) * aby) / lengthSquared;
      if (t >= 0 && t <= 1) continue; // on the segment itself - not this method's concern.
      final px = a.x + t * abx;
      final py = a.y + t * aby;
      final dx = x - px;
      final dy = y - py;
      final distSq = dx * dx + dy * dy;
      if (distSq <= radius * radius && distSq < bestDistSq) {
        bestDistSq = distSq;
        best = SketchSelection(kind: SelectionKind.line, id: line.id);
        bestX = px;
        bestY = py;
      }
    }
    if (best == null) return null;
    return (best, bestX, bestY);
  }

  /// The existing Circle or Arc (if any) whose own centre Point is within
  /// [concentricSnapPixelRadius] of ([x], [y]) - the nearest one wins.
  /// Deliberately its own linear scan over [circles]/[arcs] rather than a
  /// generic [_entityAt] call - concentricity is a relationship between two
  /// *centre Points* specifically (see backend `ConcentricConstraint`'s own
  /// doc comment: "Ties two Circles'/Arcs' centres together"), not "near a
  /// curve", so it needs the same "which existing Points are nearby" shape
  /// [_existingPointIdNear] already has, just scoped to centre Points and at
  /// this feature's own wider, zoom-scaled tolerance instead of that
  /// method's flat [snapRadius]. Callers are expected to only consult this
  /// once [_existingPointIdNear] has already come back null for the same
  /// tap - a tap that close is already a literal centre-Point merge,
  /// structurally concentric with no Constraint needed, and this method
  /// does not re-check that itself.
  SketchSelection? _concentricTarget(double x, double y) {
    final radius = _curveInferenceHitRadius(concentricSnapPixelRadius);
    SketchSelection? best;
    var bestDistSq = double.infinity;
    void consider(SelectionKind kind, String id, String centerPointId) {
      final center = points[centerPointId];
      if (center == null) return;
      final dx = x - center.x;
      final dy = y - center.y;
      final distSq = dx * dx + dy * dy;
      if (distSq <= radius * radius && distSq < bestDistSq) {
        bestDistSq = distSq;
        best = SketchSelection(kind: kind, id: id);
      }
    }

    for (final circle in circles.values) {
      consider(SelectionKind.circle, circle.id, circle.centerPointId);
    }
    for (final arc in arcs.values) {
      consider(SelectionKind.arc, arc.id, arc.centerPointId);
    }
    return best;
  }

  /// Bug fix (on-device feedback: "when the sketcher picked up the
  /// inverted parallel constraint, the detection flipped to go away from
  /// the cursor"): a Line's stored direction (`atan2` from its
  /// `startPointId` to its `endPointId`) is an arbitrary artifact of which
  /// end the user happened to tap first when creating it - entirely
  /// unrelated to which way *this* in-progress segment is being dragged.
  /// [_undirectedAngleDeltaDegrees] correctly ignores that arbitrary sign
  /// when just deciding *whether* a candidate is parallel/perpendicular
  /// (a Line and its own reverse are the same undirected line), but the
  /// actual snapped direction still has to pick a side - [axisAngle] and
  /// [axisAngle] + 180 degrees are equally "parallel", only one of them
  /// actually points toward where the cursor is headed
  /// ([towardAngle]). Returns whichever of the two is closer.
  double _closestDirectedAngle(double towardAngle, double axisAngle) {
    final delta = _directedAngleDeltaDegrees(towardAngle, axisAngle);
    final oppositeDelta = _directedAngleDeltaDegrees(towardAngle, axisAngle + math.pi);
    return delta <= oppositeDelta ? axisAngle : axisAngle + math.pi;
  }

  /// Session N: the collinear candidate (if any) for a Line continuing
  /// from the real, already-placed Point [anchorPointId] at ([x0], [y0])
  /// toward the cursor at ([x1], [y1]) - checked ahead of the more general
  /// [_parallelOrPerpendicularInference] in [_combinedLineInference]'s own
  /// priority order, since it's that method's own [LineInferenceKind.parallel]
  /// case made stricter: not just any Line anywhere in the sketch whose
  /// angle happens to match, but specifically the one this chain is
  /// actually continuing *from* (one of [anchorPointId]'s own two
  /// endpoints). Uses [_undirectedAngleDeltaDegrees] against that Line's
  /// own outward-from-the-anchor direction (so continuing straight through
  /// *or* doubling back exactly over it both count - both are genuinely
  /// the same infinite line, which is all a CollinearConstraint asserts),
  /// within [collinearSnapAngleDegrees]. The snapped direction, like
  /// [_parallelOrPerpendicularInference]'s own, is resolved via
  /// [_closestDirectedAngle] against the segment's current direction so it
  /// snaps toward the cursor, never away from it.
  LineInference? _collinearInference(String anchorPointId, double x0, double y0, double x1, double y1) {
    final segmentAngle = math.atan2(y1 - y0, x1 - x0);
    final len = math.sqrt(math.pow(x1 - x0, 2) + math.pow(y1 - y0, 2));
    LineInference? best;
    var bestDelta = double.infinity;
    for (final line in lines.values) {
      final String otherId;
      if (line.startPointId == anchorPointId) {
        otherId = line.endPointId;
      } else if (line.endPointId == anchorPointId) {
        otherId = line.startPointId;
      } else {
        continue;
      }
      final other = points[otherId];
      if (other == null) continue;
      // Outward: from the connected Line's *other* end, through the
      // anchor - the direction a straight continuation would head in.
      final outwardX = x0 - other.x;
      final outwardY = y0 - other.y;
      if (outwardX * outwardX + outwardY * outwardY < 1e-12) continue;
      final lineAngle = math.atan2(outwardY, outwardX);
      final delta = _undirectedAngleDeltaDegrees(segmentAngle, lineAngle);
      if (delta <= collinearSnapAngleDegrees && delta < bestDelta) {
        bestDelta = delta;
        final snapAngle = _closestDirectedAngle(segmentAngle, lineAngle);
        final snapped = (x0 + len * math.cos(snapAngle), y0 + len * math.sin(snapAngle));
        best = LineInference(
          kind: LineInferenceKind.collinear,
          target: SketchSelection(kind: SelectionKind.line, id: line.id),
          snappedX: snapped.$1,
          snappedY: snapped.$2,
          // The shared Point itself - the most meaningful spot for a
          // "these are the same line" glyph, unlike plain parallel's own
          // target-line midpoint (there's no shared Point to point at
          // there).
          markerX: x0,
          markerY: y0,
        );
      }
    }
    return best;
  }

  /// Session N: the parallel or perpendicular candidate (whichever, if
  /// either, applies) for a Line from ([x0], [y0]) to the cursor at
  /// ([x1], [y1]) - the lower-priority half of [_combinedLineInference]'s
  /// geometry tier. Checks every existing Line's direction (not scoped to
  /// ones spatially near the segment - the same "any matching angle
  /// anywhere counts" reasoning [_lineSnapAxis] already applies to the
  /// fixed horizontal/vertical axes, just against another Line's angle
  /// instead of a fixed one), picks whichever is closest to exactly
  /// parallel/perpendicular within [parallelPerpendicularSnapAngleDegrees],
  /// and snaps the free end's direction to match exactly - same "only the
  /// angle snaps, the length doesn't" shape as [_snappedLineEnd]'s own
  /// horizontal/vertical case. The snapped direction is resolved via
  /// [_closestDirectedAngle] against the segment's own current direction,
  /// not the target Line's raw stored angle - see that method's own doc
  /// comment for why.
  LineInference? _parallelOrPerpendicularInference(double x0, double y0, double x1, double y1) {
    final segmentAngle = math.atan2(y1 - y0, x1 - x0);
    final len = math.sqrt(math.pow(x1 - x0, 2) + math.pow(y1 - y0, 2));
    LineInference? best;
    var bestDelta = double.infinity;
    for (final line in lines.values) {
      final a = points[line.startPointId];
      final b = points[line.endPointId];
      if (a == null || b == null) continue;
      final lineLengthSquared = math.pow(b.x - a.x, 2) + math.pow(b.y - a.y, 2);
      if (lineLengthSquared < 1e-12) continue;
      final lineAngle = math.atan2(b.y - a.y, b.x - a.x);
      final undirectedDelta = _undirectedAngleDeltaDegrees(segmentAngle, lineAngle);
      final parallelDelta = undirectedDelta;
      final perpendicularDelta = (90 - undirectedDelta).abs();
      final target = SketchSelection(kind: SelectionKind.line, id: line.id);
      final marker = ((a.x + b.x) / 2, (a.y + b.y) / 2);
      if (parallelDelta <= parallelPerpendicularSnapAngleDegrees && parallelDelta < bestDelta) {
        bestDelta = parallelDelta;
        final snapAngle = _closestDirectedAngle(segmentAngle, lineAngle);
        final snapped = (x0 + len * math.cos(snapAngle), y0 + len * math.sin(snapAngle));
        best = LineInference(
          kind: LineInferenceKind.parallel,
          target: target,
          snappedX: snapped.$1,
          snappedY: snapped.$2,
          markerX: marker.$1,
          markerY: marker.$2,
        );
      } else if (perpendicularDelta <= parallelPerpendicularSnapAngleDegrees && perpendicularDelta < bestDelta) {
        bestDelta = perpendicularDelta;
        final snapAngle = _closestDirectedAngle(segmentAngle, lineAngle + math.pi / 2);
        final snapped = (x0 + len * math.cos(snapAngle), y0 + len * math.sin(snapAngle));
        best = LineInference(
          kind: LineInferenceKind.perpendicular,
          target: target,
          snappedX: snapped.$1,
          snappedY: snapped.$2,
          markerX: marker.$1,
          markerY: marker.$2,
        );
      }
    }
    return best;
  }

  DrawGhost? _circleDrawGhost() {
    switch (_circleMethod) {
      case CircleConstructionMethod.centerRadius:
        final centerId = _circleCenterPointId;
        if (centerId == null) return null;
        final center = points[centerId];
        if (center == null) return null;
        return CircleGhost(centerX: center.x, centerY: center.y, edgeX: cursorX, edgeY: cursorY);
      case CircleConstructionMethod.threePoint:
        final ax = _threePointFirstX;
        final ay = _threePointFirstY;
        if (ax == null || ay == null) return null;
        final bx = _threePointSecondX;
        final by = _threePointSecondY;
        if (bx == null || by == null) {
          return LineGhost(startX: ax, startY: ay, endX: cursorX, endY: cursorY);
        }
        final center = _circumcenter(ax, ay, bx, by, cursorX, cursorY);
        if (center == null) return null;
        return CircleGhost(centerX: center.$1, centerY: center.$2, edgeX: cursorX, edgeY: cursorY);
    }
  }

  DrawGhost? _rectangleDrawGhost() {
    switch (_rectangleMethod) {
      case RectangleConstructionMethod.twoCorner:
        final x0 = _rectFirstX;
        final y0 = _rectFirstY;
        if (x0 == null || y0 == null) return null;
        return RectGhost(
          corner0: (x0, y0),
          corner1: (cursorX, y0),
          corner2: (cursorX, cursorY),
          corner3: (x0, cursorY),
        );
      case RectangleConstructionMethod.centreCorner:
        final cx = _rectFirstX;
        final cy = _rectFirstY;
        if (cx == null || cy == null) return null;
        final dx = cursorX - cx;
        final dy = cursorY - cy;
        return RectGhost(
          corner0: (cursorX, cursorY),
          corner1: (cx - dx, cursorY),
          corner2: (cx - dx, cy - dy),
          corner3: (cursorX, cy - dy),
        );
      case RectangleConstructionMethod.threePoint:
        final ax = _rectFirstX;
        final ay = _rectFirstY;
        if (ax == null || ay == null) return null;
        final bx = _rectSecondX;
        final by = _rectSecondY;
        if (bx == null || by == null) {
          return LineGhost(startX: ax, startY: ay, endX: cursorX, endY: cursorY);
        }
        final abx = bx - ax;
        final aby = by - ay;
        final lenAB = math.sqrt(abx * abx + aby * aby);
        if (lenAB < 1e-9) return null;
        final nx = -aby / lenAB;
        final ny = abx / lenAB;
        final height = (cursorX - ax) * nx + (cursorY - ay) * ny;
        if (height.abs() < 1e-9) return null;
        return RectGhost(
          corner0: (ax, ay),
          corner1: (bx, by),
          corner2: (bx + height * nx, by + height * ny),
          corner3: (ax + height * nx, ay + height * ny),
        );
    }
  }

  /// The Point, Line, or Circle nearest [cursorX]/[cursorY] and within
  /// [radius], or null if nothing is close enough. Points are checked
  /// before Lines/Circles so a Point at a Line's endpoint or a Circle's
  /// center/radius always wins over the entity it belongs to. The shared
  /// core behind both [hoveredEntity] (continuous mouse hover) and every
  /// discrete-tap hit-test (select/dimension mode,
  /// using the larger of [snapRadius] and the 44px touch target - see
  /// [hitRadiusForPixelsPerUnit]).
  SketchSelection? _entityAt(double x, double y, double radius, {bool includeOrigin = false}) {
    // A point is a single discrete target, while a line/circle offers its
    // whole length/circumference to land on - the same radius that's
    // comfortably generous for "near this line" is a much smaller effective
    // target for "within this distance of one exact point". Widen just the
    // points pass by [pointHitRadiusMultiplier] so a point is realistically
    // tappable without needing pixel-perfect placement (mirrors the 3D
    // viewport's wider vertex-vs-edge hit radius, see
    // `kVertexSelectionHitRadiusPixels`).
    final pointRadius = radius * pointHitRadiusMultiplier;
    for (final point in points.values) {
      // The origin is a sketch fixture (always at (0, 0), pinned by the
      // solver - see Sketch.origin_point/solver.py's _FIXED_GROUP), not
      // user geometry: it must stay snappable (see
      // [_existingPointIdNear]/[isHoveringOrigin]) and selectable as a
      // constraint target (e.g. Coincident-to-origin), but [includeOrigin]
      // defaults to false so it's still excluded from drag targets
      // ([dragTargetPointIdAt], which never passes true) - deletion is
      // independently blocked regardless of selectability, see
      // [selectedPointDeleteBlockedReason].
      if (point.id == _originPointId && !includeOrigin) continue;
      if (isAxisTip(point.id)) continue; // never picked (docs/origin-scope.md 5.4)
      final dx = x - point.x;
      final dy = y - point.y;
      if (dx * dx + dy * dy <= pointRadius * pointRadius) {
        return SketchSelection(kind: SelectionKind.point, id: point.id);
      }
    }

    // On-device feedback ("when I pick the arc to add to the offset, it
    // doesn't actually pick the arc, it seems to pick a straight line
    // between the end points of the arc"): Line/Circle/Arc/Ellipse/Spline
    // used to be checked in a fixed kind order, each returning on its own
    // first in-range match - so whichever kind happened to be checked
    // first always won a tap within range of more than one of them,
    // regardless of which was actually closer to the tap. Most on-screen
    // taps are nowhere near two different entities' hit zones at once, so
    // this rarely mattered, but a Line and an Arc sharing an endpoint (the
    // exact shape of a rounded corner/dome - a Line's own segment is
    // clipped to end exactly at that shared Point, an Arc's sweep begins
    // exactly there too) put a real seam directly at their tangent
    // point - a tap meant for the Arc that happens to land within [radius]
    // of that shared Point used to always resolve to the Line instead,
    // simply because Lines were checked first. Now every kind's distance
    // is computed up front and the single closest in-range candidate
    // wins, matching how [_offset_chain_join] et al. already resolve
    // ambiguity by nearest-distance rather than by which case happened to
    // run first.
    SketchSelection? bestEdgeLikeSelection;
    double bestEdgeLikeDistance = double.infinity;
    void considerEdgeLike(SelectionKind kind, String id, double distance) {
      if (distance <= radius && distance < bestEdgeLikeDistance) {
        bestEdgeLikeDistance = distance;
        bestEdgeLikeSelection = SketchSelection(kind: kind, id: id);
      }
    }

    // An axis Line is the whole axis: hit anywhere along it, past its stored ends (docs/origin-scope.md 5.4). Weighed after
    // every other edge, and only when clearly closer, so a user Line drawn on an axis wins a tie.
    final axisLineHits = <(String, double)>[];
    for (final line in lines.values) {
      if (_referenceIds.contains(line.id)) continue;
      final start = points[line.startPointId];
      final end = points[line.endPointId];
      if (start == null || end == null) continue;
      if (isWorldAxisLine(line.id)) {
        axisLineHits.add((line.id, _distanceToInfiniteLine(x, y, start.x, start.y, end.x, end.y)));
        continue;
      }
      considerEdgeLike(SelectionKind.line, line.id, _distanceToSegment(x, y, start.x, start.y, end.x, end.y));
    }

    for (final circle in circles.values) {
      if (_referenceIds.contains(circle.id)) continue;
      final center = points[circle.centerPointId];
      final radiusPoint = points[circle.radiusPointId];
      if (center == null || radiusPoint == null) continue;
      final r = math.sqrt(
        math.pow(radiusPoint.x - center.x, 2) + math.pow(radiusPoint.y - center.y, 2),
      );
      final distanceToCenter = math.sqrt(math.pow(x - center.x, 2) + math.pow(y - center.y, 2));
      considerEdgeLike(SelectionKind.circle, circle.id, (distanceToCenter - r).abs());
    }

    for (final arc in arcs.values) {
      if (_referenceIds.contains(arc.id)) continue;
      final center = points[arc.centerPointId];
      final start = points[arc.startPointId];
      final end = points[arc.endPointId];
      if (center == null || start == null || end == null) continue;
      final r = math.sqrt(math.pow(start.x - center.x, 2) + math.pow(start.y - center.y, 2));
      final distanceToCenter = math.sqrt(math.pow(x - center.x, 2) + math.pow(y - center.y, 2));
      final angle = math.atan2(y - center.y, x - center.x);
      final startAngle = math.atan2(start.y - center.y, start.x - center.x);
      final endAngle = math.atan2(end.y - center.y, end.x - center.x);
      // Off the swept range, the nearest point on the arc is whichever
      // endpoint is closer - not a point on the circle's *other*, unswept
      // arc, which the plain (distanceToCenter - r).abs() check Circle
      // uses would otherwise wrongly treat as "on" this Arc.
      final distanceToArc = angleWithinArcSweep(angle, startAngle, endAngle)
          ? (distanceToCenter - r).abs()
          : math.min(
              math.sqrt(math.pow(x - start.x, 2) + math.pow(y - start.y, 2)),
              math.sqrt(math.pow(x - end.x, 2) + math.pow(y - end.y, 2)),
            );
      considerEdgeLike(SelectionKind.arc, arc.id, distanceToArc);
    }

    for (final ellipse in ellipses.values) {
      final center = points[ellipse.centerPointId];
      final major = points[ellipse.majorPointId];
      final minor = points[ellipse.minorPointId];
      if (center == null || major == null || minor == null) continue;
      final liveMinorRadius = math.sqrt(math.pow(minor.x - center.x, 2) + math.pow(minor.y - center.y, 2));
      final distanceToEllipse = _approxDistanceToEllipseBoundary(
        x,
        y,
        center.x,
        center.y,
        major.x,
        major.y,
        liveMinorRadius,
      );
      if (distanceToEllipse != null) {
        considerEdgeLike(SelectionKind.ellipse, ellipse.id, distanceToEllipse);
      }
    }

    for (final ellipseArc in ellipseArcs.values) {
      final center = points[ellipseArc.centerPointId];
      final major = points[ellipseArc.majorPointId];
      final start = points[ellipseArc.startPointId];
      final end = points[ellipseArc.endPointId];
      if (center == null || major == null || start == null || end == null) continue;
      final majorRadius = math.sqrt(math.pow(major.x - center.x, 2) + math.pow(major.y - center.y, 2));
      final minorRadius = ellipseArc.minorRadius;
      if (majorRadius < 1e-9 || minorRadius < 1e-9) continue;
      final angle = _ellipseParametricAngle(center.x, center.y, major.x, major.y, minorRadius, x, y);
      final startAngle =
          _ellipseParametricAngle(center.x, center.y, major.x, major.y, minorRadius, start.x, start.y);
      final endAngle = _ellipseParametricAngle(center.x, center.y, major.x, major.y, minorRadius, end.x, end.y);
      final distanceToBoundary =
          _approxDistanceToEllipseBoundary(x, y, center.x, center.y, major.x, major.y, minorRadius);
      // Off the swept range, the nearest point on the arc is whichever
      // endpoint is closer - mirrors the Arc branch above's identical
      // reasoning (the ellipse's *other*, unswept arc must never win here).
      final distanceToEllipseArc =
          (distanceToBoundary != null && angleWithinArcSweep(angle, startAngle, endAngle))
              ? distanceToBoundary
              : math.min(
                  math.sqrt(math.pow(x - start.x, 2) + math.pow(y - start.y, 2)),
                  math.sqrt(math.pow(x - end.x, 2) + math.pow(y - end.y, 2)),
                );
      considerEdgeLike(SelectionKind.ellipseArc, ellipseArc.id, distanceToEllipseArc);
    }

    for (final spline in splines.values) {
      final sampled = _sampledSplinePoints(spline);
      if (sampled == null) continue;
      for (var i = 0; i < sampled.length - 1; i++) {
        final a = sampled[i];
        final b = sampled[i + 1];
        considerEdgeLike(
          SelectionKind.spline,
          spline.id,
          _distanceToSegment(x, y, a.$1, a.$2, b.$1, b.$2),
        );
      }
    }

    for (final (id, distance) in axisLineHits) {
      // A margin, not a plain `<`: the user Line's segment distance and the axis's infinite-line distance are different formulas and can
      // differ in the last bits for the same tap on a Line drawn on the axis.
      if (distance <= radius && distance < bestEdgeLikeDistance - _axisPickTieMargin) {
        bestEdgeLikeDistance = distance;
        bestEdgeLikeSelection = SketchSelection(kind: SelectionKind.line, id: id);
      }
    }
    if (bestEdgeLikeSelection != null) {
      return bestEdgeLikeSelection;
    }

    for (final text in texts.values) {
      final contours = textAbsoluteContours(text);
      if (contours == null) continue;
      // Any contour's filled interior counts as a hit (ignoring its own
      // holes - a tap landing exactly inside e.g. "o"'s counter is a rare
      // enough edge case that treating the whole glyph's outer shape as
      // the tap target, same simplification Circle/Ellipse's own ring-
      // only hit-test already makes, is an acceptable v1 approximation).
      for (final contour in contours) {
        if (_pointInPolygon(x, y, contour.outer)) {
          return SketchSelection(kind: SelectionKind.text, id: text.id);
        }
      }
    }

    return null;
  }

  /// An approximate Euclidean distance from ([x], [y]) to an Ellipse's
  /// boundary (center at [centerX]/[centerY], major-axis Point at
  /// [majorX]/[majorY], semi-minor radius [minorRadius]) - exact only when
  /// the ellipse is actually a circle (majorRadius == minorRadius).
  /// Computed by scaling ([x], [y]) into the ellipse's local, unrotated
  /// frame, then measuring how far its *normalized* radial position
  /// (`sqrt((lx/a)^2 + (ly/b)^2)`, 1.0 exactly on the boundary) is from 1,
  /// scaled back by the local radial distance - the same "how far off the
  /// boundary along this ray" idea [_entityAt]'s Circle/Arc cases use
  /// exactly (there, `a == b`, so this reduces to their identical
  /// `(distanceToCenter - r).abs()`). Close enough for hit-testing
  /// tolerance purposes; not used anywhere exactness matters (backend
  /// profile/extrude geometry is unaffected by this approximation). Null
  /// if [x]/[y] is exactly at the center (no defined radial direction) or
  /// the major/minor radius is degenerate.
  double? _approxDistanceToEllipseBoundary(
    double x,
    double y,
    double centerX,
    double centerY,
    double majorX,
    double majorY,
    double minorRadius,
  ) {
    final majorRadius = math.sqrt(math.pow(majorX - centerX, 2) + math.pow(majorY - centerY, 2));
    if (majorRadius < 1e-9 || minorRadius < 1e-9) return null;
    final rotation = math.atan2(majorY - centerY, majorX - centerX);
    final dx = x - centerX;
    final dy = y - centerY;
    final cosR = math.cos(-rotation);
    final sinR = math.sin(-rotation);
    final localX = dx * cosR - dy * sinR;
    final localY = dx * sinR + dy * cosR;
    final radialDistance = math.sqrt(localX * localX + localY * localY);
    if (radialDistance < 1e-9) return null;
    final normalized = math.sqrt(math.pow(localX / majorRadius, 2) + math.pow(localY / minorRadius, 2));
    if (normalized < 1e-9) return null;
    return (radialDistance - radialDistance / normalized).abs();
  }

  /// The entity nearest the cursor and within hit-test range, or null while
  /// not idle, not in [SketchMode.select]/[SketchMode.dimension], or if
  /// nothing is close enough.
  ///
  /// [pixelsPerUnit], when given, uses the exact same zoom-scaled radius as
  /// tap-to-select (see [hitRadiusForPixelsPerUnit]) - bug-fix round 3: this
  /// used to always hard-code [snapRadius] regardless of zoom, while a tap
  /// used the (usually larger, since it's a 44px/now-28px minimum touch
  /// target converted to sketch units) zoom-scaled radius - so what
  /// visually highlighted on hover and what a tap actually selected were
  /// two different sizes, most noticeably when zoomed out. Omitting
  /// [pixelsPerUnit] (as every existing unit test does, since none of them
  /// models a real zoom level) falls back to the flat [snapRadius],
  /// matching those tests' existing expectations unchanged.
  ///
  /// Bug fix (on-device feedback: "patterned curves/lines are still not
  /// selectable, dynamic highlight isn't working" / "mis-assignment
  /// between hit box for dynamic highlight and select"): this used to stop
  /// at [_entityAt] - it never consulted [_patternMirrorEntityAt] the way
  /// [_resolveSelectableAt] (the actual tap-resolution this is meant to
  /// preview) already does, so hovering a Pattern/Mirror instance's own
  /// derived copy in Select/Dimension mode always previewed nothing even
  /// though tapping it there genuinely did select it - the exact
  /// highlight-vs-select mismatch reported. Mirrors [_resolveSelectableAt]'s
  /// own fallback order and mode gate exactly (real geometry always wins;
  /// a synthetic copy is only ever a fallback, and only in the two modes
  /// that actually resolve one via [_resolveSelectableAt] in the first
  /// place - every other mode's own tap handler calls bare [_entityAt]
  /// directly, with no such fallback, so hovering shouldn't preview one
  /// there either).
  SketchSelection? hoveredEntity([double? pixelsPerUnit]) {
    if (_mode == SketchMode.draw || !isIdle) return null;
    final radius = pixelsPerUnit == null ? snapRadius : hitRadiusForPixelsPerUnit(pixelsPerUnit);
    final direct = _entityAt(cursorX, cursorY, radius, includeOrigin: true);
    if (direct != null) return direct;
    if (_mode != SketchMode.select && _mode != SketchMode.dimension) return null;
    return _patternMirrorEntityAt(cursorX, cursorY, radius);
  }

  /// Desktop input D4: a right click's selection rule (SOLIDWORKS) - the
  /// entity under the cursor ([hoveredEntity]) is selected, replacing the
  /// selection, unless it is already in it (then the selection stays, so a
  /// menu for several selected entities acts on all of them). Returns the
  /// entity, or null over empty canvas, in a draw tool, or on the origin
  /// (which is never selectable).
  /// W1b review: a right click on a dimension's label (a constraint's, or a linked offset's): selects it as a click would (replacing the
  /// selection unless it is already in it) so the entity menu acts on it. False for an id that is neither (a reference dimension's label).
  /// Only a dimension (a constraint with a value) or a linked offset's label: a relation glyph (H, V, parallel, Fix) sits on the geometry it
  /// relates, and a right click there means that geometry (`/code-review medium`).
  bool selectLabelForContextMenu(String labelId) {
    if (!isOffsetGroupId(labelId) && !_isDimensionConstraint(constraints[labelId])) return false;
    final hit = SketchSelection(kind: SelectionKind.constraint, id: labelId);
    if (!_selectionSet.any((s) => s.sameAs(hit))) {
      final saved = selectClick;
      selectClick = SelectClick.replace;
      selectEntity(hit);
      selectClick = saved;
    }
    return true;
  }

  static bool _isDimensionConstraint(ConstraintDto? c) =>
      c != null &&
      (c is DistanceConstraintDto ||
          c is AngleConstraintDto ||
          c is LineDistanceConstraintDto ||
          c is PointLineDistanceConstraintDto ||
          isLaidOutDimension(c));

  SketchSelection? selectUnderCursorForContextMenu([double? pixelsPerUnit]) {
    final hit = hoveredEntity(pixelsPerUnit);
    if (hit == null) return null;
    if (hit.kind == SelectionKind.point && hit.id == _originPointId) return null;
    if (!_selectionSet.any((s) => s.sameAs(hit))) {
      final saved = selectClick;
      selectClick = SelectClick.replace;
      selectEntity(hit);
      selectClick = saved;
    }
    return hit;
  }

  Timer? _centerRevealHideTimer;
  String? _revealedShapeCenterPointId;

  /// The Circle/Polygon centre Point currently revealed by hover - null
  /// (hidden) otherwise. On-device feedback: "when I hover over any part
  /// of a polygon or circle the midpoint should show as a centre mark and
  /// it should hide 3 seconds after the cursor is no longer hovering over
  /// part of that shape. This allows the user to see it, select it without
  /// it being otherwise distracting" - both centre Points used to be
  /// rendered unconditionally, every frame, with no gating at all
  /// (`sketch_canvas.dart`'s/`sketch_geometry_3d.dart`'s own per-point draw
  /// loops draw every entry in [points] - callers add `id ==
  /// revealedShapeCenterPointId` as one more condition alongside their
  /// existing selection check, not a new drawing path). See
  /// [_updateShapeCenterReveal] for how this gets set.
  String? get revealedShapeCenterPointId => _revealedShapeCenterPointId;

  /// Called from every cursor-movement entry point ([moveCursorAbsoluteScreen]/
  /// [moveCursorRelative]/[moveCursorToSketchPoint] - the same "runs on
  /// every cursor move" placement [_trackArcSweep] already has, covering
  /// both the 2D canvas and the 3D-embedded view identically since
  /// [SketchController] is shared by both). Hovering any part of a Circle
  /// (its own curve) or Polygon (any of its own Lines) reveals that
  /// shape's own centre Point immediately, cancelling any pending hide;
  /// moving off it starts (or leaves running, if already started) a 3-
  /// second [Timer] that clears the reveal when it fires - reset-on-re-
  /// hover, the same cancel/reschedule idiom the debounce Timers elsewhere
  /// in this codebase already use (e.g. `part_screen.dart`'s
  /// `_extrudeDebounce`), just repurposed to hide instead of fire-once.
  void _updateShapeCenterReveal() {
    final hovered = hoveredEntity();
    String? centerPointId;
    if (hovered != null && hovered.kind == SelectionKind.circle) {
      centerPointId = circles[hovered.id]?.centerPointId;
    } else if (hovered != null && hovered.kind == SelectionKind.point) {
      // The centre Point itself is hidden by default (see
      // revealedShapeCenterPointId's own doc comment), but hit-testing
      // doesn't care about render visibility - a cursor landing exactly on
      // an already-hidden centre still resolves as a direct Point hover,
      // and must reveal it the same as hovering the shape's own curve/
      // edges would.
      for (final circle in circles.values) {
        if (circle.centerPointId == hovered.id) {
          centerPointId = hovered.id;
          break;
        }
      }
      if (centerPointId == null) {
        for (final polygon in polygons.values) {
          if (polygon.centerPointId == hovered.id) {
            centerPointId = hovered.id;
            break;
          }
        }
      }
    } else if (hovered != null && hovered.kind == SelectionKind.line) {
      for (final polygon in polygons.values) {
        if (polygon.lineIds.contains(hovered.id)) {
          centerPointId = polygon.centerPointId;
          break;
        }
      }
    }

    if (centerPointId != null) {
      _centerRevealHideTimer?.cancel();
      _centerRevealHideTimer = null;
      _revealedShapeCenterPointId = centerPointId;
      return;
    }

    if (_revealedShapeCenterPointId != null && _centerRevealHideTimer == null) {
      _centerRevealHideTimer = Timer(const Duration(seconds: 3), () {
        _centerRevealHideTimer = null;
        _revealedShapeCenterPointId = null;
        notifyListeners();
      });
    }
  }

  /// The id of the existing Line whose midpoint is nearest the given
  /// location and within [radius], or null if none qualifies - the
  /// lookup behind making "Line midpoints usable when constraining or
  /// placing new entities" (new work package). A midpoint is never itself a
  /// stored Point until [_materializeMidpoint] actually creates one.
  String? _nearestLineMidpointId(double x, double y, double radius) {
    String? bestId;
    var bestDistSq = double.infinity;
    for (final line in lines.values) {
      if (isWorldAxisLine(line.id)) continue; // an axis has no midpoint (docs/origin-scope.md 5.1)
      final start = points[line.startPointId];
      final end = points[line.endPointId];
      if (start == null || end == null) continue;
      final mx = (start.x + end.x) / 2;
      final my = (start.y + end.y) / 2;
      final dx = x - mx;
      final dy = y - my;
      final distSq = dx * dx + dy * dy;
      if (distSq <= radius * radius && distSq < bestDistSq) {
        bestDistSq = distSq;
        bestId = line.id;
      }
    }
    return bestId;
  }

  /// The cursor-hovered construction-only snap target's current position,
  /// in sketch-space, or null if none is within [snapRadius] - drives the
  /// canvas's midpoint snap marker (new work package item 5's
  /// discoverability for an otherwise invisible snap target). On-device
  /// feedback: covers an intact Slot's own Arc apexes too now
  /// ([_nearestConstructionSnapAt]), not just a Line's midpoint - same
  /// marker, so it and the actual snap behaviour ([_resolveSelectableAt])
  /// never disagree.
  (double, double)? get hoveredLineMidpoint {
    return _nearestConstructionSnapAt(cursorX, cursorY, snapRadius)?.position;
  }

  /// Creates (or reuses, if one was already materialized at this exact
  /// location) a real backend Point at [lineId]'s current midpoint, kept
  /// coincident with the true midpoint via a native `at_midpoint` constraint
  /// (see [SketchApiClient.createAtMidpointConstraint]) as the Line's
  /// endpoints are later dragged/constrained. Used for midpoint-snap point
  /// placement only (Stage 16 item 9 moved the line-pair distance ghost off
  /// this path onto a real `LineDistanceConstraint` instead - see
  /// [confirmGhostValue]'s `lineDistance` branch - so a line-to-line
  /// dimension no longer creates any Points).
  Future<String> _materializeMidpoint(String lineId) async {
    final line = lines[lineId]!;
    final start = points[line.startPointId]!;
    final end = points[line.endPointId]!;
    final mx = (start.x + end.x) / 2;
    final my = (start.y + end.y) / 2;
    // Reuse only a Point already tied to this line's midpoint. An unrelated
    // Point (or the origin) that merely happens to sit there is not the
    // midpoint, and picking it would leave nothing tracking the line.
    for (final constraint in constraints.values) {
      if (constraint is AtMidpointConstraintDto &&
          constraint.lineId == lineId &&
          points.containsKey(constraint.pointId)) {
        return constraint.pointId;
      }
    }
    final created = await _api.createPoint(_sketchId!, mx, my);
    points[created.id] = SketchPointView(id: created.id, x: created.x, y: created.y);
    _pushUndo(() async {
      await _api.deletePoint(_sketchId!, created.id);
      points.remove(created.id);
    });

    // Midpoint: SLVS_C_AT_MIDPOINT — solver maintains point at geometric
    // midpoint of line as endpoints move
    final midpointConstraint = await _api.createAtMidpointConstraint(_sketchId!, created.id, lineId);
    constraints[midpointConstraint.id] = midpointConstraint;
    _pushUndo(() async {
      await _api.deleteConstraint(_sketchId!, midpointConstraint.id);
      constraints.remove(midpointConstraint.id);
    });

    return created.id;
  }

  /// The apex ("far tip") of an intact [slot]'s [isArc1] end-cap Arc - the
  /// point directly opposite the two straight sides, on the extended
  /// centreline at the Slot's own radius beyond that Arc's own centre (on-
  /// device feedback, confirmed with the user: "the midpoint of the arc at
  /// either end of the slot... also the end points of the construction
  /// line" - the centreline, extended). Same closed-form math as
  /// [_closedFormSlotGeometry]'s own corner recompute, just evaluated at
  /// the diametrically-opposite angle instead of at a/b/c/d. Null for a
  /// degenerate Slot (zero-length centreline or missing Points).
  (double, double)? _slotArcApex(SketchSlotView slot, {required bool isArc1}) {
    final c1 = points[slot.center1PointId];
    final c2 = points[slot.center2PointId];
    final a = points[slot.aPointId];
    if (c1 == null || c2 == null || a == null) return null;
    final dx = c2.x - c1.x;
    final dy = c2.y - c1.y;
    final length = math.sqrt(dx * dx + dy * dy);
    if (length < 1e-9) return null;
    final dirX = dx / length;
    final dirY = dy / length;
    final radius = math.sqrt(math.pow(a.x - c1.x, 2) + math.pow(a.y - c1.y, 2));
    return isArc1 ? (c1.x - dirX * radius, c1.y - dirY * radius) : (c2.x + dirX * radius, c2.y + dirY * radius);
  }

  /// The still-intact Slot (and which of its two Arcs) whose apex sits
  /// nearest [x]/[y] within [radius], or null - [_nearestLineMidpointId]'s
  /// own shape, applied to [_slotArcApex] instead of a Line's midpoint.
  (SketchSlotView, bool)? _nearestSlotArcApex(double x, double y, double radius) {
    (SketchSlotView, bool)? best;
    var bestDistSq = double.infinity;
    for (final slot in slots.values) {
      if (_intactSlotForPoint(slot.center1PointId) == null) continue;
      for (final isArc1 in [true, false]) {
        final apex = _slotArcApex(slot, isArc1: isArc1);
        if (apex == null) continue;
        final dx = x - apex.$1;
        final dy = y - apex.$2;
        final distSq = dx * dx + dy * dy;
        if (distSq <= radius * radius && distSq < bestDistSq) {
          bestDistSq = distSq;
          best = (slot, isArc1);
        }
      }
    }
    return best;
  }

  /// [_materializeMidpoint]'s counterpart for a Slot Arc's apex - a plain
  /// reference Point, reused if one already sits exactly there (same
  /// coincidence check). Deliberately unconstrained (no live-tracking
  /// constraint, unlike a Line midpoint's `AtMidpointConstraint`): the
  /// apex's own position is fully determined by the Slot's centres/radius,
  /// which already have their own closed-form drag recompute
  /// ([_closedFormSlotGeometry]) - there's no existing solver primitive for
  /// "stays diametrically opposite this Arc's own chord" to hang a second,
  /// redundant constraint off of, and this Point is a reference target for
  /// the user's own further dimensioning, not something meant to be
  /// dragged independently.
  Future<String> _materializeSlotArcApex(SketchSlotView slot, {required bool isArc1}) async {
    final apex = _slotArcApex(slot, isArc1: isArc1)!;
    for (final existing in points.values) {
      final dx = existing.x - apex.$1;
      final dy = existing.y - apex.$2;
      if (dx * dx + dy * dy <= 1e-9) return existing.id;
    }
    final created = await _api.createPoint(_sketchId!, apex.$1, apex.$2);
    points[created.id] = SketchPointView(id: created.id, x: created.x, y: created.y);
    _pushUndo(() async {
      await _api.deletePoint(_sketchId!, created.id);
      points.remove(created.id);
    });
    return created.id;
  }

  /// [_nearestSlotArcApex]'s own shape, applied to a Text's own corner/
  /// center handle positions ([textResizeHandle]/[textCenterHandle])
  /// instead of a Slot Arc's apex - on-device feedback ("bounding box and
  /// center lines are only visible when text is selected. user should be
  /// able to use them for dimensioning"): the corner and center handles
  /// are the two points on that bounding box actually worth dimensioning
  /// from/to (matching the granularity every other shape's own
  /// construction-snap targets already have - a Line exposes one
  /// midpoint, a Slot exposes its two Arc apexes, never *every* point
  /// along an edge), so this makes those two - not the full box outline
  /// itself, which stays pure paint-time chrome (see [textBox]'s own
  /// doc comment for why it has no real backing geometry at all) -
  /// tappable/dimension-pickable the exact same way. Checked regardless
  /// of whether [text] is the current Select-mode [selection] - unlike
  /// the bounding box's own *rendering* (gated on that, so an idle sketch
  /// full of Text isn't cluttered with boxes), a snap target needs no
  /// visual box drawn to be usable - the hover indicator
  /// ([hoveredLineMidpoint]) is this mechanism's own, box-independent
  /// discoverability cue, the same as it already is for a Line's
  /// midpoint or a Slot's own apex.
  (SketchTextView, bool isCorner)? _nearestTextHandleAt(double x, double y, double radius) {
    (SketchTextView, bool)? best;
    var bestDistSq = double.infinity;
    for (final text in texts.values) {
      final corner = textResizeHandle(text);
      if (corner != null) {
        final dx = x - corner.x;
        final dy = y - corner.y;
        final distSq = dx * dx + dy * dy;
        if (distSq <= radius * radius && distSq < bestDistSq) {
          bestDistSq = distSq;
          best = (text, true);
        }
      }
      final center = textCenterHandle(text);
      if (center != null) {
        final dx = x - center.x;
        final dy = y - center.y;
        final distSq = dx * dx + dy * dy;
        if (distSq <= radius * radius && distSq < bestDistSq) {
          bestDistSq = distSq;
          best = (text, false);
        }
      }
    }
    return best;
  }

  /// [_materializeSlotArcApex]'s own shape, for a Text's corner/center
  /// handle - deliberately unconstrained for the same reason: no existing
  /// solver primitive expresses "stays at this Text's own bounding-box
  /// corner/center" to hang a live-tracking constraint off of (the box
  /// itself has no backing geometry at all - see [textBox]'s own doc
  /// comment), so this is a one-shot reference Point, not something that
  /// re-tracks the Text if it's later resized/moved/re-rotated.
  Future<String> _materializeTextHandlePoint(SketchTextView text, {required bool isCorner}) async {
    final target = isCorner ? textResizeHandle(text) : textCenterHandle(text);
    final (x, y) = (target!.x, target.y);
    for (final existing in points.values) {
      final dx = existing.x - x;
      final dy = existing.y - y;
      if (dx * dx + dy * dy <= 1e-9) return existing.id;
    }
    final created = await _api.createPoint(_sketchId!, x, y);
    points[created.id] = SketchPointView(id: created.id, x: created.x, y: created.y);
    _pushUndo(() async {
      await _api.deletePoint(_sketchId!, created.id);
      points.remove(created.id);
    });
    return created.id;
  }

  /// The single lookup+materialize entry point every tap-to-place/tap-to-
  /// pick path goes through for a construction-only snap target not yet
  /// backed by a real Point - a Line's midpoint ([_nearestLineMidpointId]/
  /// [_materializeMidpoint]), an intact Slot's own Arc apex
  /// ([_nearestSlotArcApex]/[_materializeSlotArcApex]), or a Text's own
  /// corner/center handle ([_nearestTextHandleAt]/
  /// [_materializeTextHandlePoint]). Returns the target's current position
  /// (for a hover indicator, see [hoveredConstructionSnapPoint])
  /// alongside a callback that materializes it into a real Point on demand -
  /// callers that only need the position (rendering) never call it; callers
  /// that need a Point id (picking/placing) do.
  ({(double, double) position, Future<String> Function() materialize})? _nearestConstructionSnapAt(
    double x,
    double y,
    double radius,
  ) {
    final lineId = _nearestLineMidpointId(x, y, radius);
    if (lineId != null) {
      final line = lines[lineId]!;
      final start = points[line.startPointId]!;
      final end = points[line.endPointId]!;
      return (
        position: ((start.x + end.x) / 2, (start.y + end.y) / 2),
        materialize: () => _materializeMidpoint(lineId),
      );
    }
    final apexTarget = _nearestSlotArcApex(x, y, radius);
    if (apexTarget != null) {
      final (slot, isArc1) = apexTarget;
      final position = _slotArcApex(slot, isArc1: isArc1);
      if (position != null) {
        return (position: position, materialize: () => _materializeSlotArcApex(slot, isArc1: isArc1));
      }
    }
    final textHandleTarget = _nearestTextHandleAt(x, y, radius);
    if (textHandleTarget != null) {
      final (text, isCorner) = textHandleTarget;
      final position = isCorner ? textResizeHandle(text) : textCenterHandle(text);
      if (position != null) {
        return (
          position: (position.x, position.y),
          materialize: () => _materializeTextHandlePoint(text, isCorner: isCorner),
        );
      }
    }
    return null;
  }

  /// The id of an existing Point within [snapRadius] of [x]/[y] (closest
  /// one wins), excluding [excludeId] - generalizes the old origin-only
  /// snap so a new entity's endpoint/center/radius point can reuse *any*
  /// nearby existing Point (new work package item 2), not just the origin
  /// (which is itself just another entry in [points], so this subsumes the
  /// old [isHoveringOrigin]-driven behaviour automatically).
  ///
  /// Bug fix (found while adding the "never reuse the origin's own id"
  /// fix to [_pointIdAt]): the origin never wins a tie against a real,
  /// non-origin Point that's also in range - a Point already decoupled
  /// from the origin via a CoincidentConstraint sits at the *exact same*
  /// location as the origin itself, so without this a second tap there
  /// would find the origin as "nearest" (inserted first, so it wins ties)
  /// and spawn yet another new coincident Point instead of reconnecting to
  /// the one already there - an unbounded pile-up under repeated taps.
  /// Any in-range non-origin Point is preferred outright, even over a
  /// numerically-closer origin.
  String? _existingPointIdNear(double x, double y, {String? excludeId}) {
    final radius = _pointSnapRadius;
    String? bestId;
    var bestDistSq = double.infinity;
    String? originCandidateId;
    for (final point in points.values) {
      if (point.id == excludeId) continue;
      if (isAxisTip(point.id)) continue; // never snapped to (docs/origin-scope.md 5.4)
      final dx = x - point.x;
      final dy = y - point.y;
      final distSq = dx * dx + dy * dy;
      if (distSq > radius * radius) continue;
      if (point.id == _originPointId) {
        originCandidateId = point.id;
        continue;
      }
      if (distSq < bestDistSq) {
        bestDistSq = distSq;
        bestId = point.id;
      }
    }
    return bestId ?? originCandidateId;
  }

  /// Stage 15 item 4: the existing Point (if any) that the cursor is
  /// currently snapped to while placing a new entity - wraps
  /// [_existingPointIdNear] so the canvas's hover highlight and the actual
  /// snap a tap would commit to never disagree. Draw-mode only - select/
  /// dimension-mode taps don't place new entities, so there's nothing to
  /// preview snapping onto.
  String? get snapCandidatePointId {
    if (_mode != SketchMode.draw) return null;
    if (_activeTool == SketchTool.line) {
      final targetId = _lineEndTarget()?.pointId;
      if (targetId != null) return targetId;
    }
    return _existingPointIdNear(cursorX, cursorY);
  }

  /// Picks the midpoint of [lineId] from outside the 2D canvas (the embedded 3D
  /// sketcher's `'mid:<lineId>'` hits): materializes the Point tied to the line by
  /// an `at_midpoint` constraint (or reuses the one already there) and selects it,
  /// exactly what a Select/Dimension tap on the midpoint does in 2D.
  Future<void> selectLineMidpoint(String lineId) async {
    if (!lines.containsKey(lineId) || isWorldAxisLine(lineId) || _busy) return;
    String? pointId;
    await _runGuarded(() async {
      pointId = await _materializeMidpoint(lineId);
    });
    final id = pointId;
    if (id != null) selectEntity(SketchSelection(kind: SelectionKind.point, id: id));
  }

  /// The resolved tap target for [SketchMode.select]/[SketchMode.dimension]:
  /// a direct Point/Line/Circle hit, or - if the tap instead landed on a
  /// Line's midpoint - a real Point materialized there on the spot (new
  /// work package item 5). Points still win over everything else, same
  /// priority order as plain [_entityAt].
  ///
  /// Bug-fix: the midpoint check below used to pass [radius] (the full,
  /// zoom-scaled tap-hit radius, generous enough to cover an entire short
  /// Line) instead of the tight [snapRadius] every other midpoint check in
  /// this file uses ([hoveredLineMidpoint], [_pointIdAt]) - so a tap
  /// anywhere along a Line within the generous tap radius of its midpoint
  /// silently materialized and selected the midpoint instead of the Line
  /// itself, and disagreed with the hover indicator ([hoveredLineMidpoint]),
  /// which only lit up when genuinely close. This was the confirmed root
  /// cause of "unintended selections of midpoints" - fixed by matching the
  /// tight radius every other midpoint check already uses.
  Future<SketchSelection?> _resolveSelectableAt(double radius) async {
    final direct = _entityAt(cursorX, cursorY, radius, includeOrigin: true);
    if (direct != null && direct.kind == SelectionKind.point) return direct;
    final snap = _nearestConstructionSnapAt(cursorX, cursorY, snapRadius);
    if (snap != null) {
      final pointId = await snap.materialize();
      return SketchSelection(kind: SelectionKind.point, id: pointId);
    }
    if (direct != null) return direct;
    // Sketcher-roadmap Phase 7 follow-up: only consulted once real geometry
    // has already had its chance - see [_patternMirrorEntityAt]'s own doc
    // comment for why this isn't folded into [_entityAt] itself.
    return _patternMirrorEntityAt(cursorX, cursorY, radius);
  }

  /// Whether the drag-mode FAB is currently toggled on. While true, a tap
  /// picks up whichever Point/Line sits at the cursor (see [SketchCanvas]'s
  /// `_handleDragModeTap`/[dragGrabTargetAt]/[beginPointDrag]/
  /// [beginLineDrag]), a further tap drops it ([dropGrabbedEntity]), and
  /// any movement in between ("swipe", regardless of which touch/click
  /// gesture it's part of) repositions it via [updateGrabbedPosition] -
  /// replacing both the original timing-based "second tap within 350ms
  /// starts a drag" gesture and this controller's own first replacement
  /// (an immediate pointer-down grab), both of which produced false
  /// positives or felt like an awkward continuous hold. Sticky (stays on
  /// until toggled off again), matching every other tool-mode toggle in
  /// this controller (draw tools, construction methods).
  bool _dragModeEnabled = false;
  bool get dragModeEnabled => _dragModeEnabled;

  void toggleDragMode() {
    if (_dragModeEnabled) {
      // Turning drag mode off while something's grabbed would otherwise
      // strand it - the tap that drops it only fires while
      // dragModeEnabled is still true (see SketchCanvas._dispatchTap's
      // drag-mode branch), so it would never get another chance to drop.
      dropGrabbedEntity();
    }
    _dragModeEnabled = !_dragModeEnabled;
    notifyListeners();
  }

  /// Session N: whether the Line tool's live auto-constraint inference
  /// (Horizontal/Vertical included, not just the newer parallel/
  /// perpendicular/tangent/point-on-curve kinds - see
  /// [_combinedLineInference]) is suppressed for the *next* placement.
  /// Sticky like [dragModeEnabled], not a hold-to-suppress modifier - this
  /// is a touch-first app with no keyboard modifier to hold, so the FAB
  /// toggle is the whole mechanism (product decision: a toggle FAB visible
  /// only while a sketch drawing tool is active, mirrors
  /// [dragModeEnabled]'s own FAB exactly, just gated on
  /// [SketchMode.draw] instead of [SketchMode.select]).
  bool _inferenceSuppressed = false;
  bool get inferenceSuppressed => _inferenceSuppressed;

  void toggleInferenceSuppressed() {
    _inferenceSuppressed = !_inferenceSuppressed;
    notifyListeners();
  }

  /// Session N (#7): whether continuing a Line chain
  /// ([LineConstructionMethod.endToEnd] only) draws a tangent Arc instead
  /// of a straight Line for the *next* segment - and every one after that,
  /// until toggled off again (sticky, same shape as [dragModeEnabled]/
  /// [inferenceSuppressed]).
  ///
  /// Deliberately an explicit toggle, not an automatic "any non-straight
  /// drag becomes an arc" inference: this sketcher's default is a sharp
  /// corner at every chain vertex, and continuing to support that (a bent
  /// polyline is extremely common) means a mere direction change can't by
  /// itself switch entity types - SolidWorks's own real behaviour here is
  /// also a deliberate toggle (drag back over the last point, or a
  /// keyboard shortcut), never silent auto-detection, for exactly this
  /// reason. Only ever has a visible effect where
  /// [_tangentContinuationSource] finds something to actually continue
  /// tangent *from* - toggled on with no such source (a fresh, unconnected
  /// chain start), it draws an ordinary Line, same as if this were off.
  bool _tangentArcModeEnabled = false;
  bool get tangentArcModeEnabled => _tangentArcModeEnabled;

  void toggleTangentArcMode() {
    _tangentArcModeEnabled = !_tangentArcModeEnabled;
    notifyListeners();
  }

  /// New work package item 8's original double-click-drag target resolver:
  /// a directly-hit Point as-is, or - for a Line/Circle, neither of which
  /// is itself a Point - whichever of its constituent Points sits nearer
  /// [x]/[y], since a Line/Circle's shape is entirely defined by the Points
  /// it references and has no position of its own to drag. Returns null if
  /// nothing within [radius] qualifies, the sketch isn't in
  /// [SketchMode.select], or [isUnderConstrained] is false (nothing could
  /// move into anyway, so there's nothing to offer).
  ///
  /// Superseded by [dragGrabTargetAt] for the live drag-mode gesture (a
  /// Line now grabs as its own rigid body instead of collapsing to its
  /// nearest Point) - kept as-is, unused by [SketchCanvas] now, purely so
  /// the existing direct unit tests against it keep passing unchanged.
  String? dragTargetPointIdAt(double x, double y, double radius) {
    if (_mode != SketchMode.select || !isUnderConstrained) return null;
    final hit = _entityAt(x, y, radius);
    if (hit == null) return null;
    switch (hit.kind) {
      case SelectionKind.point:
        // On-device feedback ("converted edges... all the converted lines
        // are completely mobile... should be locked"): a directly-hit
        // Point offers nothing if it's locked (origin or otherwise), same
        // "nothing to offer, not a fallback" reasoning as the Line/Circle/
        // ... cases below.
        return _isPointDragLocked(hit.id) ? null : hit.id;
      case SelectionKind.line:
        final line = lines[hit.id]!;
        final start = points[line.startPointId]!;
        final end = points[line.endPointId]!;
        final distToStart = math.pow(x - start.x, 2) + math.pow(y - start.y, 2);
        final distToEnd = math.pow(x - end.x, 2) + math.pow(y - end.y, 2);
        final nearerId = distToStart <= distToEnd ? line.startPointId : line.endPointId;
        // A locked Point (the origin, or - on-device feedback - a
        // converted/external-reference one) is never a valid drag target -
        // if it's the nearer endpoint, there's nothing to offer, not a
        // silent fallback to the farther one.
        return _isPointDragLocked(nearerId) ? null : nearerId;
      case SelectionKind.circle:
        final circle = circles[hit.id]!;
        final nearerId = _nearestOf(
          x,
          y,
          [circle.centerPointId, circle.radiusPointId, ...circle.cardinalPointIds],
        );
        // Mirrors the Line case above.
        return _isPointDragLocked(nearerId) ? null : nearerId;
      case SelectionKind.arc:
        final arc = arcs[hit.id]!;
        final nearerId = _nearestOf(x, y, [arc.centerPointId, arc.startPointId, arc.endPointId]);
        return _isPointDragLocked(nearerId) ? null : nearerId;
      case SelectionKind.ellipse:
        final ellipse = ellipses[hit.id]!;
        final nearerId = _nearestOf(x, y, [ellipse.centerPointId, ellipse.majorPointId]);
        return _isPointDragLocked(nearerId) ? null : nearerId;
      case SelectionKind.ellipseArc:
        final ellipseArc = ellipseArcs[hit.id]!;
        final nearerId = _nearestOf(x, y, [
          ellipseArc.centerPointId,
          ellipseArc.majorPointId,
          ellipseArc.minorPointId,
          ellipseArc.startPointId,
          ellipseArc.endPointId,
        ]);
        return _isPointDragLocked(nearerId) ? null : nearerId;
      case SelectionKind.spline:
        final spline = splines[hit.id]!;
        final nearerId = _nearestOf(x, y, [...spline.throughPointIds, ...spline.controlPointIds]);
        return _isPointDragLocked(nearerId) ? null : nearerId;
      case SelectionKind.text:
        final text = texts[hit.id]!;
        return _isPointDragLocked(text.anchorPointId) ? null : text.anchorPointId;
      case SelectionKind.constraint:
      // [_entityAt] (this method's only caller of [hit]) never returns
      // either of these two kinds - only [_patternMirrorEntityAt] does,
      // which this drag-target lookup never consults (a patterned/
      // mirrored copy has no real Point of its own to drag toward).
      case SelectionKind.patternInstance:
      case SelectionKind.mirrorInstance:
        return null;
    }
  }

  /// The id, among [pointIds], whose Point sits nearest ([x], [y]) - shared
  /// by [dragTargetPointIdAt]/[dragGrabTargetAt]'s Circle (center/radius/
  /// four cardinal points) and Arc (center/start/end) cases, among others.
  String _nearestOf(double x, double y, List<String> pointIds) {
    var bestId = pointIds.first;
    var bestDistSq = double.infinity;
    for (final id in pointIds) {
      final point = points[id]!;
      final distSq = math.pow(x - point.x, 2) + math.pow(y - point.y, 2);
      if (distSq < bestDistSq) {
        bestDistSq = distSq.toDouble();
        bestId = id;
      }
    }
    return bestId;
  }

  /// Drag-mode's grab target at ([x], [y]): a directly-hit Point as a
  /// point-grab, or a directly-hit Line as a line-grab (see [beginLineDrag]
  /// - translated as a rigid body so its length/orientation stay fixed
  /// during the drag, unlike a Point's own single-endpoint grab). For a
  /// Circle, which has no rigid-body drag of its own yet, falls back to
  /// whichever of its center/radius Points sits nearer - the same
  /// fallback [dragTargetPointIdAt] used for both Lines and Circles before
  /// Lines got their own grab. Same gating as [dragTargetPointIdAt] (select
  /// mode + under-constrained).
  SketchSelection? dragGrabTargetAt(double x, double y, double radius) {
    if (_mode != SketchMode.select || !isUnderConstrained) return null;
    final hit = _entityAt(x, y, radius);
    if (hit == null) return null;
    switch (hit.kind) {
      case SelectionKind.point:
        // On-device feedback ("converted edges... all the converted lines
        // are completely mobile... should be locked").
        return _isPointDragLocked(hit.id) ? null : hit;
      case SelectionKind.line:
        final line = lines[hit.id]!;
        // A converted/external-reference Line has both endpoints locked -
        // refusing the grab here (rather than leaving it to [beginLineDrag]
        // to silently no-op) keeps this resolver's return value an honest
        // "yes, this can actually be dragged".
        if (_isPointDragLocked(line.startPointId) || _isPointDragLocked(line.endPointId)) return null;
        return hit;
      case SelectionKind.circle:
        final circle = circles[hit.id]!;
        final nearerId = _nearestOf(
          x,
          y,
          [circle.centerPointId, circle.radiusPointId, ...circle.cardinalPointIds],
        );
        return _isPointDragLocked(nearerId)
            ? null
            : SketchSelection(kind: SelectionKind.point, id: nearerId);
      case SelectionKind.arc:
        final arc = arcs[hit.id]!;
        final nearerId = _nearestOf(x, y, [arc.centerPointId, arc.startPointId, arc.endPointId]);
        return _isPointDragLocked(nearerId)
            ? null
            : SketchSelection(kind: SelectionKind.point, id: nearerId);
      case SelectionKind.ellipse:
        final ellipse = ellipses[hit.id]!;
        final nearerId = _nearestOf(x, y, [ellipse.centerPointId, ellipse.majorPointId]);
        return _isPointDragLocked(nearerId)
            ? null
            : SketchSelection(kind: SelectionKind.point, id: nearerId);
      case SelectionKind.ellipseArc:
        final ellipseArc = ellipseArcs[hit.id]!;
        final nearerId = _nearestOf(x, y, [
          ellipseArc.centerPointId,
          ellipseArc.majorPointId,
          ellipseArc.minorPointId,
          ellipseArc.startPointId,
          ellipseArc.endPointId,
        ]);
        return _isPointDragLocked(nearerId)
            ? null
            : SketchSelection(kind: SelectionKind.point, id: nearerId);
      case SelectionKind.spline:
        final spline = splines[hit.id]!;
        final nearerId = _nearestOf(x, y, [...spline.throughPointIds, ...spline.controlPointIds]);
        return _isPointDragLocked(nearerId)
            ? null
            : SketchSelection(kind: SelectionKind.point, id: nearerId);
      case SelectionKind.text:
        final text = texts[hit.id]!;
        return _isPointDragLocked(text.anchorPointId)
            ? null
            : SketchSelection(kind: SelectionKind.point, id: text.anchorPointId);
      case SelectionKind.constraint:
      // See [dragTargetPointIdAt]'s own identical trailing comment - never
      // actually reachable from [_entityAt]'s own result.
      case SelectionKind.patternInstance:
      case SelectionKind.mirrorInstance:
        return null;
    }
  }

  String? _draggingPointId;

  /// The pointer's position (the press point [beginPointDrag] / [beginLineDrag] was given, else [cursorX]/[cursorY]) and the
  /// dragged Point's own position, both as of the moment the drag started - the fixed reference
  /// [updatePointDrag] computes every subsequent position from (see its doc
  /// comment for why this, rather than the touch's raw position, is what
  /// gets PATCHed).
  double? _dragOriginCursorX;
  double? _dragOriginCursorY;
  double? _dragOriginPointX;
  double? _dragOriginPointY;

  /// While a hybrid drag is in progress (see [_hybridStructuralFor]): the dragged shape's structural
  /// constraint ids, and every Point's position when the drag began (for one undo entry that restores
  /// the lot). Both null otherwise.
  Set<String>? _dragHybridStructural;
  Map<String, (double, double)>? _dragStartPoints;

  /// Every Point id [_trySolveDuringDragLocally] has reflowed locally since
  /// the current drag began (cleared by [beginPointDrag]/[beginLineDrag]) -
  /// closes the dominant bug behind "dragging still looks broken after the
  /// drop even though the guards caught it mid-drag": a successful local
  /// solve only ever updates the client's own [points] map, never PATCHes
  /// the backend (that's deliberate - no network round trip on the hot
  /// per-frame path), so without this the backend's own stored positions
  /// for every reflowed point sit frozen at their pre-drag values for the
  /// whole drag. It also includes the dragged Point itself whenever its
  /// clamped position differs from the raw cursor value (the live clamp of
  /// [projectSketch]: a constrained point slides along the permitted path) -
  /// not a bug: the backend needs that corrected value synced too, same as
  /// every other reflowed Point. [endPointDrag]'s final solve
  /// would then hand the backend a single, discontinuous jump ("everything
  /// at rest" straight to "the dropped shape") - exactly the condition a
  /// Newton solver has no protection against (see this session's own
  /// solver-drag-findings write-up). Synced back to the backend right
  /// before that final solve instead, so it settles from an already-
  /// correct seed rather than blindly re-deriving it.
  final Set<String> _dragReflowedPointIds = {};

  /// Bug fix: dragging used to move only the dragged Point (an unconstrained
  /// PATCH) and never re-solve until the drag ended - one big single-step
  /// re-solve, anchored at wherever the cursor was finally dropped. For a
  /// tightly-coupled constraint system (e.g. a regular Polygon's equal-
  /// length/equal-radius/angle chain) that single big jump gives Newton's
  /// method no reason to stay on the same continuous branch it started on,
  /// so it can converge to a different, also-locally-valid but visually
  /// wrong root (a folded/self-intersecting polygon, a flipped dimension) -
  /// reported on-device as shapes "breaking" mid-drag. [updatePointDrag] now
  /// also re-solves periodically *during* the drag (throttled - a real
  /// network round trip per solve, not free), each step seeded from the
  /// last converged state, so it can't jump distant roots. [_lastDragSolveAt]
  /// resets per-drag so a fresh drag always solves on its first move rather
  /// than inheriting a previous drag's throttle timing; [_dragSolveInFlight]
  /// drops (rather than queues) a new solve while one's still outstanding,
  /// the same "stale requests are dropped, not queued" tradeoff every other
  /// unsequenced PATCH in this file already makes.
  DateTime? _lastDragSolveAt;
  bool _dragSolveInFlight = false;
  static const _dragSolveThrottle = Duration(milliseconds: 120);

  /// The Point currently being live-dragged via [beginPointDrag], or null if
  /// no drag is in progress - the canvas reads this to suppress its normal
  /// hover/cursor-move handling while a drag owns pointer-move events.
  String? get draggingPointId => _draggingPointId;

  /// The Polygon [pointId] is a vertex of, or null if it isn't one -
  /// [beginPointDrag]/[updatePointDrag]/[endPointDrag] use this to
  /// reinterpret a vertex drag as a circumradius-dimension edit rather than
  /// a free geometric move (see [updatePointDrag]'s own doc comment for
  /// why): every vertex, not just index 0, resizes the same shared circle.
  SketchPolygonView? _polygonForVertex(String pointId) {
    for (final polygon in polygons.values) {
      if (polygon.vertexPointIds.contains(pointId)) return polygon;
    }
    return null;
  }

  /// [polygon]'s one real circumradius `DistanceConstraint` (center to
  /// vertex 0) - identified the same way the controller's own tests do,
  /// by its two endpoint Points, since [SketchPolygonView] itself doesn't
  /// carry the constraint id (the API response only exposes the derived
  /// [PolygonDto.radius] value, not which Constraint produced it).
  DistanceConstraintDto? _polygonRadiusConstraint(SketchPolygonView polygon) {
    // The circumscribed reference circle's own radius constraint shares these
    // exact endpoints, so more than one can match - prefer a confirmed
    // (non-provisional) one, since that is the one a user dimension drives.
    DistanceConstraintDto? fallback;
    for (final constraint in constraints.values) {
      if (constraint is DistanceConstraintDto &&
          constraint.pointAId == polygon.centerPointId &&
          constraint.pointBId == polygon.vertexPointIds[0]) {
        if (!constraint.provisional) return constraint;
        fallback ??= constraint;
      }
    }
    return fallback;
  }

  /// The circumradius a user dimension currently *drives* for [polygon], or
  /// null when none is confirmed (the Polygon is then free to resize).
  /// Confirmed means a non-provisional centre-to-vertex-0 distance (the
  /// Polygon's own radius or the circumscribed reference circle's - they
  /// share endpoints), or a confirmed inscribed-circle radius, which
  /// implies `R = inradius / cos(pi / sides)`.
  double? _confirmedPolygonCircumradius(SketchPolygonView polygon) {
    final radius = _polygonRadiusConstraint(polygon);
    if (radius != null && !radius.provisional) return radius.distance;
    final inscribedCircle = polygon.inscribedCircleId != null ? circles[polygon.inscribedCircleId] : null;
    if (inscribedCircle != null) {
      final inscribed = _circleRadiusConstraint(inscribedCircle);
      if (inscribed != null && !inscribed.provisional) {
        return inscribed.distance / math.cos(math.pi / polygon.sides);
      }
    }
    return null;
  }

  /// [_polygonRadiusConstraint]'s counterpart for Circle - identified the
  /// same way, by its two endpoint Points (centre, radius Point), since
  /// [SketchCircleView] itself doesn't carry the constraint id either.
  DistanceConstraintDto? _circleRadiusConstraint(SketchCircleView circle) {
    for (final constraint in constraints.values) {
      if (constraint is DistanceConstraintDto &&
          constraint.pointAId == circle.centerPointId &&
          constraint.pointBId == circle.radiusPointId) {
        return constraint;
      }
    }
    return null;
  }

  /// [_polygonRadiusConstraint]'s counterpart for Slot - identified the same
  /// way, by its two endpoint Points (center1, a), since [SketchSlotView]
  /// itself doesn't carry the constraint id either.
  DistanceConstraintDto? _slotRadiusConstraint(SketchSlotView slot) {
    for (final constraint in constraints.values) {
      if (constraint is DistanceConstraintDto &&
          constraint.pointAId == slot.center1PointId &&
          constraint.pointBId == slot.aPointId) {
        return constraint;
      }
    }
    return null;
  }

  /// [_polygonRadiusConstraint]'s counterpart for Arc - identified the same
  /// way, by its two endpoint Points (center, start): see [SketchArcView]/
  /// the backend's `Arc` docstring - `radius_constraint_id` always pins
  /// center-to-start specifically, the end Point tracks it via a separate
  /// `EqualRadiusConstraint` rather than its own independent Distance.
  DistanceConstraintDto? _arcRadiusConstraint(SketchArcView arc) {
    for (final constraint in constraints.values) {
      if (constraint is DistanceConstraintDto &&
          constraint.pointAId == arc.centerPointId &&
          constraint.pointBId == arc.startPointId) {
        return constraint;
      }
    }
    return null;
  }

  /// [_polygonRadiusConstraint]'s counterpart for Ellipse's major axis -
  /// identified the same way, by its two endpoint Points (center, major).
  /// Unlike every other closed-form shape here, an Ellipse has *two*
  /// independent radius dimensions (see [SketchEllipseView]/the backend's
  /// `Ellipse` docstring) - this and [_ellipseMinorRadiusConstraint] are
  /// each looked up and settled separately in [_settleClosedFormShapeDrag].
  DistanceConstraintDto? _ellipseMajorRadiusConstraint(SketchEllipseView ellipse) {
    for (final constraint in constraints.values) {
      if (constraint is DistanceConstraintDto &&
          constraint.pointAId == ellipse.centerPointId &&
          constraint.pointBId == ellipse.majorPointId) {
        return constraint;
      }
    }
    return null;
  }

  /// [_ellipseMajorRadiusConstraint]'s counterpart for the minor axis.
  DistanceConstraintDto? _ellipseMinorRadiusConstraint(SketchEllipseView ellipse) {
    for (final constraint in constraints.values) {
      if (constraint is DistanceConstraintDto &&
          constraint.pointAId == ellipse.centerPointId &&
          constraint.pointBId == ellipse.minorPointId) {
        return constraint;
      }
    }
    return null;
  }

  /// Per shape entity id (circle, arc, slot, ellipse, ellipse arc, rectangle): the constraints that
  /// only hold that shape together, as reported by the backend (`structural_constraint_ids`).
  /// Anything else touching the shape is a user constraint, and a drag must honour it - see
  /// [_shapeHasUserConstraints]. An id with no entry here (a shape created by a path that never saw
  /// its DTO) is treated as unknown, which keeps the plain closed-form drag.
  final Map<String, Set<String>> _structuralConstraintIds = {};

  void _noteStructural(String entityId, List<String> ids) => _structuralConstraintIds[entityId] = ids.toSet();

  /// A freshly made Slot's construction chords (a to b, c to d; DOF plan part 4d) into [lines], as the
  /// backend made them. Nothing for a backend older than 4d, whose Slots have none.
  void _addSlotChordLines(String? chord1Id, String? chord2Id, SlotDto slot) {
    if (chord1Id != null) {
      lines[chord1Id] =
          SketchLineView(id: chord1Id, startPointId: slot.aPointId, endPointId: slot.bPointId, construction: true);
    }
    if (chord2Id != null) {
      lines[chord2Id] =
          SketchLineView(id: chord2Id, startPointId: slot.cPointId, endPointId: slot.dPointId, construction: true);
    }
  }

  /// The still-*intact* Polygon [pointId] belongs to - as a vertex *or* as
  /// its own centre - or null. "Intact" - every Line this Polygon's own
  /// [SketchApiClient.createPolygon] call created is still present,
  /// unmodified - is what actually licenses [_closedFormPolygonVertices]'s
  /// no-solver drag path below: the moment a trim or an individual Line/
  /// Point delete breaks that (checked live against [lines]/[points], not
  /// a stored flag, so it's picked up automatically with no extra
  /// bookkeeping anywhere else in the app), this returns null and dragging
  /// silently falls back to the ordinary, general constraint-solver path -
  /// correct for what's left, since it's no longer a rigid regular shape.
  ///
  /// Bug fix (on-device feedback: dragging a Polygon's centre "completely
  /// broke, collapsed"): this used to delegate entirely to
  /// [_polygonForVertex] (this method's own, looser, longstanding vertex-
  /// membership-*only* check, still used unchanged by the *confirmed-
  /// dimension-edit* reinterpretation elsewhere, where a centre drag has no
  /// meaning), which never matches a centre Point id - so a centre drag
  /// always fell through to the general solver path, never the closed-form
  /// one, unlike Circle/Arc/Ellipse/Slot (each of which does handle its own
  /// centre drag in closed form). Invisible while the radius dimension was
  /// already confirmed (the general path still converges correctly there -
  /// see the Circle/Polygon soft-drag validation work), but while it's
  /// still provisional (the common case right after drawing one), the
  /// solver skips that Constraint entirely by design, leaving every
  /// vertex's own distance from the dragged centre with nothing pinning it
  /// at all - free to collapse toward zero, the exact class of bug closed-
  /// form dragging exists to prevent in the first place.
  SketchPolygonView? _intactPolygonForVertex(String pointId) {
    SketchPolygonView? polygon;
    for (final candidate in polygons.values) {
      if (pointId == candidate.centerPointId || candidate.vertexPointIds.contains(pointId)) {
        polygon = candidate;
        break;
      }
    }
    if (polygon == null) return null;
    if (!points.containsKey(polygon.centerPointId)) return null;
    for (final vertexId in polygon.vertexPointIds) {
      if (!points.containsKey(vertexId)) return null;
    }
    for (final lineId in polygon.lineIds) {
      if (!lines.containsKey(lineId)) return null;
    }
    for (final lineId in polygon.radialLineIds) {
      if (!lines.containsKey(lineId)) return null;
    }
    // The closed-form drag only knows the regular-shape formula and the radius dimensions. A user
    // constraint of any other kind (across-flats, corner-to-corner, horizontal/vertical or parallel on
    // an edge, a tie to other geometry, ...) must drive. With a local solver that is the hybrid drag
    // (see [_hybridStructuralFor]); without one, fall back to the general path via the backend.
    return polygon;
  }

  /// [constraint]'s value when it is a confirmed (user) dimension, else null: provisional ones are
  /// only placeholders and never drive.
  double? _drivingDistance(DistanceConstraintDto? constraint) =>
      constraint != null && !constraint.provisional ? constraint.distance : null;

  /// Whether a confirmed dimension leaves a drag of [pointId] on [slot] nothing to change: a corner
  /// drag only ever sets the radius, so a confirmed radius blocks it (the grab is refused up front,
  /// like a Circle with a pinned centre).
  bool _slotDragBlocked(SketchSlotView slot, String pointId) {
    final isCorner = pointId == slot.aPointId ||
        pointId == slot.bPointId ||
        pointId == slot.cPointId ||
        pointId == slot.dPointId;
    return isCorner && _drivingDistance(_slotRadiusConstraint(slot)) != null;
  }

  /// [_slotDragBlocked]'s counterpart for an Ellipse: a minor-axis drag only ever sets the minor
  /// radius (the axis direction comes from the major point), so a confirmed minor radius blocks it.
  /// A major-axis drag stays allowed - with a confirmed major radius it only rotates the ellipse.
  bool _ellipseDragBlocked(SketchEllipseView ellipse, String pointId) =>
      (pointId == ellipse.minorPointId || pointId == ellipse.minorPointNegId) &&
      _drivingDistance(_ellipseMinorRadiusConstraint(ellipse)) != null;

  /// [_ellipseDragBlocked]'s counterpart for an EllipseArc.
  bool _ellipseArcDragBlocked(SketchEllipseArcView ellipseArc, String pointId) =>
      pointId == ellipseArc.minorPointId && _drivingDistance(_ellipseArcMinorRadiusConstraint(ellipseArc)) != null;

  /// Whether any constraint outside [structural] references one of [pointIds] / [lineIds]: a user
  /// constraint (an across-flats dimension, a horizontal or parallel tie, a coincidence with other
  /// geometry, ...) that a drag of the shape must honour.
  bool _shapeHasUserConstraints(Set<String> structural, Set<String> pointIds, Set<String> lineIds) {
    for (final constraint in constraints.values) {
      if (structural.contains(constraint.id)) continue;
      final refs = _constraintReferences(constraint);
      if (refs.pointIds.any(pointIds.contains) || refs.lineIds.any(lineIds.contains)) return true;
    }
    return false;
  }

  /// The hybrid drag: for an intact closed-form shape that a user constraint touches (and where a local
  /// solver exists), each drag frame is the shape's formula proposing a position, then the solver
  /// clamping that proposal to what the constraints allow - so the shape stays rigid and regular, a
  /// constrained point slides along the permitted path, and nothing needs the cursor to be allowed.
  /// Returns the shape's structural constraint ids (the placeholders to switch on during the solve)
  /// when this drag is hybrid, else null (a plain closed-form drag, or the general path).
  ///
  /// A vertex/rim drag never moves the centre, so constraints that only involve the centre don't count
  /// there; a centre drag counts them. Shapes whose structural ids were never learned count as having
  /// none, which keeps the plain closed-form drag.
  Set<String>? _hybridStructuralFor(String pointId) {
    final polygon = _intactPolygonForVertex(pointId);
    if (polygon != null) {
      final centre = pointId == polygon.centerPointId;
      return _polygonHasUserConstraints(polygon, centreDrag: centre) ? {...polygon.structuralConstraintIds} : null;
    }
    final slot = _intactSlotForPoint(pointId);
    if (slot != null) {
      final structural = _structuralConstraintIds[slot.id];
      if (structural == null) return null;
      final centre = pointId == slot.center1PointId || pointId == slot.center2PointId;
      final points = {
        slot.aPointId,
        slot.bPointId,
        slot.cPointId,
        slot.dPointId,
        if (centre) ...[slot.center1PointId, slot.center2PointId],
      };
      final lines = {slot.line1Id, slot.line2Id, if (centre) slot.centerlineId, ...?slot.chordIds};
      return _shapeHasUserConstraints(structural, points, lines) ? structural : null;
    }
    final circle = _intactCircleForPoint(pointId);
    if (circle != null) {
      final structural = _structuralConstraintIds[circle.id];
      if (structural == null) return null;
      final centre = pointId == circle.centerPointId;
      final points = {circle.radiusPointId, ...circle.cardinalPointIds, if (centre) circle.centerPointId};
      return _shapeHasUserConstraints(structural, points, const {}) ? structural : null;
    }
    final arc = _intactArcForPoint(pointId);
    if (arc != null) {
      final structural = _structuralConstraintIds[arc.id];
      if (structural == null) return null;
      final centre = pointId == arc.centerPointId;
      final points = {arc.startPointId, arc.endPointId, if (centre) arc.centerPointId};
      return _shapeHasUserConstraints(structural, points, const {}) ? structural : null;
    }
    final ellipse = _intactEllipseForPoint(pointId);
    if (ellipse != null) {
      final structural = _structuralConstraintIds[ellipse.id];
      if (structural == null) return null;
      final centre = pointId == ellipse.centerPointId;
      final points = {
        ellipse.majorPointId,
        ellipse.majorPointNegId,
        ellipse.minorPointId,
        ellipse.minorPointNegId,
        if (centre) ellipse.centerPointId,
      };
      final lines = {ellipse.majorAxisLineId, ellipse.minorAxisLineId};
      return _shapeHasUserConstraints(structural, points, lines) ? structural : null;
    }
    final ellipseArc = _intactEllipseArcForPoint(pointId);
    if (ellipseArc != null) {
      final structural = _structuralConstraintIds[ellipseArc.id];
      if (structural == null) return null;
      final centre = pointId == ellipseArc.centerPointId;
      final points = {
        ellipseArc.majorPointId,
        ellipseArc.minorPointId,
        ellipseArc.startPointId,
        ellipseArc.endPointId,
        if (centre) ellipseArc.centerPointId,
      };
      final lines = {ellipseArc.majorAxisLineId, ellipseArc.minorAxisLineId};
      return _shapeHasUserConstraints(structural, points, lines) ? structural : null;
    }
    final rectangle = _intactRectangleForPoint(pointId);
    if (rectangle != null) {
      final structural = _structuralConstraintIds[rectangle.id];
      if (structural == null) return null;
      final points = {...rectangle.cornerPointIds, if (rectangle.centerPointId != null) rectangle.centerPointId!};
      final lines = {
        ...rectangle.lineIds,
        if (rectangle.diagonalLineId != null) rectangle.diagonalLineId!,
        if (rectangle.diagonal2LineId != null) rectangle.diagonal2LineId!,
      };
      return _shapeHasUserConstraints(structural, points, lines) ? structural : null;
    }
    return null;
  }

  /// One hybrid drag frame: [positions] is the formula's proposal for the shape's Points. The shape's
  /// unconfirmed size constraints (those in [structural]) are switched on at the sizes [positions] implies,
  /// then the local solver clamps the proposal to the confirmed constraints, soft-dragging [draggedId] so
  /// it slides along whatever the constraints permit. A frame the solver (or its guards) rejects is
  /// dropped: the shape stays where the last good frame left it rather than jumping.
  ///
  /// The clamp step is the one place this depends on the local solver ([_trySolveDuringDragLocally]); a
  /// different per-frame constraint projector can replace it without touching the shape formulas.
  Map<String, double> _runHybridDragFrame(
    Map<String, (double, double)> positions,
    String draggedId,
    Set<String> structural,
  ) {
    (double, double)? at(String id) {
      final proposed = positions[id];
      if (proposed != null) return proposed;
      final existing = points[id];
      return existing == null ? null : (existing.x, existing.y);
    }

    final sizes = <String, double>{};
    for (final constraint in constraints.values) {
      if (constraint is DistanceConstraintDto && constraint.provisional && structural.contains(constraint.id)) {
        final a = at(constraint.pointAId);
        final b = at(constraint.pointBId);
        if (a != null && b != null) {
          sizes[constraint.id] = math.sqrt(math.pow(b.$1 - a.$1, 2) + math.pow(b.$2 - a.$2, 2));
        }
      }
    }
    if (!_trySolveDuringDragLocally([draggedId], seed: positions, provisionalDistances: sizes) &&
        _dragSolveUnsupported) {
      // A constraint in the group has no local model (a spline tangency): nothing can clamp the proposal, so it is
      // applied as the plain closed-form drag (the old no-solver behaviour) and the drop's backend solve settles it.
      unawaited(_applyClosedFormPositions(positions, sync: false));
    }
    return sizes;
  }

  /// The last closed-form shape proposal a point drag computed (null when the last frame of a shape drag computed none, and
  /// outside shape drags it is stale): the grabbed point, every shape point's target, the provisional sizes switched on
  /// (hybrid frames only) and whether the frame was clamped. Read by the shape-proposal vectors
  /// (`docs/motion/sketch-projector-spec.md` section 13); nothing in the app reads it.
  @visibleForTesting
  ({String grabbed, Map<String, (double, double)> proposal, Map<String, double> provisional, bool hybrid})?
      debugLastShapeProposal;

  /// What dragging [draggedPointId] may do to an intact [polygon], mirroring [_circleDragMode]:
  /// a centre drag translates (blocked when the centre is fully pinned); a vertex drag resizes
  /// unless a confirmed radius dimension drives the size, in which case it only rotates.
  PolygonDragMode _polygonDragMode(SketchPolygonView polygon, String draggedPointId) {
    if (draggedPointId == polygon.centerPointId) {
      return isPointPinned(polygon.centerPointId) ? PolygonDragMode.blocked : PolygonDragMode.resize;
    }
    return _confirmedPolygonCircumradius(polygon) != null ? PolygonDragMode.rotateOnly : PolygonDragMode.resize;
  }

  /// Whether any constraint other than [polygon]'s own structural ones
  /// (`SketchPolygonView.structuralConstraintIds`) references one of its
  /// Points, edge/radial Lines or reference-circle Points.
  ///
  /// A vertex drag never moves the centre, so constraints that only involve the centre (grounded
  /// on the origin, dimensioned to other geometry, ...) cannot be violated by it and are ignored
  /// there; a [centreDrag] counts them too.
  bool _polygonHasUserConstraints(SketchPolygonView polygon, {required bool centreDrag}) {
    final pointIds = <String>{if (centreDrag) polygon.centerPointId, ...polygon.vertexPointIds};
    final lineIds = <String>{...polygon.lineIds, ...polygon.radialLineIds};
    for (final circleId in [polygon.circumscribedCircleId, polygon.inscribedCircleId]) {
      final circle = circleId == null ? null : circles[circleId];
      if (circle == null) continue;
      pointIds
        ..add(circle.radiusPointId)
        ..addAll(circle.cardinalPointIds);
    }
    for (final constraint in constraints.values) {
      if (polygon.structuralConstraintIds.contains(constraint.id)) continue;
      final refs = _constraintReferences(constraint);
      if (refs.pointIds.any(pointIds.contains) || refs.lineIds.any(lineIds.contains)) return true;
    }
    return false;
  }

  /// [_intactPolygonForVertex]'s counterpart for Slot - true "intact"ness
  /// (every Point/Line/Arc [SketchApiClient.createSlot] created, still
  /// present unmodified) rather than [SketchSlotView]'s bare existence,
  /// same reasoning and the same "falls back to the general solver path
  /// the instant this is no longer true" contract.
  SketchSlotView? _intactSlotForPoint(String pointId) {
    for (final slot in slots.values) {
      final isMember = pointId == slot.center1PointId ||
          pointId == slot.center2PointId ||
          pointId == slot.aPointId ||
          pointId == slot.bPointId ||
          pointId == slot.cPointId ||
          pointId == slot.dPointId;
      if (!isMember) continue;
      final intact = points.containsKey(slot.center1PointId) &&
          points.containsKey(slot.center2PointId) &&
          points.containsKey(slot.aPointId) &&
          points.containsKey(slot.bPointId) &&
          points.containsKey(slot.cPointId) &&
          points.containsKey(slot.dPointId) &&
          slot.ownLineIds.every(lines.containsKey) &&
          arcs.containsKey(slot.arc1Id) &&
          arcs.containsKey(slot.arc2Id);
      return intact ? slot : null;
    }
    return null;
  }

  /// Every vertex of an intact regular [polygon], recomputed directly from
  /// its own centre + [draggedVertexId]'s new position (`(targetX,
  /// targetY)`) - the exact closed-form formula `add_polygon` itself uses
  /// (`center + radius * (cos/sin(baseAngle + 2*pi*i/sides))`), evaluated
  /// directly instead of via an iterative constraint solve. A formula has
  /// exactly one answer - there is no "wrong root" for this to find, unlike
  /// [_trySolveDuringDragLocally]'s general path. Null only if [target]
  /// coincides with the centre (degenerate/zero radius) or [draggedVertexId]
  /// genuinely isn't one of [polygon]'s own vertices.
  ///
  /// [_closedFormCircleGeometry]'s own centre branch, mirrored exactly: a
  /// centre drag translates every vertex by the same delta, radius and
  /// orientation both untouched - see [_intactPolygonForVertex]'s own doc
  /// comment for the bug this closes (a centre drag used to reach the
  /// general solver path at all, with nothing protecting a still-
  /// provisional radius from collapsing).
  ///
  /// Bug fix (on-device feedback: "dragging a polygon with the reference
  /// circles in place... jumpy and bad solving"): the circumscribed
  /// reference circle needs no special handling here - it shares the
  /// Polygon's own centre/first-vertex Points directly (see
  /// `Sketch.add_polygon`'s own doc comment), so it already tracks live via
  /// the ordinary vertex/centre positions above. The *inscribed* one is a
  /// genuinely separate Point though (tangent to the first edge, not
  /// coincident with any vertex - same doc comment), which this used to
  /// leave out of the returned map entirely: frozen at its pre-drag
  /// position for the whole live drag (this is the closed-form path -
  /// nothing else moves it either) and only snapped to its correct tangent
  /// position once the drop's own settle/general-solve reconciled the real
  /// TangentConstraint, reading as a stale, disconnected circle mid-drag
  /// followed by a visible jump at release. Recomputed directly here
  /// instead, at the mathematically exact inradius
  /// (`circumradius * cos(pi / sides)`, the same formula `add_polygon`
  /// itself seeds it at) in the direction of the first edge's own midpoint
  /// (`baseAngle + pi / sides` - halfway between vertex 0 and vertex 1,
  /// which is where a regular polygon's incircle is tangent to that edge
  /// by construction) - a formula, exactly like every other Point this
  /// method already computes, so it stays live throughout the drag with no
  /// separate solve needed. Silently skipped (not an error) when this
  /// Polygon has no inscribed circle, or its own radius Point has gone
  /// missing independently of the Polygon itself (e.g. deleted directly).
  Map<String, (double, double)>? _closedFormPolygonVertices(
    SketchPolygonView polygon,
    String draggedVertexId,
    double targetX,
    double targetY,
  ) {
    final center = points[polygon.centerPointId];
    if (center == null) return null;
    final inscribedCircle = polygon.inscribedCircleId != null ? circles[polygon.inscribedCircleId] : null;
    final inscribedRadiusPointId =
        inscribedCircle != null && points.containsKey(inscribedCircle.radiusPointId) ? inscribedCircle.radiusPointId : null;
    if (draggedVertexId == polygon.centerPointId) {
      final dx = targetX - center.x;
      final dy = targetY - center.y;
      final result = <String, (double, double)>{polygon.centerPointId: (targetX, targetY)};
      for (final vertexId in polygon.vertexPointIds) {
        final p = points[vertexId];
        if (p != null) result[vertexId] = (p.x + dx, p.y + dy);
      }
      if (inscribedRadiusPointId != null) {
        final p = points[inscribedRadiusPointId]!;
        result[inscribedRadiusPointId] = (p.x + dx, p.y + dy);
      }
      return result;
    }
    final index = polygon.vertexPointIds.indexOf(draggedVertexId);
    if (index == -1) return null;
    final dx = targetX - center.x;
    final dy = targetY - center.y;
    final dragRadius = math.sqrt(dx * dx + dy * dy);
    if (dragRadius < 1e-9) return null;
    // A confirmed circumradius (or inscribed radius) drives: the drag then only
    // rotates the polygon, the size stays clamped to the dimension.
    final radius = _confirmedPolygonCircumradius(polygon) ?? dragRadius;
    final baseAngle = math.atan2(dy, dx) - 2 * math.pi * index / polygon.sides;
    final result = <String, (double, double)>{};
    for (var i = 0; i < polygon.vertexPointIds.length; i++) {
      final angle = baseAngle + 2 * math.pi * i / polygon.sides;
      result[polygon.vertexPointIds[i]] = (center.x + radius * math.cos(angle), center.y + radius * math.sin(angle));
    }
    if (inscribedRadiusPointId != null) {
      final inscribedConstraint = _circleRadiusConstraint(inscribedCircle!);
      final inradius = (inscribedConstraint != null && !inscribedConstraint.provisional)
          ? inscribedConstraint.distance
          : radius * math.cos(math.pi / polygon.sides);
      final midAngle = baseAngle + math.pi / polygon.sides;
      result[inscribedRadiusPointId] =
          (center.x + inradius * math.cos(midAngle), center.y + inradius * math.sin(midAngle));
    }
    return result;
  }

  /// [_closedFormPolygonVertices]'s counterpart for Slot - every corner (and
  /// both centres) of an intact [slot], recomputed directly via
  /// [_slotCorners]'s own formula from [draggedPointId]'s new position
  /// (`(targetX, targetY)`). Dragging a corner (a/b/c/d) keeps both centres
  /// fixed and re-derives the radius as the perpendicular distance from the
  /// target to the (fixed) centreline - the same math [_clickSlotTool]'s own
  /// tap-3 already uses to place a Slot in the first place. Dragging a
  /// centre keeps the *other* centre and the Slot's current radius fixed,
  /// moving only the dragged one. Null for a degenerate result (zero
  /// centreline length or zero radius) or if [draggedPointId] genuinely
  /// isn't part of [slot].
  Map<String, (double, double)>? _closedFormSlotGeometry(
    SketchSlotView slot,
    String draggedPointId,
    double targetX,
    double targetY,
  ) {
    final c1Point = points[slot.center1PointId];
    final c2Point = points[slot.center2PointId];
    final aPoint = points[slot.aPointId];
    if (c1Point == null || c2Point == null || aPoint == null) return null;

    (double, double) c1 = (c1Point.x, c1Point.y);
    (double, double) c2 = (c2Point.x, c2Point.y);
    double radius;
    if (draggedPointId == slot.center1PointId) {
      c1 = (targetX, targetY);
      radius = math.sqrt(math.pow(aPoint.x - c1Point.x, 2) + math.pow(aPoint.y - c1Point.y, 2));
    } else if (draggedPointId == slot.center2PointId) {
      c2 = (targetX, targetY);
      radius = math.sqrt(math.pow(aPoint.x - c1Point.x, 2) + math.pow(aPoint.y - c1Point.y, 2));
    } else if (draggedPointId == slot.aPointId ||
        draggedPointId == slot.bPointId ||
        draggedPointId == slot.cPointId ||
        draggedPointId == slot.dPointId) {
      final distance = _perpendicularDistanceToLine(targetX, targetY, c1.$1, c1.$2, c2.$1, c2.$2);
      if (distance == null) return null;
      radius = distance;
    } else {
      return null;
    }
    if (radius < 1e-9) return null;

    final corners = _slotCorners(c1.$1, c1.$2, c2.$1, c2.$2, radius);
    if (corners == null) return null;
    return {
      slot.center1PointId: c1,
      slot.center2PointId: c2,
      slot.aPointId: corners.a,
      slot.bPointId: corners.b,
      slot.cPointId: corners.c,
      slot.dPointId: corners.d,
    };
  }

  /// The still-intact Circle [pointId] belongs to (as centre, radius
  /// Point, or one of its 4 cardinal Points), or null - same "every Point/
  /// Line/Arc it was built from still present, live-checked" contract as
  /// [_intactPolygonForVertex]/[_intactSlotForPoint].
  SketchCircleView? _intactCircleForPoint(String pointId) {
    for (final circle in circles.values) {
      final isMember = pointId == circle.centerPointId ||
          pointId == circle.radiusPointId ||
          circle.cardinalPointIds.contains(pointId);
      if (!isMember) continue;
      final intact = points.containsKey(circle.centerPointId) &&
          points.containsKey(circle.radiusPointId) &&
          circle.cardinalPointIds.every(points.containsKey);
      return intact ? circle : null;
    }
    return null;
  }

  /// [_closedFormPolygonVertices]/[_closedFormSlotGeometry]'s counterpart
  /// for Circle - on-device feedback ("when dragging a circle it jumps
  /// around... struggling with the solve"): root-caused directly - a
  /// freshly-drawn Circle's own radius `DistanceConstraint` is `provisional`
  /// (skipped by the solver) until the user confirms one, so dragging its
  /// centre through the general path left the radius a genuinely free
  /// variable with nothing pinning it, and a real reproduction against the
  /// solver showed it can collapse toward zero in a single drag step - not
  /// just a rough/jumpy feel, an actual correctness bug.
  ///
  /// Closed-form instead: dragging the centre translates every Point by the
  /// same delta, radius untouched. Dragging any other Point derives a new
  /// radius (the 4 cardinal Points are structurally locked to their own
  /// global axis - see the backend's `Circle`/`_add_cardinal_points`
  /// docstrings - so a drag target is projected onto that axis first,
  /// rather than trusting a slightly-off-axis raw touch position) and
  /// recomputes every cardinal Point directly from the fixed N/E/S/W
  /// angles at that radius; [radiusPointId] - when it's a genuinely
  /// separate, arbitrary-angle Point rather than doubling as north (the
  /// centre-point circle tool's own mode) - keeps whatever angle from
  /// centre it already had, just rescaled.
  Map<String, (double, double)>? _closedFormCircleGeometry(
    SketchCircleView circle,
    String draggedPointId,
    double targetX,
    double targetY,
  ) {
    final centerPoint = points[circle.centerPointId];
    if (centerPoint == null) return null;

    if (draggedPointId == circle.centerPointId) {
      final dx = targetX - centerPoint.x;
      final dy = targetY - centerPoint.y;
      final result = <String, (double, double)>{circle.centerPointId: (targetX, targetY)};
      final radiusPoint = points[circle.radiusPointId];
      if (radiusPoint != null) result[circle.radiusPointId] = (radiusPoint.x + dx, radiusPoint.y + dy);
      for (final id in circle.cardinalPointIds) {
        final p = points[id];
        if (p != null) result[id] = (p.x + dx, p.y + dy);
      }
      return result;
    }

    final cx = centerPoint.x;
    final cy = centerPoint.y;
    // [north, east, south, west] - matches Circle.cardinal_point_ids' own
    // fixed order and angles (_CARDINAL_ANGLES) exactly.
    const cardinalAngles = [math.pi / 2, 0.0, 3 * math.pi / 2, math.pi];

    double newRadius;
    final cardinalIndex = circle.cardinalPointIds.indexOf(draggedPointId);
    if (cardinalIndex != -1) {
      // Cardinal Points are structurally locked to their own axis (north/
      // south vertical, east/west horizontal) - project the raw drag
      // target onto it rather than trusting a slightly-off-axis touch.
      final isVertical = cardinalIndex == 0 || cardinalIndex == 2; // north/south
      newRadius = (isVertical ? (targetY - cy) : (targetX - cx)).abs();
    } else if (draggedPointId == circle.radiusPointId) {
      newRadius = math.sqrt(math.pow(targetX - cx, 2) + math.pow(targetY - cy, 2));
    } else {
      return null;
    }
    if (newRadius < 1e-9) return null;

    final result = <String, (double, double)>{};
    for (var i = 0; i < circle.cardinalPointIds.length; i++) {
      final id = circle.cardinalPointIds[i];
      final angle = cardinalAngles[i];
      result[id] = (cx + newRadius * math.cos(angle), cy + newRadius * math.sin(angle));
    }
    if (!circle.cardinalPointIds.contains(circle.radiusPointId)) {
      if (draggedPointId == circle.radiusPointId) {
        result[circle.radiusPointId] = (targetX, targetY);
      } else {
        final radiusPoint = points[circle.radiusPointId];
        if (radiusPoint == null) return null;
        final oldDx = radiusPoint.x - cx;
        final oldDy = radiusPoint.y - cy;
        final oldDist = math.sqrt(oldDx * oldDx + oldDy * oldDy);
        result[circle.radiusPointId] = oldDist < 1e-9
            ? (cx + newRadius, cy)
            : (cx + newRadius * oldDx / oldDist, cy + newRadius * oldDy / oldDist);
      }
    }
    return result;
  }

  /// Bug fix (on-device feedback: "a circle size can be changed by dragging
  /// when it has a dimension that should be driving it - when dropped, the
  /// dimension changes instead of the circle returning to the dimension
  /// driven size"): [_closedFormCircleGeometry] above resizes unconditionally
  /// whenever the Circle is still "intact", with no regard for whether its
  /// own radius/diameter `DistanceConstraint` has already been *confirmed*
  /// (a real, user-set driving dimension) rather than merely `provisional`
  /// (the just-drawn, not-yet-dimensioned case that closed-form dragging was
  /// actually built for - see that method's own doc comment). A confirmed
  /// dimension must stay authoritative until the user edits its value
  /// directly (the ghost/inline-text-box flow), not get silently overwritten
  /// by wherever the shape was last dragged to.
  ///
  /// [resize] is the pre-existing, still-correct behaviour: no confirmed
  /// dimension exists yet, so there is nothing to protect and free-form
  /// dragging is exactly the intended "feel out the size" gesture. Also used
  /// for a centre-Point drag regardless of confirmation state, since that
  /// never resizes anything in the first place (it's already a pure
  /// translate - see [_closedFormCircleGeometry]'s own centre branch).
  ///
  /// [translate] is the fix: dragging any *other* Point (radius Point or a
  /// cardinal) while a real dimension is confirmed moves the *whole* Circle
  /// rigidly instead - the confirmed radius is respected exactly, and
  /// [_settleClosedFormShapeDrag] skips its own dimension-value-update step
  /// for this case (see [circleDragTranslatesOnly]).
  ///
  /// [blocked] is the one case with nowhere left to go at all: the Circle's
  /// own centre is itself fully pinned (see [isPointPinned]), so
  /// neither resizing (forbidden - the dimension is driving) nor
  /// translating (forbidden - the centre can't move either) is possible.
  /// [beginPointDrag] refuses the grab outright for this case, the same
  /// "there's nowhere for this drag to go" precedent it already applies to
  /// an ordinary (non-closed-form) fully-pinned Point.
  CircleDragMode _circleDragMode(SketchCircleView circle, String draggedPointId) {
    // Bug fix (on-device feedback: "if a[n] arc/circle is grounded by
    // constraints or dimensions and a drag is attempted, the [entity] can
    // be dragged and dropped[,] it then returns on the solve. If it's
    // grounded, the drag should be blocked."): a center-drag never
    // consulted [isPointPinned] at all, so a fully-grounded centre
    // could still be grabbed and dragged (only to snap back once the
    // solver re-ran) - blocked outright now, same "nowhere for this drag
    // to go" precedent every other fully-pinned-Point case here already
    // uses.
    if (draggedPointId == circle.centerPointId) {
      return isPointPinned(circle.centerPointId) ? CircleDragMode.blocked : CircleDragMode.resize;
    }
    final radiusConstraint = _circleRadiusConstraint(circle);
    if (radiusConstraint == null || radiusConstraint.provisional) return CircleDragMode.resize;
    return isPointPinned(circle.centerPointId) ? CircleDragMode.blocked : CircleDragMode.translate;
  }

  /// [_closedFormCircleGeometry]'s own drag-target-position computation,
  /// wrapped with [_circleDragMode]'s dispatch - the single call site both
  /// [updatePointDrag] (live preview) and [_settleClosedFormShapeDrag] (drop/
  /// undo) use, so the two can never disagree about which of resize/
  /// translate/blocked a given drag is. [translate] is implemented by
  /// reusing [_closedFormCircleGeometry]'s own centre-drag branch outright -
  /// computing the delta from [draggedPointId]'s own current position to the
  /// [targetX]/[targetY] it's being dragged toward, then asking for the
  /// geometry as if the centre itself had moved by that same delta, which is
  /// exactly a rigid translate of the whole Circle.
  Map<String, (double, double)>? _closedFormCircleDragPositions(
    SketchCircleView circle,
    String draggedPointId,
    double targetX,
    double targetY,
  ) {
    switch (_circleDragMode(circle, draggedPointId)) {
      case CircleDragMode.blocked:
        return null;
      case CircleDragMode.resize:
        return _closedFormCircleGeometry(circle, draggedPointId, targetX, targetY);
      case CircleDragMode.translate:
        final dragged = points[draggedPointId];
        final center = points[circle.centerPointId];
        if (dragged == null || center == null) return null;
        final dx = targetX - dragged.x;
        final dy = targetY - dragged.y;
        return _closedFormCircleGeometry(circle, circle.centerPointId, center.x + dx, center.y + dy);
    }
  }

  /// The still-intact Arc [pointId] belongs to (as centre, start, or end
  /// Point), or null - same "every Point it was built from still present,
  /// live-checked" contract as [_intactPolygonForVertex]/[_intactCircleForPoint].
  /// An Arc that's part of an intact Slot is always caught by
  /// [_intactSlotForPoint] first at every call site below (checked ahead of
  /// this one, same ordering as [_intactCircleForPoint]), so this only ever
  /// fires for a standalone Arc.
  SketchArcView? _intactArcForPoint(String pointId) {
    for (final arc in arcs.values) {
      final isMember = pointId == arc.centerPointId || pointId == arc.startPointId || pointId == arc.endPointId;
      if (!isMember) continue;
      final intact = points.containsKey(arc.centerPointId) &&
          points.containsKey(arc.startPointId) &&
          points.containsKey(arc.endPointId);
      return intact ? arc : null;
    }
    return null;
  }

  /// [_closedFormCircleGeometry]'s counterpart for Arc - same on-device bug
  /// ("jumps around... struggling with the solve"), same root cause (the
  /// backend's `Arc.radius_constraint_id` starts `provisional`, same as
  /// Circle's - see that class's own docstring), same fix.
  ///
  /// Unlike Circle's cardinal Points, an Arc's start/end angles are each an
  /// independent, user-chosen degree of freedom (the sweep), not a fixed
  /// global-axis position - so dragging the centre translates both by the
  /// same delta (radius and both angles untouched), while dragging either
  /// start or end derives a new radius from the drag target directly and
  /// rescales *only* the other endpoint's distance from centre, preserving
  /// that other endpoint's own current angle exactly rather than recomputing
  /// it via any formula - mirroring exactly how [_closedFormCircleGeometry]
  /// already treats a Circle's own non-cardinal `radiusPointId`.
  Map<String, (double, double)>? _closedFormArcGeometry(
    SketchArcView arc,
    String draggedPointId,
    double targetX,
    double targetY,
  ) {
    final centerPoint = points[arc.centerPointId];
    final startPoint = points[arc.startPointId];
    final endPoint = points[arc.endPointId];
    if (centerPoint == null || startPoint == null || endPoint == null) return null;

    if (draggedPointId == arc.centerPointId) {
      final dx = targetX - centerPoint.x;
      final dy = targetY - centerPoint.y;
      return {
        arc.centerPointId: (targetX, targetY),
        arc.startPointId: (startPoint.x + dx, startPoint.y + dy),
        arc.endPointId: (endPoint.x + dx, endPoint.y + dy),
      };
    }

    final cx = centerPoint.x;
    final cy = centerPoint.y;
    final newRadius = math.sqrt(math.pow(targetX - cx, 2) + math.pow(targetY - cy, 2));
    if (newRadius < 1e-9) return null;

    final String otherId;
    final SketchPointView otherPoint;
    if (draggedPointId == arc.startPointId) {
      otherId = arc.endPointId;
      otherPoint = endPoint;
    } else if (draggedPointId == arc.endPointId) {
      otherId = arc.startPointId;
      otherPoint = startPoint;
    } else {
      return null;
    }

    final oldDx = otherPoint.x - cx;
    final oldDy = otherPoint.y - cy;
    final oldDist = math.sqrt(oldDx * oldDx + oldDy * oldDy);
    final (otherX, otherY) = oldDist < 1e-9
        ? (cx + newRadius, cy)
        : (cx + newRadius * oldDx / oldDist, cy + newRadius * oldDy / oldDist);

    return {
      draggedPointId: (targetX, targetY),
      otherId: (otherX, otherY),
    };
  }

  /// [_circleDragMode]'s counterpart for Arc. Centre-drag is unconditionally
  /// [ArcDragMode.translate] (never [resize]) - unlike Circle's own centre-
  /// drag branch, [_closedFormArcGeometry]'s centre case always rigidly
  /// translates all 3 Points together (radius and both angles preserved, see
  /// its own doc comment), so there is nothing a driving radius dimension
  /// could ever need to protect against there. Dragging start/end is
  /// [resize] only while nothing protects the radius (no confirmed
  /// dimension); once one is confirmed, dragging either endpoint must
  /// instead translate the whole Arc rigidly (respecting the driving
  /// radius) - or refuse outright ([blocked]) if the centre itself has
  /// nowhere to move either, exactly mirroring [_circleDragMode]'s own
  /// blocked case.
  ArcDragMode _arcDragMode(SketchArcView arc, String draggedPointId) {
    // Bug fix (on-device feedback: "if a[n] arc is grounded by constraints
    // or dimensions and a drag is attempted, the arc can be dragged and
    // dropped[,] it then returns on the solve. If it's grounded, the drag
    // should be blocked."): two gaps here previously let a grounded Arc
    // start a drag anyway (only to snap back once the solver re-ran) -
    // (1) a centre-drag never consulted [isPointPinned] at all, and
    // (2) a start/end-drag only ever returned [blocked] when a confirmed,
    // non-provisional radius dimension existed, falling through to
    // [resize] regardless of [isPointPinned] whenever the Arc was
    // grounded some other way (e.g. Coincident/PointOnLine constraints on
    // start/end, no radius dimension confirmed yet). Both now check
    // [isPointPinned] directly, mirroring [beginLineDrag]'s own
    // unconditional endpoint check.
    if (draggedPointId == arc.centerPointId) {
      return isPointPinned(arc.centerPointId) ? ArcDragMode.blocked : ArcDragMode.translate;
    }
    // The per-Point test, never a whole-sketch one: an Arc centred exactly on the origin with a free (undimensioned)
    // start/end has a pinned centre (not draggable: the first branch) but a start/end that can still move (a legitimate
    // resize). The backend's free set says exactly that, point by point.
    if (isPointPinned(draggedPointId)) return ArcDragMode.blocked;
    final radiusConstraint = _arcRadiusConstraint(arc);
    if (radiusConstraint == null || radiusConstraint.provisional) return ArcDragMode.resize;
    return isPointPinned(arc.centerPointId) ? ArcDragMode.blocked : ArcDragMode.translate;
  }

  /// [_closedFormArcGeometry]'s own drag-target-position computation,
  /// wrapped with [_arcDragMode]'s dispatch - mirrors
  /// [_closedFormCircleDragPositions] exactly, the single call site both
  /// [updatePointDrag] (live preview) and [_settleClosedFormShapeDrag]
  /// (drop/undo) use, so the two can never disagree about which of resize/
  /// translate/blocked a given drag is. [translate] on a start/end drag is
  /// implemented the same way Circle's own rim-drag translate is: computing
  /// the delta from [draggedPointId]'s own current position to
  /// [targetX]/[targetY], then asking for the geometry as if the centre
  /// itself had moved by that same delta - a rigid translate of the whole
  /// Arc, radius and both angles unchanged.
  Map<String, (double, double)>? _closedFormArcDragPositions(
    SketchArcView arc,
    String draggedPointId,
    double targetX,
    double targetY,
  ) {
    switch (_arcDragMode(arc, draggedPointId)) {
      case ArcDragMode.blocked:
        return null;
      case ArcDragMode.resize:
        return _closedFormArcGeometry(arc, draggedPointId, targetX, targetY);
      case ArcDragMode.translate:
        if (draggedPointId == arc.centerPointId) {
          return _closedFormArcGeometry(arc, draggedPointId, targetX, targetY);
        }
        final dragged = points[draggedPointId];
        final center = points[arc.centerPointId];
        if (dragged == null || center == null) return null;
        final dx = targetX - dragged.x;
        final dy = targetY - dragged.y;
        return _closedFormArcGeometry(arc, arc.centerPointId, center.x + dx, center.y + dy);
    }
  }

  /// The still-intact Ellipse [pointId] belongs to (as centre, or one of the
  /// 4 major/minor axis tip Points), or null - same "every Point/Line it was
  /// built from still present, live-checked" contract as
  /// [_intactCircleForPoint]/[_intactArcForPoint].
  SketchEllipseView? _intactEllipseForPoint(String pointId) {
    for (final ellipse in ellipses.values) {
      final isMember = pointId == ellipse.centerPointId ||
          pointId == ellipse.majorPointId ||
          pointId == ellipse.majorPointNegId ||
          pointId == ellipse.minorPointId ||
          pointId == ellipse.minorPointNegId;
      if (!isMember) continue;
      final intact = points.containsKey(ellipse.centerPointId) &&
          points.containsKey(ellipse.majorPointId) &&
          points.containsKey(ellipse.majorPointNegId) &&
          points.containsKey(ellipse.minorPointId) &&
          points.containsKey(ellipse.minorPointNegId) &&
          lines.containsKey(ellipse.majorAxisLineId) &&
          lines.containsKey(ellipse.minorAxisLineId);
      return intact ? ellipse : null;
    }
    return null;
  }

  /// [_closedFormCircleGeometry]/[_closedFormArcGeometry]'s counterpart for
  /// Ellipse - same on-device bug/fix (both of an Ellipse's own radius
  /// `DistanceConstraint`s start `provisional`, see the backend `Ellipse`
  /// docstring), same fix.
  ///
  /// Unlike Circle, an Ellipse's minor axis isn't locked to a fixed global
  /// angle - it's locked *perpendicular to the major axis* (a real,
  /// permanent `PerpendicularConstraint` between the two axis Lines, not
  /// provisional), which itself rotates freely with the major axis. So:
  /// dragging the centre translates every Point by the same delta (both
  /// radii and the rotation untouched); dragging a major-axis tip (positive
  /// or negative - either redefines the same axis, reflected through
  /// centre) sets a new major radius *and* rotation directly from the drag
  /// target, carrying the current minor radius along at its old magnitude,
  /// rotated to match; dragging a minor-axis tip can only move *along* that
  /// perpendicular axis (its direction is not a free DOF, only its
  /// magnitude is - mirroring exactly how [_closedFormCircleGeometry]
  /// projects a cardinal Point's drag onto its own fixed axis), so the drag
  /// target is projected onto the current perpendicular direction first.
  /// Every non-dragged tip's own negative counterpart is always the plain
  /// reflection of its positive tip through centre (the real
  /// `AtMidpointConstraint` this mirrors).
  Map<String, (double, double)>? _closedFormEllipseGeometry(
    SketchEllipseView ellipse,
    String draggedPointId,
    double targetX,
    double targetY,
  ) {
    final centerPoint = points[ellipse.centerPointId];
    final majorPoint = points[ellipse.majorPointId];
    final minorPoint = points[ellipse.minorPointId];
    if (centerPoint == null || majorPoint == null || minorPoint == null) return null;

    if (draggedPointId == ellipse.centerPointId) {
      final dx = targetX - centerPoint.x;
      final dy = targetY - centerPoint.y;
      final result = <String, (double, double)>{ellipse.centerPointId: (targetX, targetY)};
      for (final id in [ellipse.majorPointId, ellipse.majorPointNegId, ellipse.minorPointId, ellipse.minorPointNegId]) {
        final p = points[id];
        if (p != null) result[id] = (p.x + dx, p.y + dy);
      }
      return result;
    }

    final cx = centerPoint.x;
    final cy = centerPoint.y;
    double majorAngle;
    double majorRadius;
    double minorRadius;

    if (draggedPointId == ellipse.majorPointId || draggedPointId == ellipse.majorPointNegId) {
      // Either major tip redefines the whole axis - a drag on the negative
      // tip points the *positive* direction the opposite way from the
      // target.
      final sign = draggedPointId == ellipse.majorPointNegId ? -1.0 : 1.0;
      final dx = sign * (targetX - cx);
      final dy = sign * (targetY - cy);
      majorRadius = math.sqrt(dx * dx + dy * dy);
      if (majorRadius < 1e-9) return null;
      majorAngle = math.atan2(dy, dx);
      // A confirmed major radius drives: the drag only turns the axis.
      majorRadius = _drivingDistance(_ellipseMajorRadiusConstraint(ellipse)) ?? majorRadius;
      final minorDx = minorPoint.x - cx;
      final minorDy = minorPoint.y - cy;
      minorRadius = math.sqrt(minorDx * minorDx + minorDy * minorDy);
    } else if (draggedPointId == ellipse.minorPointId || draggedPointId == ellipse.minorPointNegId) {
      final majorDx = majorPoint.x - cx;
      final majorDy = majorPoint.y - cy;
      majorRadius = math.sqrt(majorDx * majorDx + majorDy * majorDy);
      if (majorRadius < 1e-9) return null;
      majorAngle = math.atan2(majorDy, majorDx);
      final perpAngle = majorAngle + math.pi / 2;
      final perpDirX = math.cos(perpAngle);
      final perpDirY = math.sin(perpAngle);
      final sign = draggedPointId == ellipse.minorPointNegId ? -1.0 : 1.0;
      final dx = sign * (targetX - cx);
      final dy = sign * (targetY - cy);
      minorRadius = (dx * perpDirX + dy * perpDirY).abs();
    } else {
      return null;
    }
    if (minorRadius < 1e-9) return null;

    final minorAngle = majorAngle + math.pi / 2;
    return {
      ellipse.majorPointId: (cx + majorRadius * math.cos(majorAngle), cy + majorRadius * math.sin(majorAngle)),
      ellipse.majorPointNegId: (cx - majorRadius * math.cos(majorAngle), cy - majorRadius * math.sin(majorAngle)),
      ellipse.minorPointId: (cx + minorRadius * math.cos(minorAngle), cy + minorRadius * math.sin(minorAngle)),
      ellipse.minorPointNegId: (cx - minorRadius * math.cos(minorAngle), cy - minorRadius * math.sin(minorAngle)),
    };
  }

  /// The still-intact EllipseArc [pointId] belongs to (as centre, major,
  /// minor, start, or end Point), or null - same "every Point/Line it was
  /// built from still present, live-checked" contract as
  /// [_intactCircleForPoint]/[_intactArcForPoint]/[_intactEllipseForPoint].
  /// No negative-tip Points to check here, unlike Ellipse - see the
  /// backend `EllipseArc` docstring for why: its own natural drag handles
  /// are start/end, so that machinery is pure unused overhead for a
  /// partial ellipse.
  SketchEllipseArcView? _intactEllipseArcForPoint(String pointId) {
    for (final arc in ellipseArcs.values) {
      final isMember = pointId == arc.centerPointId ||
          pointId == arc.majorPointId ||
          pointId == arc.minorPointId ||
          pointId == arc.startPointId ||
          pointId == arc.endPointId;
      if (!isMember) continue;
      final intact = points.containsKey(arc.centerPointId) &&
          points.containsKey(arc.majorPointId) &&
          points.containsKey(arc.minorPointId) &&
          points.containsKey(arc.startPointId) &&
          points.containsKey(arc.endPointId) &&
          lines.containsKey(arc.majorAxisLineId) &&
          lines.containsKey(arc.minorAxisLineId);
      return intact ? arc : null;
    }
    return null;
  }

  /// The ellipse-curve point at parametric angle [angle] (backend's
  /// `EllipseArc.local_angle` convention - 0 at the major axis, increasing
  /// counter-clockwise in the ellipse's own rotated frame, matching
  /// [_ellipseParametricAngle]) - that method's own inverse. Used by
  /// [_closedFormEllipseArcGeometry] to re-anchor a curve Point back onto
  /// the (possibly just-resized/rotated) ellipse at its own unchanged
  /// angle.
  (double, double) _ellipsePointAtParametricAngle(
    double centerX,
    double centerY,
    double majorX,
    double majorY,
    double minorRadius,
    double angle,
  ) {
    final majorRadius = math.sqrt(math.pow(majorX - centerX, 2) + math.pow(majorY - centerY, 2));
    final rotation = math.atan2(majorY - centerY, majorX - centerX);
    final u = majorRadius * math.cos(angle);
    final v = minorRadius * math.sin(angle);
    final cosR = math.cos(rotation), sinR = math.sin(rotation);
    return (centerX + u * cosR - v * sinR, centerY + u * sinR + v * cosR);
  }

  /// [_closedFormEllipseGeometry]'s counterpart for EllipseArc - same
  /// "provisional DistanceConstraint means the general solver won't
  /// protect against collapse" root cause, same closed-form fix,
  /// generalized to also carry the curve-tracking start/end Points along
  /// (Ellipse itself has none).
  ///
  /// Dragging centre translates every Point (major/minor/start/end) by the
  /// same delta - rotation and both radii untouched, exactly like
  /// Ellipse's own centre branch. Dragging major or minor sets a new
  /// radius/rotation (major) or magnitude-along-the-fixed-perpendicular
  /// (minor) directly from the drag target, mirroring
  /// [_closedFormEllipseGeometry]'s own two branches - except each is
  /// clamped against the *other* axis's current radius rather than
  /// letting them swap: unlike a plain Ellipse (see that method's own doc
  /// comment), an EllipseArc's rotation also fixes where its own
  /// parametric angle-zero sits, which start/end's own meaning depends
  /// on, so relabeling which axis is "major" mid-drag isn't safe here -
  /// this mirrors the same clamp the backend's own
  /// `update_constraint_value` applies at confirm (see
  /// `_clamp_ellipse_arc_axis_value` in `router.py`), just applied live
  /// too so the drag preview never shows something the confirm would
  /// silently correct out from under it. Either way, start/end are then
  /// re-projected onto the (possibly now differently-shaped/rotated)
  /// curve at their own unchanged parametric angle - computed from the
  /// *old* shape before this drag's target is applied - so the sweep the
  /// user already chose survives a major/minor edit exactly, the
  /// elliptical analogue of how a Circle's own radius change leaves an
  /// Arc's start/end angles untouched. Dragging start or end directly is
  /// simpler still: the shape doesn't change at all, only that one
  /// Point's own angle does, re-projected straight from the drag target.
  Map<String, (double, double)>? _closedFormEllipseArcGeometry(
    SketchEllipseArcView ellipseArc,
    String draggedPointId,
    double targetX,
    double targetY,
  ) {
    final centerPoint = points[ellipseArc.centerPointId];
    final majorPoint = points[ellipseArc.majorPointId];
    final minorPoint = points[ellipseArc.minorPointId];
    final startPoint = points[ellipseArc.startPointId];
    final endPoint = points[ellipseArc.endPointId];
    if (centerPoint == null || majorPoint == null || minorPoint == null || startPoint == null || endPoint == null) {
      return null;
    }
    final cx = centerPoint.x;
    final cy = centerPoint.y;

    if (draggedPointId == ellipseArc.centerPointId) {
      final dx = targetX - cx;
      final dy = targetY - cy;
      return {
        ellipseArc.centerPointId: (targetX, targetY),
        ellipseArc.majorPointId: (majorPoint.x + dx, majorPoint.y + dy),
        ellipseArc.minorPointId: (minorPoint.x + dx, minorPoint.y + dy),
        ellipseArc.startPointId: (startPoint.x + dx, startPoint.y + dy),
        ellipseArc.endPointId: (endPoint.x + dx, endPoint.y + dy),
      };
    }

    final oldMajorRadius = math.sqrt(math.pow(majorPoint.x - cx, 2) + math.pow(majorPoint.y - cy, 2));
    final oldMinorRadius = math.sqrt(math.pow(minorPoint.x - cx, 2) + math.pow(minorPoint.y - cy, 2));

    if (draggedPointId == ellipseArc.startPointId || draggedPointId == ellipseArc.endPointId) {
      if (oldMinorRadius < 1e-9) return null;
      final t = _ellipseParametricAngle(cx, cy, majorPoint.x, majorPoint.y, oldMinorRadius, targetX, targetY);
      return {draggedPointId: _ellipsePointAtParametricAngle(cx, cy, majorPoint.x, majorPoint.y, oldMinorRadius, t)};
    }

    double? startAngle;
    double? endAngle;
    if (oldMinorRadius >= 1e-9) {
      startAngle =
          _ellipseParametricAngle(cx, cy, majorPoint.x, majorPoint.y, oldMinorRadius, startPoint.x, startPoint.y);
      endAngle = _ellipseParametricAngle(cx, cy, majorPoint.x, majorPoint.y, oldMinorRadius, endPoint.x, endPoint.y);
    }

    final double newMajorAngle;
    final double newMajorRadius;
    final double newMinorRadius;
    if (draggedPointId == ellipseArc.majorPointId) {
      final dx = targetX - cx;
      final dy = targetY - cy;
      final rawMajorRadius = math.sqrt(dx * dx + dy * dy);
      if (rawMajorRadius < 1e-9) return null;
      newMajorAngle = math.atan2(dy, dx);
      // Clamped, not swapped - see this method's own doc comment.
      // A confirmed major radius drives: the drag only turns the axis.
      newMajorRadius = _drivingDistance(_ellipseArcMajorRadiusConstraint(ellipseArc)) ??
          math.max(rawMajorRadius, oldMinorRadius);
      newMinorRadius = oldMinorRadius;
    } else if (draggedPointId == ellipseArc.minorPointId) {
      if (oldMajorRadius < 1e-9) return null;
      newMajorAngle = math.atan2(majorPoint.y - cy, majorPoint.x - cx);
      final perpAngle = newMajorAngle + math.pi / 2;
      final dx = targetX - cx;
      final dy = targetY - cy;
      final rawMinorRadius = (dx * math.cos(perpAngle) + dy * math.sin(perpAngle)).abs();
      newMajorRadius = oldMajorRadius;
      // Clamped, not swapped - see this method's own doc comment.
      newMinorRadius = math.min(rawMinorRadius, oldMajorRadius);
    } else {
      return null;
    }
    if (newMinorRadius < 1e-9) return null;

    final newMajorX = cx + newMajorRadius * math.cos(newMajorAngle);
    final newMajorY = cy + newMajorRadius * math.sin(newMajorAngle);
    final minorAngle = newMajorAngle + math.pi / 2;
    final result = <String, (double, double)>{
      ellipseArc.majorPointId: (newMajorX, newMajorY),
      ellipseArc.minorPointId: (
        cx + newMinorRadius * math.cos(minorAngle),
        cy + newMinorRadius * math.sin(minorAngle),
      ),
    };
    if (startAngle != null) {
      result[ellipseArc.startPointId] =
          _ellipsePointAtParametricAngle(cx, cy, newMajorX, newMajorY, newMinorRadius, startAngle);
    }
    if (endAngle != null) {
      result[ellipseArc.endPointId] =
          _ellipsePointAtParametricAngle(cx, cy, newMajorX, newMajorY, newMinorRadius, endAngle);
    }
    return result;
  }

  /// [_ellipseMajorRadiusConstraint]'s counterpart for EllipseArc - same
  /// "identified by its two endpoint Points" lookup.
  DistanceConstraintDto? _ellipseArcMajorRadiusConstraint(SketchEllipseArcView ellipseArc) {
    for (final constraint in constraints.values) {
      if (constraint is DistanceConstraintDto &&
          constraint.pointAId == ellipseArc.centerPointId &&
          constraint.pointBId == ellipseArc.majorPointId) {
        return constraint;
      }
    }
    return null;
  }

  /// [_ellipseArcMajorRadiusConstraint]'s counterpart for the minor axis.
  DistanceConstraintDto? _ellipseArcMinorRadiusConstraint(SketchEllipseArcView ellipseArc) {
    for (final constraint in constraints.values) {
      if (constraint is DistanceConstraintDto &&
          constraint.pointAId == ellipseArc.centerPointId &&
          constraint.pointBId == ellipseArc.minorPointId) {
        return constraint;
      }
    }
    return null;
  }

  /// The still-intact, axis-aligned Rectangle [pointId] is a corner or
  /// centre of, or null - same "every Point/Line it was built from still
  /// present, live-checked" contract as [_intactCircleForPoint]/
  /// [_intactEllipseForPoint]. Deliberately excludes a free/rotated
  /// Rectangle (the three-point tool's own `axisAligned: false` result,
  /// which has no centre Point at all): dragging its own Perpendicular-
  /// constrained corners has none of Circle/Arc/Ellipse's provisional-
  /// radius collapse risk, so the general solver path already handles it
  /// fine - only the axis-aligned H/V chain gets this closed-form
  /// treatment.
  SketchRectangleView? _intactRectangleForPoint(String pointId) {
    for (final rectangle in rectangles.values) {
      if (!rectangle.axisAligned) continue;
      final isMember = rectangle.cornerPointIds.contains(pointId) || pointId == rectangle.centerPointId;
      if (!isMember) continue;
      final centerId = rectangle.centerPointId;
      final diagonalLineId = rectangle.diagonalLineId;
      final intact = rectangle.cornerPointIds.every(points.containsKey) &&
          centerId != null &&
          points.containsKey(centerId) &&
          rectangle.lineIds.every(lines.containsKey) &&
          diagonalLineId != null &&
          lines.containsKey(diagonalLineId);
      return intact ? rectangle : null;
    }
    return null;
  }

  /// [_closedFormPolygonVertices]/[_closedFormCircleGeometry]'s
  /// counterpart for an axis-aligned Rectangle. Dragging the centre
  /// translates every corner by the same delta (width/height untouched).
  /// Dragging any corner keeps the *opposite* corner fixed as an anchor
  /// and recomputes the other two - each shares exactly one axis (X or Y)
  /// with the dragged corner and the other with the fixed anchor, exactly
  /// what the rectangle's own Horizontal/Vertical constraint chain
  /// enforces (see the backend's `Rectangle`/`add_rectangle` docstrings) -
  /// a formula, not something a constraint solve needs to find.
  Map<String, (double, double)>? _closedFormRectangleGeometry(
    SketchRectangleView rectangle,
    String draggedPointId,
    double targetX,
    double targetY,
  ) {
    final corners = rectangle.cornerPointIds;
    final centerId = rectangle.centerPointId;
    if (draggedPointId == centerId) {
      final center = points[centerId]!;
      final dx = targetX - center.x;
      final dy = targetY - center.y;
      final result = <String, (double, double)>{centerId!: (targetX, targetY)};
      for (final id in corners) {
        final p = points[id];
        if (p != null) result[id] = (p.x + dx, p.y + dy);
      }
      return result;
    }

    final index = corners.indexOf(draggedPointId);
    if (index == -1) return null;
    final oppositeIndex = (index + 2) % 4;
    final plusIndex = (index + 1) % 4;
    final minusIndex = (index + 3) % 4;
    final anchor = points[corners[oppositeIndex]];
    if (anchor == null) return null;

    // Each adjacent corner shares an axis with the dragged corner and the
    // other with the fixed opposite anchor - which axis goes which way
    // alternates with the corner's own position in the cycle (see
    // add_rectangle's fixed corner0->1->2->3->0 edge order).
    final (double, double) plusPos;
    final (double, double) minusPos;
    if (index.isEven) {
      plusPos = (anchor.x, targetY);
      minusPos = (targetX, anchor.y);
    } else {
      plusPos = (targetX, anchor.y);
      minusPos = (anchor.x, targetY);
    }

    final result = <String, (double, double)>{
      corners[index]: (targetX, targetY),
      corners[plusIndex]: plusPos,
      corners[minusIndex]: minusPos,
    };
    if (centerId != null) {
      result[centerId] = ((targetX + anchor.x) / 2, (targetY + anchor.y) / 2);
    }
    return result;
  }

  /// Shared apply/sync for [_closedFormPolygonVertices]/
  /// [_closedFormSlotGeometry]'s output - used identically by a live drag
  /// frame (mid-drag: local only, no network - see [updatePointDrag]) and
  /// by [endPointDrag]'s own drop-time settle (network sync + re-solve).
  /// [sync] gates the network half so the hot per-frame path stays purely
  /// local/synchronous.
  Future<void> _applyClosedFormPositions(Map<String, (double, double)> positions, {required bool sync}) async {
    // On-device feedback ("cannot move the sketch origin point" appearing
    // after dragging some *other*, unrelated entity): a shape's own
    // defining Points are often snapped onto the sketch origin (drawing a
    // Rectangle/Circle/etc. starting exactly at (0, 0) is the common case,
    // not an edge case) - none of the [_closedFormXGeometry] formulas know
    // that one of their own inputs happens to be the one Point in the
    // Sketch that can never move (see the backend's own `update_point`,
    // which 400s on it unconditionally), so a drag of a *different* Point
    // on the same shape could still compute a "moved" position for the
    // origin and try to PATCH it. Dropping it here - the single choke
    // point every closed-form shape's output already funnels through -
    // guards every shape at once rather than teaching each formula
    // individually. The rest of the shape still updates to the dragged
    // Point's target as if the origin had moved with it (a real, if minor,
    // live-drag inconsistency), but [endPointDrag]'s own drop-time
    // `_solveAndTrackDof()` re-solves through the general path right after,
    // which already keeps a grounded Point fixed correctly (see the
    // Slot-starting-at-origin fix earlier this session) - so the shape
    // self-corrects the instant the drag ends, and the origin is never
    // asked to move at all.
    final originIds = originGeometryPointIds;
    for (final entry in positions.entries) {
      if (originIds.contains(entry.key)) continue;
      final (x, y) = entry.value;
      points[entry.key] = SketchPointView(id: entry.key, x: x, y: y);
    }
    notifyListeners();
    if (!sync) return;
    // Sketcher restructure follow-up ("the backend never sees the drag,
    // only the drop"): mid-drag closed-form frames never PATCH the server
    // (by design - see [updatePointDrag]'s own doc comment), so without
    // this, [endPointDrag]'s final solve would hand the backend a single
    // blind jump from "everything at rest" straight to the dropped
    // position - exactly the discontinuity a solver has no protection
    // against. Syncing every point here first makes that final solve a
    // small settle instead.
    for (final entry in positions.entries) {
      if (originIds.contains(entry.key)) continue;
      final (x, y) = entry.value;
      await _api.updatePoint(_sketchId!, entry.key, x, y);
    }
  }

  /// [endPointDrag]'s drop-time settle for an intact closed-form-shape drag
  /// - exactly one of [polygon]/[slot]/[circle] is non-null. Recomputes the
  /// whole shape closed-form at `(targetX, targetY)` and syncs it to the
  /// backend (via [_applyClosedFormPositions]), then - only if this shape's
  /// one real radius dimension is already confirmed (Task #94: a drag
  /// against an existing dimension edits that dimension, not just the raw
  /// geometry) - updates that Constraint's own value too, so its displayed
  /// number and undo semantics stay consistent with the geometry. Reused
  /// identically for both the actual drop (`target` = where the user let
  /// go) and undo (`target` = where the drag started) - undo is simply
  /// "drag back to the original position" through the same closed-form
  /// path, never the general solver, so it can't reintroduce a wrong root
  /// either.
  Future<void> _settleClosedFormShapeDrag(
    SketchPolygonView? polygon,
    SketchSlotView? slot,
    SketchCircleView? circle,
    SketchArcView? arc,
    SketchEllipseView? ellipse,
    SketchEllipseArcView? ellipseArc,
    SketchRectangleView? rectangle,
    String draggedPointId,
    double targetX,
    double targetY,
  ) async {
    if (rectangle != null) {
      // Unlike every other closed-form shape here, a Rectangle has no
      // auto-created, independently-editable dimension of its own (see
      // the backend `Rectangle`/`add_rectangle` docstrings - its H/V/
      // Perpendicular/AtMidpoint constraints are all structural, not user
      // dimensions) - so settling one is just applying/syncing the new
      // positions, no constraint-value update step needed afterward.
      final positions = _closedFormRectangleGeometry(rectangle, draggedPointId, targetX, targetY);
      if (positions == null) return;
      await _applyClosedFormPositions(positions, sync: true);
      return;
    }
    if (ellipse != null) {
      // Ellipse has two independent radius dimensions (major/minor), unlike
      // every other closed-form shape here's single one - settled
      // separately below rather than through the generic centerId/rimId
      // single-constraint path.
      final positions = _closedFormEllipseGeometry(ellipse, draggedPointId, targetX, targetY);
      if (positions == null) return;
      await _applyClosedFormPositions(positions, sync: true);

      final center = points[ellipse.centerPointId];
      if (center == null) return;
      final majorConstraint = _ellipseMajorRadiusConstraint(ellipse);
      if (majorConstraint != null && !majorConstraint.provisional) {
        final major = points[ellipse.majorPointId];
        if (major != null) {
          final newMajor = math.sqrt(math.pow(major.x - center.x, 2) + math.pow(major.y - center.y, 2));
          await _api.updateConstraintValue(_sketchId!, majorConstraint.id, newMajor);
        }
      }
      final minorConstraint = _ellipseMinorRadiusConstraint(ellipse);
      if (minorConstraint != null && !minorConstraint.provisional) {
        final minor = points[ellipse.minorPointId];
        if (minor != null) {
          final newMinor = math.sqrt(math.pow(minor.x - center.x, 2) + math.pow(minor.y - center.y, 2));
          await _api.updateConstraintValue(_sketchId!, minorConstraint.id, newMinor);
        }
      }
      return;
    }
    if (ellipseArc != null) {
      // Unlike Ellipse's own settle above, dragged values here are already
      // clamped (never swapped) by [_closedFormEllipseArcGeometry] itself -
      // this just reads the (already-valid) settled positions back and
      // pushes each confirmed dimension's own value to match, same pattern
      // as every other closed-form shape here.
      final positions = _closedFormEllipseArcGeometry(ellipseArc, draggedPointId, targetX, targetY);
      if (positions == null) return;
      await _applyClosedFormPositions(positions, sync: true);

      final center = points[ellipseArc.centerPointId];
      if (center == null) return;
      final majorConstraint = _ellipseArcMajorRadiusConstraint(ellipseArc);
      if (majorConstraint != null && !majorConstraint.provisional) {
        final major = points[ellipseArc.majorPointId];
        if (major != null) {
          final newMajor = math.sqrt(math.pow(major.x - center.x, 2) + math.pow(major.y - center.y, 2));
          await _api.updateConstraintValue(_sketchId!, majorConstraint.id, newMajor);
        }
      }
      final minorConstraint = _ellipseArcMinorRadiusConstraint(ellipseArc);
      if (minorConstraint != null && !minorConstraint.provisional) {
        final minor = points[ellipseArc.minorPointId];
        if (minor != null) {
          final newMinor = math.sqrt(math.pow(minor.x - center.x, 2) + math.pow(minor.y - center.y, 2));
          await _api.updateConstraintValue(_sketchId!, minorConstraint.id, newMinor);
        }
      }
      return;
    }

    final Map<String, (double, double)>? positions;
    final DistanceConstraintDto? radiusConstraint;
    final String centerId;
    final String rimId;
    // Bug fix (on-device feedback, see [_circleDragMode]'s own doc
    // comment): true whenever this drag is a pure translate (the confirmed
    // dimension respected by moving the whole shape instead of resizing
    // it) rather than a resize, so (unlike every other case below, which
    // always means "the dimension needs to catch up with wherever this
    // settled") the dimension-value update just below must be skipped
    // entirely: the radius never changed. Originally Circle-only
    // ([CircleDragMode.translate]); now also true for a Polygon centre
    // drag, which is a translate for exactly the same reason - see
    // [_closedFormPolygonVertices]'s own centre branch.
    var dragTranslatesOnly = false;
    if (polygon != null) {
      positions = _closedFormPolygonVertices(polygon, draggedPointId, targetX, targetY);
      radiusConstraint = _polygonRadiusConstraint(polygon);
      centerId = polygon.centerPointId;
      rimId = polygon.vertexPointIds[0];
      dragTranslatesOnly = draggedPointId == polygon.centerPointId ||
          _polygonDragMode(polygon, draggedPointId) == PolygonDragMode.rotateOnly;
    } else if (slot != null) {
      positions = _closedFormSlotGeometry(slot, draggedPointId, targetX, targetY);
      radiusConstraint = _slotRadiusConstraint(slot);
      centerId = slot.center1PointId;
      rimId = slot.aPointId;
    } else if (circle != null) {
      dragTranslatesOnly = _circleDragMode(circle, draggedPointId) == CircleDragMode.translate;
      positions = _closedFormCircleDragPositions(circle, draggedPointId, targetX, targetY);
      radiusConstraint = _circleRadiusConstraint(circle);
      centerId = circle.centerPointId;
      rimId = circle.radiusPointId;
    } else {
      dragTranslatesOnly = _arcDragMode(arc!, draggedPointId) == ArcDragMode.translate;
      positions = _closedFormArcDragPositions(arc, draggedPointId, targetX, targetY);
      radiusConstraint = _arcRadiusConstraint(arc);
      centerId = arc.centerPointId;
      rimId = arc.startPointId;
    }
    if (positions == null) return;
    await _applyClosedFormPositions(positions, sync: true);

    if (radiusConstraint == null || radiusConstraint.provisional || dragTranslatesOnly) return;
    // Read back from [points] (just written by [_applyClosedFormPositions]
    // above), not [positions] directly - a Polygon *vertex* drag's own
    // [_closedFormPolygonVertices] output never includes the centre (it
    // doesn't move) - a centre drag is handled entirely above, via
    // [dragTranslatesOnly] - so looking it up in [positions] would always
    // miss and silently skip this whole dimension-value update.
    final center = points[centerId];
    final rim = points[rimId];
    if (center == null || rim == null) return;
    final newRadius = math.sqrt(math.pow(rim.x - center.x, 2) + math.pow(rim.y - center.y, 2));
    await _api.updateConstraintValue(_sketchId!, radiusConstraint.id, newRadius);
  }

  /// Starts a live drag of [pointId] (new work package item 8) - false (and
  /// no-op) if busy, there's no sketch yet, or a label drag is already in
  /// progress (mutually exclusive with [beginLabelDrag] - Stage 15 item 2),
  /// since every other guard ([dragTargetPointIdAt]'s mode/dof checks)
  /// already ran by the time the canvas calls this.
  ///
  /// Only ever records where the drag started - [_dragOriginCursorX]/
  /// [_dragOriginCursorY] (the press point when the caller passes one, else
  /// the controller's own cursor; never this event's raw touch position) and [_dragOriginPointX]/[_dragOriginPointY] (the
  /// Point's position right now). It must never itself move the Point: a
  /// double-tap's second pointer-down typically lands a few pixels off the
  /// Point's actual (snapped) position (within the touch hit-radius, not
  /// pixel-exact), so issuing any PATCH here - to the touch position rather
  /// than a delta from it - would visibly teleport the Point on tap-down,
  /// before the user has dragged at all. See [updatePointDrag].
  ///
  /// [originX]/[originY] (sketch space) are where the pointer was pressed. A caller whose pointer is not the controller's cursor
  /// (a mouse in the Orbit View never moves it while selecting) passes them, so the first move is the pointer's travel from the
  /// press, not from wherever the cursor model last was; without them the drag starts from [cursorX]/[cursorY].
  bool beginPointDrag(String pointId, {double? originX, double? originY}) {
    final ok = _beginPointDrag(pointId, originX: originX, originY: originY);
    if (_dragLogEnabled) {
      // ignore: avoid_print
      print('[SketchDrag] beginPointDrag($pointId) -> $ok (busy=$_busy locked=${_isPointDragLocked(pointId)} underConstrained=$isUnderConstrained)');
    }
    return ok;
  }

  bool _beginPointDrag(String pointId, {double? originX, double? originY}) {
    if (_busy || _sketchId == null || !points.containsKey(pointId)) return false;
    if (_draggingLabelId != null || _draggingLineId != null) return false;
    // Defence in depth alongside [_applyClosedFormPositions]'s own origin
    // guard: the backend's own `update_point` unconditionally 400s on the
    // sketch origin (see `selectedPointDeleteBlockedReason`'s own analogous
    // delete-side guard) - refusing the grab here as well means every drag
    // path, not just the closed-form one, is protected even if some future
    // caller reaches this directly with the origin's own id. On-device
    // feedback ("converted edges... all the converted lines are completely
    // mobile... should be locked"): [_isPointDragLocked] extends this same
    // defence-in-depth to a converted/external-reference Point too, not
    // just the origin - [dragTargetPointIdAt]/[dragGrabTargetAt] already
    // refuse to offer one as a grab target, but this is the one place that
    // actually enforces it regardless of how the caller got this id.
    if (_isPointDragLocked(pointId)) return false;
    // A Polygon/Slot vertex drag is reinterpreted as a closed-form geometry
    // edit (see [updatePointDrag]'s own doc comment) whenever the shape is
    // still intact, whether or not its one real radius dimension has been
    // confirmed yet - the over/fully-constrained gating below exists to
    // refuse drags that have nowhere to go under the *general* constraint
    // solver, which doesn't apply here: a formula always has somewhere to
    // go. On-device feedback ("polygons still fail over constrained when
    // they have no just applied dimensions or constraints"): the old check
    // here only exempted the *confirmed* case, so a raw/provisional
    // Polygon's own legitimately-redundant EqualLength/EqualRadius/Angle
    // chain could still trip [isPointForcedOverConstrained] and refuse the
    // grab outright, before a drag ever got the chance to reach
    // [updatePointDrag]'s own (already-correct) closed-form path at all.
    if (_intactPolygonForVertex(pointId) == null &&
        _intactSlotForPoint(pointId) == null &&
        _intactCircleForPoint(pointId) == null &&
        _intactArcForPoint(pointId) == null &&
        _intactEllipseForPoint(pointId) == null &&
        _intactEllipseArcForPoint(pointId) == null &&
        _intactRectangleForPoint(pointId) == null) {
      // Phase 3 (3.2): a Point in an over-constrained cluster already has a
      // redundant/conflicting Constraint pinning it - dragging it wouldn't
      // move it anywhere the solver would actually let it stay, so refuse
      // the grab rather than start a drag that's guaranteed to snap back.
      // sketch_canvas.dart colors these Points red so this isn't a silent
      // no-op. Checks every red source (see [isPointForcedOverConstrained]).
      if (isPointForcedOverConstrained(pointId)) {
        _logGrabRefused(pointId, 'forced over-constrained (structural/backend flags)');
        return false;
      }
      // Bug-fix round: a fully constrained *and* grounded Point (rendered
      // green - see [isPointPinned]'s own doc comment) has nowhere
      // left to move into either, same reasoning as the over-constrained
      // case above but for the opposite ("done", not "broken") reason.
      // The backend's free set decides ([isPointPinned]); [_isPointImmobile] also asks the constraints' own Jacobian.
      if (_isPointImmobile(pointId)) {
        _logGrabRefused(pointId, 'immobile (not in the backend\'s free set, or the mobility oracle)');
        return false;
      }
    }
    // Bug fix (on-device feedback, see [_circleDragMode]'s own doc
    // comment): the intact-shape exemption just above is deliberately blind
    // to [isPointPinned] ("a formula always has somewhere to go") -
    // true for a resize or a translate, but not for [CircleDragMode.blocked]
    // (a confirmed dimension protects the radius, and the centre itself has
    // nowhere left to move either) - refuse the grab outright rather than
    // starting a drag guaranteed to visibly do nothing.
    // A Polygon's circumscribed reference circle shares the Polygon's first vertex as its radius
    // point, so the Polygon's own drag rules (see [_polygonDragMode]) take precedence over the
    // Circle's for that point: a pinned centre blocks a Circle rim drag, but a Polygon corner can
    // still rotate about it.
    final intactPolygon = _intactPolygonForVertex(pointId);
    // The drag paths ([updatePointDrag], [endPointDrag]) give Polygon, then Slot, precedence over
    // Circle and Arc, so the pre-grab rules must too: a Slot's end-cap Arc centre is not an
    // ordinary Arc centre (the Slot's own rules, below, govern it).
    final intactSlot = intactPolygon == null ? _intactSlotForPoint(pointId) : null;
    final intactCircle = intactPolygon == null && intactSlot == null ? _intactCircleForPoint(pointId) : null;
    if (intactCircle != null && _circleDragMode(intactCircle, pointId) == CircleDragMode.blocked) {
      return false;
    }
    // Same reasoning, for Arc (see [_arcDragMode]'s own doc comment for the
    // bug this closes - an Arc with a confirmed radius dimension and a
    // fully-pinned centre had nowhere to go, but wasn't refusing the grab).
    final intactArc = intactPolygon == null && intactSlot == null ? _intactArcForPoint(pointId) : null;
    if (intactArc != null && _arcDragMode(intactArc, pointId) == ArcDragMode.blocked) {
      return false;
    }
    // A confirmed dimension that a Slot corner / Ellipse minor-axis drag could only overwrite.
    if (intactSlot != null && _slotDragBlocked(intactSlot, pointId)) return false;
    final intactEllipse = _intactEllipseForPoint(pointId);
    if (intactEllipse != null && _ellipseDragBlocked(intactEllipse, pointId)) return false;
    final intactEllipseArc = _intactEllipseArcForPoint(pointId);
    if (intactEllipseArc != null && _ellipseArcDragBlocked(intactEllipseArc, pointId)) return false;
    // Same reasoning, for a Polygon's own centre specifically (see
    // [_intactPolygonForVertex]'s own doc comment for the bug this closes):
    // unlike a vertex drag (always a resize about whatever position the
    // centre already holds - "somewhere to go" regardless of whether that
    // centre is pinned), a centre drag is a translate, which has nowhere
    // to go at all once the centre itself is fully pinned/grounded.
    if (intactPolygon != null && _polygonDragMode(intactPolygon, pointId) == PolygonDragMode.blocked) {
      return false;
    }
    // A shape a user constraint touches is dragged hybrid (see [_hybridStructuralFor]). Unlike a plain
    // closed-form drag, such a point can genuinely have nowhere to go, so the pre-grab rules apply:
    // refuse over-constrained and fully-constrained points rather than start a drag that can't move.
    final hybridStructural = _hybridStructuralFor(pointId);
    if (hybridStructural != null) {
      if (isPointForcedOverConstrained(pointId) ||
          _isPointImmobile(pointId)) {
        _logGrabRefused(pointId, 'hybrid shape point: over-constrained or immobile');
        return false;
      }
    }
    final point = points[pointId]!;
    _dragHybridStructural = hybridStructural;
    _dragStartPoints = hybridStructural == null
        ? null
        : {for (final entry in points.entries) entry.key: (entry.value.x, entry.value.y)};
    _draggingPointId = pointId;
    _dragOriginCursorX = originX ?? cursorX;
    _dragOriginCursorY = originY ?? cursorY;
    _dragOriginPointX = point.x;
    _dragOriginPointY = point.y;
    _lastDragSolveAt = null;
    _dragReflowedPointIds.clear();
    _dragReference = {for (final entry in points.entries) entry.key: (entry.value.x, entry.value.y)};
    notifyListeners();
    return true;
  }

  /// Live-updates the dragged Point's position - called on every
  /// pointer-move while a [beginPointDrag] drag is active, with [x]/[y]
  /// being wherever the touch/cursor currently is in sketch space (same
  /// convention [beginPointDrag]'s [cursorX]/[cursorY] use). The Point is
  /// moved by the *delta* between [x]/[y] and [_dragOriginCursorX]/
  /// [_dragOriginCursorY] applied to [_dragOriginPointX]/[_dragOriginPointY]
  /// - never snapped directly to [x]/[y] - so it tracks the same offset from
  /// the touch throughout the drag that it started with, rather than
  /// jumping to be exactly under the touch on the first move (see
  /// [beginPointDrag]'s doc comment for why that offset exists at all).
  ///
  /// Applies to local state immediately rather than buffering until
  /// release, so every other on-canvas reader (the entity itself, any
  /// dimension overlay anchored to it) tracks the drag the same way it
  /// tracks any other confirmed position - no separate "ghost position"
  /// concept. This no longer means an immediate backend PATCH, though (see
  /// the local-only-drag/round-trip-elimination comment inside the method
  /// body): [points] updates synchronously every frame either way, but the
  /// backend itself only hears about it once, at drop, when the local
  /// solver is available and this frame's solve succeeds, or via a fire-
  /// and-forget PATCH otherwise. The dragged Point itself shows the raw
  /// dragged position, exactly under the touch, *unless* the local solve
  /// succeeds and a live Constraint genuinely requires it to sit somewhere
  /// else - the live clamp [projectSketch] exists to produce - in which
  /// case it tracks that clamped position instead. Every *other* Point is periodically
  /// re-solved into place as the drag continues (throttled - see
  /// [_maybeSolveDuringDrag]), rather than staying frozen until
  /// [endPointDrag]'s single final solve - the fix for constraint systems
  /// (a regular Polygon's equal-length/equal-radius/angle chain especially)
  /// that could converge to a different, wrong-looking root when solved as
  /// one big jump instead of many small ones. Rapid out-of-order responses
  /// are accepted silently, same tradeoff as every other unsequenced PATCH
  /// in this file.
  ///
  /// Task #94 / sketcher rebuild: dragging a Polygon/Slot vertex is
  /// reinterpreted as a closed-form geometry edit rather than a free Point
  /// move - see the branch below and [_closedFormPolygonVertices]/
  /// [_closedFormSlotGeometry]'s own doc comments. Originally this only
  /// applied once the shape's one real radius `DistanceConstraint` was
  /// already confirmed (a still-provisional one, the common case, already
  /// resized correctly under an ordinary raw drag on its own, so routing it
  /// through the same dimension-edit path regardless used to *confirm* the
  /// constraint on every single drag - a "let me nudge this to look right"
  /// gesture silently turning into a real, DOF-removing dimension the user
  /// never asked to set). The closed-form path fixes that distinction at
  /// its actual root instead: it only ever touches the confirmed dimension
  /// *value* when one already exists (see [_settleClosedFormShapeDrag]),
  /// so it's safe to apply unconditionally to every intact Polygon/Slot
  /// drag, confirmed or not.
  Future<void> updatePointDrag(double x, double y) async {
    final pointId = _draggingPointId;
    final originCursorX = _dragOriginCursorX;
    final originCursorY = _dragOriginCursorY;
    final originPointX = _dragOriginPointX;
    final originPointY = _dragOriginPointY;
    if (pointId == null ||
        _sketchId == null ||
        originCursorX == null ||
        originCursorY == null ||
        originPointX == null ||
        originPointY == null) {
      return;
    }
    final newX = originPointX + (x - originCursorX);
    final newY = originPointY + (y - originCursorY);

    // Closed-form path (sketcher rebuild: "the most robust method for
    // defining these shapes"): an intact Polygon/Slot's own vertex/corner
    // positions are an exact formula, not something a constraint solve
    // needs to find - see [_closedFormPolygonVertices]/
    // [_closedFormSlotGeometry]'s own doc comments for why that eliminates
    // the "wrong root" class of bug entirely for these two shapes, rather
    // than reacting to it after the fact. Supersedes the old confirmed-
    // radius-only special case ([_confirmedPolygonRadiusConstraint] is
    // still used, unchanged, by [endPointDrag]'s own dimension-vs-plain-
    // point-move distinction below) - this covers a still-provisional
    // Polygon/Slot too, which is the actual on-device-reported case ("zero
    // user added dimensions, just a raw dragged hexagon"). Purely local -
    // no network call, no FFI solver call - so every frame of the drag is
    // instant and there is nothing here for a fast/long drag to outrun (see
    // [_trySolveDuringDragLocally]'s own doc comment for why that matters
    // for the *general* path this bypasses).
    final intactPolygon = _intactPolygonForVertex(pointId);
    final intactSlot = intactPolygon == null ? _intactSlotForPoint(pointId) : null;
    final intactCircle = intactPolygon == null && intactSlot == null ? _intactCircleForPoint(pointId) : null;
    final intactArc =
        intactPolygon == null && intactSlot == null && intactCircle == null ? _intactArcForPoint(pointId) : null;
    final intactEllipse = intactPolygon == null && intactSlot == null && intactCircle == null && intactArc == null
        ? _intactEllipseForPoint(pointId)
        : null;
    final intactEllipseArc = intactPolygon == null &&
            intactSlot == null &&
            intactCircle == null &&
            intactArc == null &&
            intactEllipse == null
        ? _intactEllipseArcForPoint(pointId)
        : null;
    final intactRectangle = intactPolygon == null &&
            intactSlot == null &&
            intactCircle == null &&
            intactArc == null &&
            intactEllipse == null &&
            intactEllipseArc == null
        ? _intactRectangleForPoint(pointId)
        : null;
    if (intactPolygon != null ||
        intactSlot != null ||
        intactCircle != null ||
        intactArc != null ||
        intactEllipse != null ||
        intactEllipseArc != null ||
        intactRectangle != null) {
      final Map<String, (double, double)>? positions;
      if (intactPolygon != null) {
        positions = _closedFormPolygonVertices(intactPolygon, pointId, newX, newY);
      } else if (intactSlot != null) {
        positions = _closedFormSlotGeometry(intactSlot, pointId, newX, newY);
      } else if (intactCircle != null) {
        positions = _closedFormCircleDragPositions(intactCircle, pointId, newX, newY);
      } else if (intactArc != null) {
        positions = _closedFormArcDragPositions(intactArc, pointId, newX, newY);
      } else if (intactEllipse != null) {
        positions = _closedFormEllipseGeometry(intactEllipse, pointId, newX, newY);
      } else if (intactEllipseArc != null) {
        positions = _closedFormEllipseArcGeometry(intactEllipseArc, pointId, newX, newY);
      } else {
        positions = _closedFormRectangleGeometry(intactRectangle!, pointId, newX, newY);
      }
      debugLastShapeProposal = null;
      if (positions != null) {
        final hybrid = _dragHybridStructural;
        if (hybrid != null) {
          final sizes = _runHybridDragFrame(positions, pointId, hybrid);
          debugLastShapeProposal = (grabbed: pointId, proposal: positions, provisional: sizes, hybrid: true);
        } else {
          debugLastShapeProposal = (grabbed: pointId, proposal: positions, provisional: const {}, hybrid: false);
          unawaited(_applyClosedFormPositions(positions, sync: false));
        }
      }
      return;
    }

    // Local-only drag (round-trip elimination, following the soft-drag
    // work: dragging still felt bad on-device even after that fix because
    // *this* PATCH - the dragged Point's own raw position, not the reflow
    // solve - was still an awaited network round trip on every single
    // frame, unconditionally, for anything not on the closed-form path.
    // Closed-form shapes never had this problem in the first place - see
    // [_applyClosedFormPositions]'s own "sync: false" contract). Written
    // straight into [points] with no network call at all, then handed to
    // [_trySolveDuringDragLocally] the same way any other anchor already
    // is - that function already writes the dragged Point's own (possibly
    // soft-drag-clamped) solved position back into [points] itself (see
    // its own doc comment), so there is nothing left for this method to do
    // on success. Synchronous end to end (no `await` in between the write
    // and the solve attempt), so there is no stale-completion race here
    // the way the network PATCH below has.
    points[pointId] = SketchPointView(id: pointId, x: newX, y: newY);
    if (_trySolveDuringDragLocally([pointId])) {
      return;
    }
    // Fallback: the native library isn't available on this platform/build,
    // or this specific frame's local solve threw or tripped one of
    // [_trySolveDuringDragLocally]'s own guards - the same network PATCH
    // this method always used, but no longer awaited before applying
    // (round-trip elimination, part 2: on a platform with no local
    // solver, every single drag frame used to block on this exact request
    // before the Point even moved on screen). The backend never
    // transforms this value, only accepts it - there's nothing here worth
    // holding a frame on - so it's applied to [points] immediately and the
    // PATCH itself fires in the background, reconciled only if it turns
    // out to have actually failed. Same "rapid out-of-order responses are
    // accepted silently" tradeoff [_maybeSolveDuringDrag]/[_solveDuringDrag]
    // already make for every other unsequenced PATCH in this file - not a
    // new risk, since [updatePointDrag] was already callable again before
    // a prior call's own await resolved. [points[pointId]] is already
    // exactly (newX, newY) from the local-only attempt above - it's never
    // partially applied on a failed [_trySolveDuringDragLocally] call - so
    // there is nothing left to (re)write here, only listeners to notify.
    notifyListeners();
    _maybeSolveDuringDrag([pointId], () => _draggingPointId == pointId);
    unawaited(_api.updatePoint(_sketchId!, pointId, newX, newY).then((updated) {
      // [endPointDrag] clears _draggingPointId synchronously before it solves
      // and refreshes - if this PATCH straggles past that point (e.g. a
      // pointer-move fired right before pointer-up), applying it here would
      // clobber the just-solved, constraint-satisfying position with this
      // stale unconstrained drag position, which is exactly what made a
      // constraint (e.g. Vertical) look violated until some unrelated later
      // mutation forced a fresh refresh.
      if (_draggingPointId != pointId) return;
      points[pointId] = SketchPointView(id: updated.id, x: updated.x, y: updated.y);
      notifyListeners();
    }).catchError((Object error) {
      if (error is ApiException) {
        errorMessage = error.message;
        notifyListeners();
      }
    }));
  }

  /// Test-only reference engine, see the constructor.
  final SketchClampOverride? _dragClampOverride;

  /// The drop's wish: where every Point the drag's local clamps moved now sits (see [_dragReflowedPointIds]), handed to
  /// the backend inside the solve request ([SketchApiClient.solveAndRefresh]'s `pointUpdates`) instead of one PATCH per
  /// Point. Clears the set.
  Map<String, (double, double)> _takeDragWish() {
    final wish = <String, (double, double)>{};
    for (final id in _dragReflowedPointIds) {
      final p = points[id];
      if (p != null && !originGeometryPointIds.contains(id)) wish[id] = (p.x, p.y);
    }
    _dragReflowedPointIds.clear();
    return wish;
  }

  /// Whether [pointId] has no motion left, so a grab would go nowhere. The backend's free set decides ([isPointPinned]: the
  /// Point is not in the last solve's `free_point_ids`). On top of that the constraints' own Jacobian ([analyseSketchMobility]:
  /// a rank, so redundant-but-consistent constraints don't fool it) may still refuse a Point the last answer calls free, for
  /// instance one pinned by an edit the last solve has not seen yet; it never allows a Point the set pins.
  bool _isPointImmobile(String pointId) {
    if (isPointPinned(pointId)) return true;
    final lineEnds = {for (final e in lines.entries) e.key: (e.value.startPointId, e.value.endPointId)};
    final mobility = analyseSketchMobility(
      points: {for (final e in points.entries) e.key: (e.value.x, e.value.y)},
      constraints: constraints.values.toList(),
      lineEndpoints: (id) => lineEnds[id]!,
      startIds: {pointId},
      pinnedPointIds: {..._lockedPointIds, ...originGeometryPointIds},
    );
    if (mobility.unsupported) return false;
    return mobility.mobilityOf(pointId) == 0;
  }

  /// Set by [_clampDragFrame] when the dragged group holds a constraint the projector has no model for, so a caller can
  /// tell "this frame was rejected" from "this drag cannot be clamped locally at all".
  bool _dragSolveUnsupported = false;

  /// Last accepted frame's positions for the current drag (null outside one): the projector takes its branch choices from
  /// here (angle supplement, side of a horizontal/vertical dimension), not from the frame's proposal.
  Map<String, (double, double)>? _dragReference;

  /// The one per-frame constraint step of a drag: [pointXY] is the wish (cursor / closed-form proposal over the current
  /// positions); returns every point the clamp placed, or null when it could not (no result, did not converge, or the group
  /// is not supported). The engine is [projectSketch] (no solver); a test may replace it via [SketchController.dragClampOverride].
  Map<String, (double, double)>? _clampDragFrame({
    required Map<String, (double, double)> pointXY,
    required Map<String, (String, String)> lineEndpoints,
    required Set<String> anchors,
    required Set<String> stiff,
    required Map<String, double> provisionalDistances,
  }) {
    final pinned = {..._lockedPointIds, ...originGeometryPointIds};
    final override = _dragClampOverride;
    if (override != null) {
      return override(
        points: pointXY,
        constraints: constraints.values.toList(),
        lineEndpoints: (id) => lineEndpoints[id]!,
        anchors: anchors,
        pinned: pinned,
        provisionalDistances: provisionalDistances,
      );
    }
    final projection = projectSketch(
      points: pointXY,
      constraints: constraints.values.toList(),
      lineEndpoints: (id) => lineEndpoints[id]!,
      anchorPointIds: anchors,
      stiffPointIds: stiff,
      pinnedPointIds: pinned,
      provisionalDistances: provisionalDistances,
      reference: _dragReference,
    );
    dragStats.recordSystem(projection.variablePoints, projection.rows, projection.iterations,
        walks: projection.walks, rejectedSteps: projection.rejectedSteps);
    if (projection.unsupported) {
      _dragSolveUnsupported = true;
      return null;
    }
    if (!projection.converged) return null;
    // The projector only returns the points an active constraint ties to the dragged one. A closed-form proposal also
    // positions points no constraint touches (a circle's other cardinal points, say): nothing clamps those, so the
    // proposal stands.
    return {
      for (final id in stiff)
        if (!projection.points.containsKey(id)) id: pointXY[id]!,
      ...projection.points,
    };
  }

  /// Clamps one drag frame to the sketch's constraints, in process, for [updatePointDrag]'s/
  /// [updateLineDrag]'s mid-drag reflow - returns false (never partially applied) if the projector cannot place the
  /// frame (it does not converge, a guard below rejects it, or the group holds a constraint it has no model for), so
  /// the caller can fall back to the server round trip. [anchorPointIds] must already be seeded in [points] with the
  /// caller's own raw drag target *before* this is called (both callers write it directly, no network round trip):
  /// it is the wish [projectSketch] walks towards, and (on success) what gets written back into [points], possibly
  /// clamped to the permitted path.
  /// [seed] overrides the positions of the wish (the hybrid drag's closed-form proposal);
  /// [provisionalDistances] switches a shape's own unconfirmed size constraints on at the given values
  /// for this frame only - see [projectSketch]'s `provisionalDistances`.
  bool _trySolveDuringDragLocally(
    List<String> anchorPointIds, {
    Map<String, (double, double)> seed = const {},
    Map<String, double> provisionalDistances = const {},
  }) {
    final watch = Stopwatch()..start();
    final ok = _trySolveDuringDragFrame(anchorPointIds, seed, provisionalDistances);
    dragStats.recordTime(watch.elapsedMicroseconds);
    if (_dragLogEnabled) {
      final id = anchorPointIds.first;
      final p = points[id];
      // ignore: avoid_print
      print('[SketchDrag] frame ${dragStats.frames} ${ok ? 'ok' : (_dragSolveUnsupported ? 'UNSUPPORTED' : 'REJECTED')} '
          '${watch.elapsedMicroseconds}us anchor=$id@(${p?.x.toStringAsFixed(2)},${p?.y.toStringAsFixed(2)}) '
          'system=${dragStats.lastVariablePoints}pts/${dragStats.lastRows}rows iters=${dragStats.lastIterations}');
    }
    if (ok) {
      dragStats.accepted++;
    } else if (_dragSolveUnsupported) {
      dragStats.unsupported++;
    } else {
      dragStats.rejected++;
    }
    return ok;
  }

  void _logGrabRefused(String pointId, String why) {
    if (!_dragLogEnabled) return;
    // ignore: avoid_print
    print('[SketchDrag] grab of $pointId refused: $why');
  }

  /// `DIDSA_DRAG_LOG=1` in the environment prints one `[SketchDrag]` line per clamped frame (for the headless GUI harness).
  bool get dragLogEnabled => _dragLogEnabled;

  static final bool _dragLogEnabled = (() {
    try {
      return Platform.environment['DIDSA_DRAG_LOG'] == '1';
    } catch (_) {
      return false;
    }
  })();

  /// Per-frame cost and rejection counters of the drag clamp (see [SketchDragStats]).
  final SketchDragStats dragStats = SketchDragStats();

  bool _trySolveDuringDragFrame(
    List<String> anchorPointIds,
    Map<String, (double, double)> seed,
    Map<String, double> provisionalDistances,
  ) {
    _dragSolveUnsupported = false;
    try {
      final pointXY = <String, (double, double)>{
        for (final entry in points.entries) entry.key: (entry.value.x, entry.value.y),
        for (final entry in seed.entries)
          if (points.containsKey(entry.key)) entry.key: entry.value,
      };
      final lineEndpoints = <String, (String, String)>{
        for (final entry in lines.entries) entry.key: (entry.value.startPointId, entry.value.endPointId),
      };
      final solved = _clampDragFrame(
        pointXY: pointXY,
        lineEndpoints: lineEndpoints,
        anchors: anchorPointIds.toSet(),
        stiff: seed.keys.toSet(),
        provisionalDistances: provisionalDistances,
      );
      if (solved == null) return false;
      final result = (solvedPoints: solved);
      final anchorSet = anchorPointIds.toSet();
      // No anchor-drift check here (there used to be one - see git history):
      // the dragged points are walked towards the wish, not hard-pinned, so a
      // solved anchor position that differs from its raw value is the intended
      // "clamp to what the Constraints actually allow" behaviour (e.g. sliding
      // along an Arc's own tangency, or stopping at the nearest valid point
      // once a confirmed dimension leaves no freedom in the dragged
      // direction), not something to reject.
      //
      // Blow-up guard (on-device feedback: dragging a Slot corner produced a
      // visibly broken shape - a cusp where a smooth tangent arc should be).
      // Root cause: [originPointId] pins the sketch origin into the fixed
      // group on every drag-solve *in addition to* [anchorPointIds] - if the
      // user started the Slot at the origin (its own center Point snapped
      // onto the origin Point, a natural place to start drawing), every
      // drag-solve has *two* simultaneously fixed Points on the same
      // redundant Tangent+EqualRadius web, not one. That's a materially
      // different, more ill-conditioned problem than this method was proven
      // against (see the anchor-drift check above): confirmed via a
      // diagnostic probe reproducing this exact fixture that the solver can
      // still report converged/resultCode 5 while a non-anchor Point (e.g.
      // the opposite arc's own center) lands thousands of units from where
      // it started - a real root of the system, just a wildly wrong one,
      // and one the anchor-drift check above can't see since it only
      // examines the anchors themselves, which are (correctly) exactly
      // where they should be. Bounds every other solved Point against a
      // generous multiple of the sketch's own pre-solve size instead of
      // trying to fix the underlying multi-root ambiguity itself - same
      // "never partially applied" contract as the anchor-drift check.
      double minX = double.infinity, minY = double.infinity;
      double maxX = -double.infinity, maxY = -double.infinity;
      for (final (x, y) in pointXY.values) {
        if (x < minX) minX = x;
        if (x > maxX) maxX = x;
        if (y < minY) minY = y;
        if (y > maxY) maxY = y;
      }
      final diagonal = math.sqrt(math.pow(maxX - minX, 2) + math.pow(maxY - minY, 2));
      final blowupThreshold = math.max(diagonal * 10, 100.0);
      for (final entry in result.solvedPoints.entries) {
        if (anchorSet.contains(entry.key)) continue;
        final seed = pointXY[entry.key];
        if (seed == null) continue;
        final (sx, sy) = entry.value;
        final (px, py) = seed;
        if ((sx - px).abs() > blowupThreshold || (sy - py).abs() > blowupThreshold) {
          return false;
        }
      }
      // Arc-branch guard (on-device feedback, round 2 - "still terrible"
      // after the blow-up guard above): a Tangent constraint can converge
      // to the *other*, nearby-but-wrong side of an Arc without moving
      // anything far enough to trip the blow-up check above - a wrong
      // branch isn't necessarily a far-away one. An Arc's centre always
      // sits on the perpendicular bisector of its own start-end chord, on
      // exactly one of two sides; that side flipping between one solve and
      // the next - not the centre drifting far, just landing on the other
      // side of the chord it was already close to - is what
      // sketch_geometry_3d.dart's CCW-from-start-to-end arc rendering (and
      // sketch_canvas.dart's matching one) draws as a cusp/wedge instead of
      // a smooth curve, since it trusts whichever side the solver leaves
      // the centre on with no memory of which side it used to be on.
      // Rejects rather than accepting whichever branch Newton's method
      // happened to land in - same "never partially applied" contract as
      // the checks above. Near-zero (the chord and centre briefly
      // collinear - an exact semicircle, or the genuinely ambiguous
      // instant a legitimate slow flip passes through) is deliberately not
      // treated as a flip in either direction, so a real, gradual
      // reorientation across many small drag steps still works.
      double chordSide(
        (double, double) center,
        (double, double) start,
        (double, double) end,
      ) =>
          (end.$1 - start.$1) * (center.$2 - start.$2) - (end.$2 - start.$2) * (center.$1 - start.$1);
      const chordSideEpsilon = 1e-6;
      for (final arc in arcs.values) {
        final beforeCenter = pointXY[arc.centerPointId];
        final beforeStart = pointXY[arc.startPointId];
        final beforeEnd = pointXY[arc.endPointId];
        if (beforeCenter == null || beforeStart == null || beforeEnd == null) continue;
        final afterCenter = result.solvedPoints[arc.centerPointId] ?? beforeCenter;
        final afterStart = result.solvedPoints[arc.startPointId] ?? beforeStart;
        final afterEnd = result.solvedPoints[arc.endPointId] ?? beforeEnd;
        final beforeSide = chordSide(beforeCenter, beforeStart, beforeEnd);
        final afterSide = chordSide(afterCenter, afterStart, afterEnd);
        if (beforeSide.abs() < chordSideEpsilon || afterSide.abs() < chordSideEpsilon) continue;
        if ((beforeSide > 0) != (afterSide > 0)) {
          return false;
        }
      }
      // Constraint-residual guard (on-device feedback, round 2: a raw,
      // zero-user-dimension regular Polygon dragged into a shape with two
      // adjacent vertices pulled into a near-degenerate sliver - a real,
      // direct violation of its own EqualLength/EqualRadius/confirmed-
      // Distance constraints, not merely a "different but valid" branch
      // the checks above can catch, yet still reported as converged).
      // Recomputes each such constraint's own residual directly from the
      // solved points rather than trusting the solver's own verdict -
      // cheap, and catches exactly the "technically converged, visibly
      // wrong" class of result these on-device reports keep describing.
      (double, double) solvedOf(String id) => result.solvedPoints[id] ?? pointXY[id]!;
      double distOf(String a, String b) {
        final (ax, ay) = solvedOf(a);
        final (bx, by) = solvedOf(b);
        return math.sqrt(math.pow(bx - ax, 2) + math.pow(by - ay, 2));
      }
      final residualTolerance = math.max(diagonal * 0.02, 1e-4);
      for (final c in constraints.values) {
        if (c is EqualLengthConstraintDto) {
          final ends1 = lineEndpoints[c.line1Id];
          final ends2 = lineEndpoints[c.line2Id];
          if (ends1 == null || ends2 == null) continue;
          if ((distOf(ends1.$1, ends1.$2) - distOf(ends2.$1, ends2.$2)).abs() > residualTolerance) {
            return false;
          }
        } else if (c is EqualRadiusConstraintDto) {
          final r1 = distOf(c.center1PointId, c.radius1PointId);
          final r2 = distOf(c.center2PointId, c.radius2PointId);
          if ((r1 - r2).abs() > residualTolerance) return false;
        } else if (c is DistanceConstraintDto && !c.provisional) {
          // An axis dimension ('horizontal' / 'vertical' orientation) pins only one coordinate's separation - a circle's
          // cardinal-point pins are exactly that with distance 0 - so compare that axis, not the Euclidean length.
          final (ax, ay) = solvedOf(c.pointAId);
          final (bx, by) = solvedOf(c.pointBId);
          final actual = c.orientation == 'horizontal'
              ? (bx - ax).abs()
              : c.orientation == 'vertical'
                  ? (by - ay).abs()
                  : distOf(c.pointAId, c.pointBId);
          if ((actual - c.distance.abs()).abs() > residualTolerance) return false;
        }
      }
      // Writes every solved Point back, including the dragged one(s): a clamped
      // dragged Point legitimately differs from the raw cursor value, and
      // [_dragReflowedPointIds]'s doc comment says why that position needs
      // syncing back to the backend too, same as any other reflowed Point.
      for (final entry in result.solvedPoints.entries) {
        final (x, y) = entry.value;
        final before = pointXY[entry.key];
        // The group the projector solved includes points that did not move; only a moved one (or a dragged one, whose
        // raw position may differ from the backend's) needs syncing at the drop.
        final moved = before == null || (x - before.$1).abs() > 1e-9 || (y - before.$2).abs() > 1e-9;
        points[entry.key] = SketchPointView(id: entry.key, x: x, y: y);
        _dragReference?[entry.key] = (x, y);
        if (moved || anchorSet.contains(entry.key)) _dragReflowedPointIds.add(entry.key);
      }
      notifyListeners();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Fires a throttled solve anchored at [anchorPointIds] (the Point(s)
  /// currently being dragged - one for [updatePointDrag], both endpoints for
  /// [updateLineDrag]) - a no-op if one already ran within
  /// [_dragSolveThrottle], or one is still in flight (dropped, not queued,
  /// so a slow network never leaves a backlog of stale solves to work
  /// through after the user has already moved on). Deliberately
  /// fire-and-forget (not awaited by the caller) so a slow solve never
  /// delays the dragged Point(s)' own 1:1 cursor tracking. [isStillActive]
  /// re-checks that the same drag is still the one in progress once the
  /// (possibly slow) network round trip completes.
  void _maybeSolveDuringDrag(List<String> anchorPointIds, bool Function() isStillActive) {
    if (_dragSolveInFlight) return;
    final now = DateTime.now();
    if (_lastDragSolveAt != null && now.difference(_lastDragSolveAt!) < _dragSolveThrottle) return;
    _lastDragSolveAt = now;
    _dragSolveInFlight = true;
    unawaited(_solveDuringDrag(anchorPointIds, isStillActive));
  }

  Future<void> _solveDuringDrag(List<String> anchorPointIds, bool Function() isStillActive) async {
    try {
      // `freedom: false`: no freedom analysis mid-drag, and the answer (which carries no free set) is not read: the colours and
      // the padlock keep the last full answer until the drop's solve-and-refresh brings a new one.
      await _api.solve(_sketchId!, anchorPointIds: anchorPointIds, freedom: false);
      // The drag may have ended (or moved to different geometry) while this
      // request was in flight - stale results are dropped, same convention
      // as every unsequenced PATCH in this file.
      if (!isStillActive()) return;
      final fresh = await _api.listPoints(_sketchId!);
      if (!isStillActive()) return;
      final anchorSet = anchorPointIds.toSet();
      for (final p in fresh) {
        // The anchored Point(s) keep tracking the cursor exactly (see
        // [updatePointDrag]/[updateLineDrag]'s own doc comments) - only
        // every *other* Point reflows here.
        if (anchorSet.contains(p.id)) continue;
        points[p.id] = SketchPointView(id: p.id, x: p.x, y: p.y);
      }
      notifyListeners();
    } on ApiException catch (_) {
      // Best-effort: a failed mid-drag solve just means the rest of the
      // Sketch doesn't reflow this tick - the drag's own final solve on
      // release is authoritative regardless of what happens here.
    } finally {
      _dragSolveInFlight = false;
    }
  }

  /// Ends the current Point drag (if any) and re-solves from the dropped
  /// position, same backend-is-truth refresh as every other mutation - any
  /// remaining constraints (e.g. a Line this Point anchors staying the
  /// right length) settle here rather than during the drag itself.
  ///
  /// Task #94 / sketcher rebuild: an intact Polygon/Slot drag against an
  /// already-confirmed radius dimension (see [updatePointDrag]'s own doc
  /// comment) ends by also confirming that dimension at the dropped
  /// radius, alongside the closed-form geometry settle both cases share -
  /// same pattern [confirmGhostValue] already uses for every other
  /// confirmed dimension.
  Future<void> endPointDrag() async {
    final pointId = _draggingPointId;
    if (pointId == null) return;
    final originX = _dragOriginPointX!;
    final originY = _dragOriginPointY!;
    final droppedPoint = points[pointId]!;
    final hybridStructural = _dragHybridStructural;
    final dragStartPoints = _dragStartPoints;
    _dragHybridStructural = null;
    _dragStartPoints = null;
    _draggingPointId = null;
    _dragOriginCursorX = null;
    _dragOriginCursorY = null;
    _dragOriginPointX = null;
    _dragOriginPointY = null;

    // Closed-form settle (see [updatePointDrag]'s own doc comment for why):
    // supersedes the old confirmed-radius-only special case below it -
    // covers a still-provisional Polygon/Slot too. Both the drop itself and
    // undo go through the exact same [_settleClosedFormShapeDrag] path,
    // just targeting the dropped vs. the original position, so undo can't
    // reintroduce a wrong root either.
    // A hybrid drag (see [_hybridStructuralFor]) has already solved every frame against the shape's
    // constraints, so its drop is the general one: sync what the local solves moved (the wish), then the
    // backend solve returns the authoritative result and DOF. One undo entry restores every Point.
    if (hybridStructural != null) {
      await _runGuarded(() async {
        final startPoints = dragStartPoints ?? const <String, (double, double)>{};
        _pushUndo(() async {
          // One request: the pre-drag positions are the wish, the solve refreshes the sketch.
          final restore = <String, (double, double)>{};
          for (final entry in startPoints.entries) {
            final current = points[entry.key];
            if (current == null || originGeometryPointIds.contains(entry.key)) continue;
            if (current.x == entry.value.$1 && current.y == entry.value.$2) continue;
            restore[entry.key] = entry.value;
          }
          await _solveAndTrackDof(pointUpdates: restore);
        });
        await _autoCoincideIfNear(pointId, droppedPoint.x, droppedPoint.y);
        await _solveAndTrackDof(anchorPointIds: [pointId], pointUpdates: _takeDragWish());
      });
      return;
    }

    final intactPolygon = _intactPolygonForVertex(pointId);
    final intactSlot = intactPolygon == null ? _intactSlotForPoint(pointId) : null;
    final intactCircle = intactPolygon == null && intactSlot == null ? _intactCircleForPoint(pointId) : null;
    final intactArc =
        intactPolygon == null && intactSlot == null && intactCircle == null ? _intactArcForPoint(pointId) : null;
    final intactEllipse = intactPolygon == null && intactSlot == null && intactCircle == null && intactArc == null
        ? _intactEllipseForPoint(pointId)
        : null;
    final intactEllipseArc = intactPolygon == null &&
            intactSlot == null &&
            intactCircle == null &&
            intactArc == null &&
            intactEllipse == null
        ? _intactEllipseArcForPoint(pointId)
        : null;
    final intactRectangle = intactPolygon == null &&
            intactSlot == null &&
            intactCircle == null &&
            intactArc == null &&
            intactEllipse == null &&
            intactEllipseArc == null
        ? _intactRectangleForPoint(pointId)
        : null;
    if (intactPolygon != null ||
        intactSlot != null ||
        intactCircle != null ||
        intactArc != null ||
        intactEllipse != null ||
        intactEllipseArc != null ||
        intactRectangle != null) {
      await _runGuarded(() async {
        await _settleClosedFormShapeDrag(
          intactPolygon,
          intactSlot,
          intactCircle,
          intactArc,
          intactEllipse,
          intactEllipseArc,
          intactRectangle,
          pointId,
          droppedPoint.x,
          droppedPoint.y,
        );
        _pushUndo(() async {
          await _settleClosedFormShapeDrag(intactPolygon, intactSlot, intactCircle, intactArc, intactEllipse,
              intactEllipseArc, intactRectangle, pointId, originX, originY);
        });
        // Same fix as the plain-Point drag branch below (Prompt B item B4,
        // and its own follow-up: "no entity should be able to use the
        // origin point as one of its points") - previously only a
        // standalone dragged Point got auto-coincided onto whatever it was
        // dropped near, so dragging e.g. a Circle's centre or a Rectangle's
        // corner exactly onto the origin silently left it an unconstrained
        // coincidence (true only until the next solve moved something).
        await _autoCoincideIfNear(pointId, droppedPoint.x, droppedPoint.y);
        await _solveAndTrackDof();
      });
      return;
    }

    await _runGuarded(() async {
      _pushUndo(() async {
        final restored = await _api.updatePoint(_sketchId!, pointId, originX, originY);
        points[pointId] = SketchPointView(id: restored.id, x: restored.x, y: restored.y);
      });
      // Dropping a dragged Point onto another existing Point should link
      // them with a CoincidentConstraint, same as [_clickPointTool]'s
      // placement-time snap (Prompt B item B4) - previously only the
      // placement path did this, so dragging a Point onto another silently
      // did nothing. Checked against the position it was actually dropped
      // at (before any solve moves it), same convention as every other
      // proximity-snap check in this file.
      await _autoCoincideIfNear(pointId, droppedPoint.x, droppedPoint.y);
      // Solver-drag-findings fix: sync every Point a mid-drag local solve
      // reflowed (see [_dragReflowedPointIds]'s own doc comment) before the
      // final solve below - otherwise the backend's own stored positions
      // for all of them sit frozen at their pre-drag values for the whole
      // drag, and this call hands it a single, discontinuous jump instead
      // of a small settle from an already-correct seed.
      // (The sync rides in the solve request below as its wish: one request, not one PATCH per Point.)
      // Anchored so the just-dropped Point stays exactly where the user put
      // it and the rest of the Sketch settles around it, instead of every
      // Point (including this one) being equally free to move - Phase 2 of
      // docs/sketcher-overhaul-scope.md. Also gives the auto-coincide above
      // its intuitive result: the *other*, pre-existing Point moves to meet
      // this one, not the other way around.
      await _solveAndTrackDof(anchorPointIds: [pointId], pointUpdates: _takeDragWish());
    });
  }

  String? _draggingLineId;
  double? _dragOriginLineStartX;
  double? _dragOriginLineStartY;
  double? _dragOriginLineEndX;
  double? _dragOriginLineEndY;

  /// The Line currently being live-dragged via [beginLineDrag], or null -
  /// mirrors [draggingPointId] for the drag-mode grab/drop gesture's
  /// rigid-body Line case (see sketch_canvas.dart's drag-mode dispatch).
  String? get draggingLineId => _draggingLineId;

  /// Starts a live rigid-body drag of [lineId]: both endpoints translate by
  /// the same delta on every subsequent [updateLineDrag] call, so the
  /// Line's length/orientation stay fixed for the duration of the drag
  /// (only [endLineDrag]'s solve may change them again, via whatever other
  /// Constraints apply) - same origin-tracking pattern as [beginPointDrag].
  ///
  /// [originX]/[originY]: the pointer's press point, as in [beginPointDrag].
  bool beginLineDrag(String lineId, {double? originX, double? originY}) {
    if (_busy || _sketchId == null) return false;
    if (_draggingPointId != null || _draggingLabelId != null) return false;
    final line = lines[lineId];
    if (line == null) return false;
    final start = points[line.startPointId];
    final end = points[line.endPointId];
    if (start == null || end == null) return false;
    // On-device feedback (bug fix): a Polygon's own edge Line is two of its
    // vertices, both anchored to the same fixed center by their own
    // equal-radius Constraint. This gesture's ordinary rigid-body
    // translation (both endpoints by the same delta) can't generally keep
    // both on that circle - unlike a pure rotation about the center, a
    // straight-line translation of a chord almost never does - so it fights
    // the equal-radius/equal-length/angle chain and visibly breaks the
    // shape. Redirected to a single-vertex [beginPointDrag] instead - the
    // exact same circumradius-scaling gesture a vertex drag already is (see
    // its own doc comment), matching the user's own "think of a Polygon
    // edge/vertex drag as a scaling operation" framing. [updateGrabbedPosition]/
    // [dropGrabbedEntity] already dispatch on whichever of
    // [_draggingPointId]/[_draggingLineId] ends up set, so no other call
    // site needs to know this happened.
    if (_polygonForVertex(line.startPointId) != null) {
      return beginPointDrag(line.startPointId, originX: originX, originY: originY);
    }
    // Same redirect, same reasoning, for a Slot's own straight side (line1/
    // line2) - each endpoint belongs to a different end-cap Arc's own
    // Tangent/EqualRadius web, so a rigid-body chord translation fights
    // that the same way a Polygon edge's would.
    if (_intactSlotForPoint(line.startPointId) != null) {
      return beginPointDrag(line.startPointId, originX: originX, originY: originY);
    }
    // On-device feedback ("converted edges... all the converted lines are
    // completely mobile... should be locked"): mirrors [beginPointDrag]'s
    // own [_isPointDragLocked] refusal, checked against both endpoints -
    // a converted/external-reference Line has both locked by construction,
    // but this stays correct even for some future Line with only one.
    if (_isPointDragLocked(line.startPointId) || _isPointDragLocked(line.endPointId)) {
      return false;
    }
    // Phase 3 (3.2): mirrors [beginPointDrag]'s over-constrained refusal,
    // checked against both endpoints since either one being implicated is
    // enough to make the drag pointless.
    if (isPointForcedOverConstrained(line.startPointId) ||
        isPointForcedOverConstrained(line.endPointId)) {
      return false;
    }
    // Bug-fix round: mirrors [beginPointDrag]'s fully-pinned refusal.
    if (isPointPinned(line.startPointId) || isPointPinned(line.endPointId)) {
      return false;
    }
    _draggingLineId = lineId;
    _dragOriginCursorX = originX ?? cursorX;
    _dragOriginCursorY = originY ?? cursorY;
    _dragOriginLineStartX = start.x;
    _dragOriginLineStartY = start.y;
    _dragOriginLineEndX = end.x;
    _dragOriginLineEndY = end.y;
    _lastDragSolveAt = null;
    _dragReflowedPointIds.clear();
    _dragReference = {for (final entry in points.entries) entry.key: (entry.value.x, entry.value.y)};
    notifyListeners();
    return true;
  }

  /// [beginLineDrag]'s per-move update - both endpoints move by the same
  /// delta from where the drag started, applied to each endpoint's own
  /// origin position (same origin-relative math as [updatePointDrag], so
  /// the Line never "jumps" to be exactly under the cursor on the first
  /// move). PATCHes both endpoints immediately, same backend-is-truth
  /// tracking as [updatePointDrag] - including the same throttled mid-drag
  /// solve for every *other* Point (see [_maybeSolveDuringDrag]).
  Future<void> updateLineDrag(double x, double y) async {
    final lineId = _draggingLineId;
    final originCursorX = _dragOriginCursorX;
    final originCursorY = _dragOriginCursorY;
    final originStartX = _dragOriginLineStartX;
    final originStartY = _dragOriginLineStartY;
    final originEndX = _dragOriginLineEndX;
    final originEndY = _dragOriginLineEndY;
    if (lineId == null ||
        _sketchId == null ||
        originCursorX == null ||
        originCursorY == null ||
        originStartX == null ||
        originStartY == null ||
        originEndX == null ||
        originEndY == null) {
      return;
    }
    final line = lines[lineId];
    if (line == null) return;
    final dx = x - originCursorX;
    final dy = y - originCursorY;
    // Local-only drag - see [updatePointDrag]'s own doc comment for the
    // full "why" (round-trip elimination: this used to PATCH both
    // endpoints over the network, sequentially, awaited, on every single
    // frame - twice the round trips [updatePointDrag] itself had). Both
    // endpoints written straight into [points] with no network call, then
    // handed to [_trySolveDuringDragLocally] as both anchors at once,
    // mirroring [updatePointDrag]'s own single-Point call exactly.
    points[line.startPointId] = SketchPointView(id: line.startPointId, x: originStartX + dx, y: originStartY + dy);
    points[line.endPointId] = SketchPointView(id: line.endPointId, x: originEndX + dx, y: originEndY + dy);
    if (_trySolveDuringDragLocally([line.startPointId, line.endPointId])) {
      return;
    }
    // Fallback: same network PATCHes this method always used, but no
    // longer awaited before applying, fired concurrently rather than
    // sequentially now that neither has to wait on the other - see
    // [updatePointDrag]'s own fallback comment for the full "why" (round-
    // trip elimination, part 2) and for why flipping between local-only
    // and network-assisted frames mid-drag is safe. Both endpoints are
    // already exactly (originStartX+dx, originStartY+dy)/(originEndX+dx,
    // originEndY+dy) in [points] from the local-only attempt above (never
    // partially applied on a failed [_trySolveDuringDragLocally] call), so
    // there is nothing left to (re)write, only listeners to notify.
    notifyListeners();
    _maybeSolveDuringDrag(
      [line.startPointId, line.endPointId],
      () => _draggingLineId == lineId,
    );
    unawaited(_api.updatePoint(_sketchId!, line.startPointId, originStartX + dx, originStartY + dy).then((updated) {
      // Same stale-completion guard as [updatePointDrag]'s own reconcile
      // callback - see its doc comment.
      if (_draggingLineId != lineId) return;
      points[line.startPointId] = SketchPointView(id: updated.id, x: updated.x, y: updated.y);
      notifyListeners();
    }).catchError((Object error) {
      if (error is ApiException) {
        errorMessage = error.message;
        notifyListeners();
      }
    }));
    unawaited(_api.updatePoint(_sketchId!, line.endPointId, originEndX + dx, originEndY + dy).then((updated) {
      if (_draggingLineId != lineId) return;
      points[line.endPointId] = SketchPointView(id: updated.id, x: updated.x, y: updated.y);
      notifyListeners();
    }).catchError((Object error) {
      if (error is ApiException) {
        errorMessage = error.message;
        notifyListeners();
      }
    }));
  }

  /// Ends the current Line drag (if any) and re-solves from the dropped
  /// position - mirrors [endPointDrag], including auto-coincident snapping
  /// independently for each endpoint (dropping either end of a dragged Line
  /// onto an existing Point links them, same as a single dragged Point).
  Future<void> endLineDrag() async {
    final lineId = _draggingLineId;
    if (lineId == null) return;
    final line = lines[lineId];
    final originStartX = _dragOriginLineStartX!;
    final originStartY = _dragOriginLineStartY!;
    final originEndX = _dragOriginLineEndX!;
    final originEndY = _dragOriginLineEndY!;
    final droppedStart = line != null ? points[line.startPointId] : null;
    final droppedEnd = line != null ? points[line.endPointId] : null;
    _draggingLineId = null;
    _dragOriginCursorX = null;
    _dragOriginCursorY = null;
    _dragOriginLineStartX = null;
    _dragOriginLineStartY = null;
    _dragOriginLineEndX = null;
    _dragOriginLineEndY = null;
    if (line == null) return;
    await _runGuarded(() async {
      _pushUndo(() async {
        final restoredStart =
            await _api.updatePoint(_sketchId!, line.startPointId, originStartX, originStartY);
        points[line.startPointId] = SketchPointView(id: restoredStart.id, x: restoredStart.x, y: restoredStart.y);
        final restoredEnd = await _api.updatePoint(_sketchId!, line.endPointId, originEndX, originEndY);
        points[line.endPointId] = SketchPointView(id: restoredEnd.id, x: restoredEnd.x, y: restoredEnd.y);
      });
      if (droppedStart != null) {
        await _autoCoincideIfNear(line.startPointId, droppedStart.x, droppedStart.y);
      }
      if (droppedEnd != null) {
        await _autoCoincideIfNear(line.endPointId, droppedEnd.x, droppedEnd.y);
      }
      // Solver-drag-findings fix - mirrors [endPointDrag]'s own sync step.
      // The sync rides in the solve request as its wish (see [_takeDragWish]).
      // Both endpoints anchored - mirrors [endPointDrag]'s reasoning, applied
      // to the whole dropped Line rather than a single Point.
      await _solveAndTrackDof(
        anchorPointIds: [line.startPointId, line.endPointId],
        pointUpdates: _takeDragWish(),
      );
    });
  }

  /// Whether something is currently grabbed via the drag-mode gesture (a
  /// Point, a Line, a Constraint label, or a Text resize handle - see
  /// [beginTextResizeDrag]) - the canvas hides its crosshair cursor and
  /// highlights the grabbed entity while this is true, and a further tap
  /// drops whatever's grabbed (see sketch_canvas.dart's drag-mode tap
  /// dispatch) instead of trying to grab something new.
  bool get isEntityGrabbed =>
      _draggingPointId != null ||
      _draggingLineId != null ||
      _draggingLabelId != null ||
      _draggingTextResizeId != null;

  /// Feeds a cursor-position update to whichever entity is currently
  /// grabbed (a Point, a Line, or a Text resize handle - see
  /// [isEntityGrabbed]) - lets the canvas's cursor-movement code stay
  /// agnostic to which kind of grab is active. A no-op if nothing's
  /// grabbed. A dimension label follows the cursor through
  /// [dragLabelToPointer]; a relationship glyph's pixel offset is fed by
  /// the canvas directly via [updateLabelDrag] instead.
  Future<void> updateGrabbedPosition(double x, double y) async {
    if (_draggingLabelId != null) {
      if (labelUsesPlacement(_draggingLabelId!)) dragLabelToPointer(x, y);
      return;
    }
    if (_draggingPointId != null) return updatePointDrag(x, y);
    if (_draggingLineId != null) return updateLineDrag(x, y);
    if (_draggingTextResizeId != null) return updateTextResizeDrag(x, y);
  }

  /// Drops whichever entity is currently grabbed (Point, Line, Constraint
  /// label, or Text resize handle - see [isEntityGrabbed]), finalizing it
  /// the same way its own end-drag method would.
  ///
  /// Bug-fix: the label branch was missing entirely - dropGrabbedEntity
  /// was written before label dragging was unified into this same
  /// grab/drop gesture, and never got updated when that happened, so a
  /// tap meant to drop a grabbed label silently did nothing (neither
  /// _draggingPointId nor _draggingLineId was ever set for a label grab).
  /// isEntityGrabbed stayed true forever after, leaving the label
  /// permanently stuck grabbed with no way to drop it.
  Future<void> dropGrabbedEntity() async {
    if (_draggingPointId != null) return endPointDrag();
    if (_draggingLineId != null) return endLineDrag();
    if (_draggingLabelId != null) return endLabelDrag();
    if (_draggingTextResizeId != null) return endTextResizeDrag();
  }

  // --- Text resize/position handles -----------------------------------
  //
  // A selected Text has two handles on its box (`TextPreviewDto.box`, turned with the text). The one at the box's centre stands for
  // moving it: a drag there is the ordinary [beginPointDrag] of its anchor Point. The one at the top right corner, as the text reads,
  // sets `size`. Resizing keeps the anchor where it is. The server lays the letters out, too slow for every frame of a drag, so while
  // one is live the outline it started from is simply scaled about the anchor, and only the drop is saved.

  String? _draggingTextResizeId;
  double? _resizeOriginCursorX;
  double? _resizeOriginCursorY;
  double? _resizeBaseSize;
  SketchTextOutline? _resizeBaseOutline;

  /// Multiplier applied to the size and the outline while a resize drag is live - 1.0 when nothing is being resized.
  double get textResizeLiveScale => _resizeLiveScale;
  double _resizeLiveScale = 1.0;

  /// A drag cannot shrink a Text to nothing, or past the server's limits on `size`.
  static const double _minTextResizeScale = 0.05;
  static const double _minTextSize = 0.001;
  static const double _maxTextSize = 100000;

  /// What [text] looks like now: scaled while being resized, else as the bar's preview has it, else as saved.
  SketchTextOutline? _shownTextOutline(SketchTextView text) {
    if (_draggingTextResizeId == text.id) {
      final scale = _resizeLiveScale;
      return _resizeBaseOutline!.map((p) => (p.$1 * scale, p.$2 * scale));
    }
    return _showsTextDraft(text) ? _textDraftOutline : text.outline;
  }

  bool _showsTextDraft(SketchTextView text) =>
      _textDraftOutline != null && _textDraftId == text.id && text.fields == _textDraftOutlineSaved;

  /// The corners of [text]'s box in sketch space (bottom left, bottom right, top right, top left as it reads), or null before the
  /// server has answered. The handles, the box drawn around a selected Text and its snap targets all come from here.
  List<(double, double)>? textBox(SketchTextView text) {
    final outline = _shownTextOutline(text);
    final anchor = points[text.anchorPointId];
    if (outline == null || outline.box.length != 4 || anchor == null) return null;
    return [for (final p in outline.box) (p.$1 + anchor.x, p.$2 + anchor.y)];
  }

  /// Where the position handle sits: the middle of the box.
  ({double x, double y})? textCenterHandle(SketchTextView text) {
    final box = textBox(text);
    if (box == null) return null;
    return (x: (box[0].$1 + box[2].$1) / 2, y: (box[0].$2 + box[2].$2) / 2);
  }

  /// Where the resize handle sits: the box's top right corner as the text reads.
  ({double x, double y})? textResizeHandle(SketchTextView text) {
    final box = textBox(text);
    if (box == null) return null;
    return (x: box[2].$1, y: box[2].$2);
  }

  /// Finds a Text resize handle at ([x], [y]) - checked by both canvases
  /// *before* [dragGrabTargetAt] (see that method's own doc comment for
  /// why: this handle sits outside the glyph fill [_entityAt]'s hit-test
  /// only ever checks, so it would never otherwise be reachable). Only
  /// ever looks at the *currently selected* Text (mirrors why the handle
  /// is only ever drawn for that one Text in the first place - see
  /// sketch_canvas.dart/sketch_geometry_3d.dart's own rendering), not
  /// every Text in the sketch.
  String? textResizeHandleGrabTargetAt(double x, double y, double radius) {
    if (_mode != SketchMode.select) return null;
    final selected = selection;
    if (selected == null || selected.kind != SelectionKind.text) return null;
    final text = texts[selected.id];
    if (text == null) return null;
    final handle = textResizeHandle(text);
    if (handle == null) return null;
    final distSq = math.pow(x - handle.x, 2) + math.pow(y - handle.y, 2);
    return distSq <= radius * radius ? text.id : null;
  }

  /// Starts a Text resize-handle drag - see the section doc comment above
  /// for why this is its own mechanism rather than reusing
  /// [beginPointDrag]. Refuses while another drag is already active
  /// (mirrors [beginPointDrag]'s own single-drag-at-a-time invariant).
  bool beginTextResizeDrag(String textId, double cursorX, double cursorY) {
    if (_mode != SketchMode.select || isEntityGrabbed) return false;
    final text = texts[textId];
    final outline = text == null ? null : _shownTextOutline(text);
    if (text == null || points[text.anchorPointId] == null || outline == null || outline.box.length != 4) return false;
    _resizeBaseSize = _showsTextDraft(text) ? _textDraftOutlineFields!.size : text.size;
    _resizeBaseOutline = outline;
    _resizeOriginCursorX = cursorX;
    _resizeOriginCursorY = cursorY;
    _resizeLiveScale = 1.0;
    _draggingTextResizeId = textId;
    notifyListeners();
    return true;
  }

  /// Sets [_resizeLiveScale] from how far the cursor is from the anchor, relative to where it started. Where the handle is at or
  /// near the anchor itself (right aligned, anchored at the top) that says nothing, so the cursor's movement along the box's
  /// diagonal is taken instead: outwards is bigger. No request is made, so this can run on every pointer move.
  void updateTextResizeDrag(double x, double y) {
    final outline = _resizeBaseOutline;
    final anchor = points[texts[_draggingTextResizeId]?.anchorPointId];
    if (outline == null || anchor == null) return;
    final corner = Offset(outline.box[2].$1, outline.box[2].$2);
    final diagonal = corner - Offset(outline.box[0].$1, outline.box[0].$2);
    if (diagonal.distance < 1e-9) return;
    final from = Offset(_resizeOriginCursorX! - anchor.x, _resizeOriginCursorY! - anchor.y);
    final to = Offset(x - anchor.x, y - anchor.y);
    final double scale;
    if (corner.distance >= diagonal.distance / 4 && from.distance > 1e-9) {
      scale = to.distance / from.distance;
    } else {
      final moved = to - from;
      scale = 1 + (moved.dx * diagonal.dx + moved.dy * diagonal.dy) / diagonal.distanceSquared;
    }
    final base = _resizeBaseSize!;
    _resizeLiveScale = scale.clamp(
      math.max(_minTextResizeScale, _minTextSize / base),
      math.max(_minTextResizeScale, math.min(1000.0, _maxTextSize / base)),
    );
    notifyListeners();
  }

  /// Saves the size a resize drag ended at, as one undo step.
  Future<void> endTextResizeDrag() async {
    final textId = _draggingTextResizeId;
    final baseSize = _resizeBaseSize;
    final scale = _resizeLiveScale;
    _draggingTextResizeId = null;
    _resizeOriginCursorX = null;
    _resizeOriginCursorY = null;
    _resizeBaseSize = null;
    _resizeBaseOutline = null;
    _resizeLiveScale = 1.0;
    final text = texts[textId];
    // A drag that ended where it started is no edit.
    if (text == null || baseSize == null || _sketchId == null || (scale - 1.0).abs() < 1e-6) {
      notifyListeners();
      return;
    }
    await _runGuarded(() async {
      final updated = await _api.updateText(_sketchId!, text.id, changes: {'size': baseSize * scale});
      _pushUndo(() async => _putText(await _api.updateText(_sketchId!, text.id, changes: {'size': text.size})));
      await _putText(updated);
    });
  }

  /// Stage 15 item 2: per-Constraint screen-pixel offset from its default painted label position, for the relationship glyphs only
  /// (V/H, parallel/perpendicular/equal/collinear, coincident...). A purely client-side display tweak (no backend call), so it
  /// survives a sketch refresh but not a fresh [ensureSketch]/[adoptSketch]. A dimension does not use it: its position is a saved
  /// [DimensionLabelPlacement] in sketch units (see [labelPlacementFor]).
  final Map<String, Offset> _labelOffsets = {};

  /// [constraintId]'s current user-applied offset, or [Offset.zero] if it
  /// has never been dragged - read by the painter to place the label and
  /// by [dimensionLabelAt] (sketch_canvas.dart) to hit-test against where
  /// the label actually is, not just its un-offset default anchor.
  Offset labelOffsetFor(String constraintId) => _labelOffsets[constraintId] ?? Offset.zero;

  /// The flat canvas's `ViewTransform.pixelsPerUnit` at the last [updateLabelDrag] of [constraintId]'s glyph, read by [labelOffsetForZoom]
  /// to rescale its pixel offset when the view zooms ("when zooming in and out, the labels should not move relative to the geometry").
  final Map<String, double> _labelOffsetZoomReference = {};

  /// [labelOffsetFor]'s own zoom-corrected sibling for the flat 2D canvas -
  /// see [_labelOffsetZoomReference]'s own doc comment. Falls back to the
  /// raw, unscaled offset when [constraintId] has no recorded zoom
  /// reference yet (never dragged, or dragged before this fix shipped).
  Offset labelOffsetForZoom(String constraintId, double currentPixelsPerUnit) {
    final raw = labelOffsetFor(constraintId);
    final reference = _labelOffsetZoomReference[constraintId];
    if (reference == null || reference < 1e-9) return raw;
    return raw * (currentPixelsPerUnit / reference);
  }

  /// Where the user put each dimension's label, in sketch units - the same in the flat canvas and the 3D sketch view, and saved on the
  /// backend with the sketch (`PUT .../constraints/{id}/label`, written once when a drag ends). An entry means "the user placed this
  /// one"; no entry means the default place each view draws. See [DimensionLabelPlacement] for what each field means per kind and
  /// [LabelDragResolver] for how a pointer position becomes one. Not undoable.
  final Map<String, DimensionLabelPlacement> _labelPlacements = {};

  /// [constraintId]'s saved placement, or null when the user has never moved its label.
  DimensionLabelPlacement? labelPlacementFor(String constraintId) => _labelPlacements[constraintId];

  /// Sets (or, with null, clears) [constraintId]'s placement without a drag or a backend write - for tests and for state restored from
  /// somewhere other than the constraint list.
  @visibleForTesting
  void setLabelPlacementForTesting(String constraintId, DimensionLabelPlacement? placement) {
    if (placement == null || placement.isEmpty) {
      _labelPlacements.remove(constraintId);
    } else {
      _labelPlacements[constraintId] = placement;
    }
    notifyListeners();
  }

  /// Placements still being written to the backend (or queued behind a write): a refresh that lands meanwhile must not put an older
  /// copy over them.
  final Set<String> _labelWritesInFlight = {};
  final Set<String> _labelWritesQueued = {};

  /// Takes the placements the backend sent with [fetched], leaving alone any being dragged or written right now, and drops those of
  /// constraints that no longer exist. A constraint the backend holds no placement for (or an older server that sends none) keeps
  /// whatever this session set.
  void _absorbLabelPlacements(Iterable<ConstraintDto> fetched) {
    final ids = <String>{};
    for (final constraint in fetched) {
      ids.add(constraint.id);
      final label = constraint.label;
      if (label == null) continue;
      if (constraint.id == _draggingLabelId || _labelWritesInFlight.contains(constraint.id)) continue;
      _labelPlacements[constraint.id] = label;
    }
    _labelPlacements.removeWhere((id, _) => !ids.contains(id));
  }

  String? _draggingLabelId;

  /// Sketch-unit vector from the pointer to the dragged label's centre at the moment it was grabbed, so the label keeps its place under
  /// the pointer instead of jumping to it. Zero for a label grabbed with the cursor exactly on it.
  (double, double) _labelGrabOffset = (0.0, 0.0);

  /// The Constraint label currently being live-dragged via [beginLabelDrag],
  /// or null if no label drag is in progress - mirrors [draggingPointId]/
  /// [draggingLineId]; all three are mutually exclusive (see
  /// [beginPointDrag]/[beginLineDrag]/[beginLabelDrag]'s guards). Uses the
  /// same tap-grab/swipe/tap-drop gesture as Point/Line grabbing (see
  /// sketch_canvas.dart's `_handleDragModeTap`), and for a mouse the same
  /// press-drag-release.
  String? get draggingLabelId => _draggingLabelId;

  /// Whether [constraintId]'s label is a dimension whose position is a [DimensionLabelPlacement] (a distance, radius, diameter,
  /// line-distance, point-line distance or angle). The other labels are relationship glyphs (V, H, parallel...), which keep their
  /// session-only pixel offset ([labelOffsetFor]).
  bool labelUsesPlacement(String constraintId) => _labelDragGeometry(constraintId) != null;

  /// Starts a live drag of [constraintId]'s label - false (no-op) if a
  /// Point or Line drag is already active. Never touches the backend until
  /// [endLabelDrag], so there's no busy/sketch-id guard to fail on.
  ///
  /// [grabOffset] is the sketch-unit vector from the pointer to the label's centre; pass it so a label grabbed off-centre does not jump
  /// (a view works it out from where it drew the label). Dimensions only; a glyph is moved by [updateLabelDrag] pixel deltas.
  ///
  /// P44c: notifies listeners - [PartViewport.isDraggingConstraintLabel] is a widget prop, and a prop only updates when its owning
  /// `AnimatedBuilder` rebuilds, which only happens on [notifyListeners].
  bool beginLabelDrag(String constraintId, {(double, double)? grabOffset}) {
    if (_draggingPointId != null || _draggingLineId != null) return false;
    // W1: a linked offset's label has no saved placement on the backend yet, so it is not dragged (it stays at its first member).
    if (isOffsetGroupId(constraintId)) return false;
    _draggingLabelId = constraintId;
    _labelGrabOffset = grabOffset ?? (0.0, 0.0);
    notifyListeners();
    return true;
  }

  /// The one drag routine for a dimension label, mouse or touch, flat canvas or 3D view: the pointer (the cursor, in sketch units)
  /// goes in, the placement for the dragged dimension comes out via [LabelDragResolver]. A no-op unless a dimension label is grabbed.
  void dragLabelToPointer(double x, double y) {
    final id = _draggingLabelId;
    if (id == null) return;
    final geometry = _labelDragGeometry(id);
    if (geometry == null) return;
    final p = (x + _labelGrabOffset.$1, y + _labelGrabOffset.$2);
    final resolved = geometry(p);
    if (resolved == null) return;
    // A kind that fills only some fields (the angle's along when the rays coincide) keeps the others it already had.
    final previous = _labelPlacements[id];
    _labelPlacements[id] = DimensionLabelPlacement(
      offset: resolved.offset ?? previous?.offset,
      along: resolved.along ?? previous?.along,
      angle: resolved.angle ?? previous?.angle,
      leg: resolved.leg ?? previous?.leg,
      radius: resolved.radius ?? previous?.radius,
    );
    notifyListeners();
  }

  /// The resolver call for [constraintId]'s dimension, with that dimension's current geometry bound in; null for a glyph, a hidden
  /// dimension or one whose geometry is missing.
  DimensionLabelPlacement? Function((double, double) p)? _labelDragGeometry(String constraintId) {
    final constraint = constraints[constraintId];
    switch (constraint) {
      case DistanceConstraintDto c:
        if (isCardinalAxisConstraint(c) || c.provisional) return null;
        if (isRadiusDistanceConstraint(c)) {
          final center = points[c.pointAId];
          final rim = points[c.pointBId];
          if (center == null || rim == null) return null;
          return (p) => LabelDragResolver.radial(center: (center.x, center.y), rim: (rim.x, rim.y), radius: c.distance, p: p);
        }
        final ellipseAxis = ellipseAxisForDistanceConstraint(c);
        final a = points[ellipseAxis?.$1 ?? c.pointAId];
        final b = points[ellipseAxis?.$2 ?? c.pointBId];
        if (a == null || b == null) return null;
        return (p) => LabelDragResolver.linear(a: (a.x, a.y), b: (b.x, b.y), orientation: c.orientation, p: p);
      case PointLineDistanceConstraintDto c:
        final foot = pointLineFootFor(c);
        final point = points[c.pointId];
        if (foot == null || point == null) return null;
        return (p) => LabelDragResolver.linear(a: (point.x, point.y), b: foot, p: p);
      case LineDistanceConstraintDto c:
        final line1 = lines[c.line1Id];
        final line2 = lines[c.line2Id];
        if (line1 == null || line2 == null) return null;
        final line1Start = points[line1.startPointId];
        final line1End = points[line1.endPointId];
        final line2Start = points[line2.startPointId];
        if (line1Start == null || line1End == null || line2Start == null) return null;
        return (p) => LabelDragResolver.lineDistance(
              line1Start: (line1Start.x, line1Start.y),
              line1End: (line1End.x, line1End.y),
              line2Start: (line2Start.x, line2Start.y),
              p: p,
            );
      case AngleConstraintDto c:
        if (isImplicitPolygonEdgeTie(c.line1Id, c.line2Id)) return null;
        final line1 = lines[c.line1Id];
        final line2 = lines[c.line2Id];
        if (line1 == null || line2 == null) return null;
        final line1Start = points[line1.startPointId];
        final line1End = points[line1.endPointId];
        final line2Start = points[line2.startPointId];
        final line2End = points[line2.endPointId];
        if (line1Start == null || line1End == null || line2Start == null || line2End == null) return null;
        return (p) => LabelDragResolver.angle(
              line1Start: (line1Start.x, line1Start.y),
              line1End: (line1End.x, line1End.y),
              line2Start: (line2Start.x, line2Start.y),
              line2End: (line2End.x, line2End.y),
              p: p,
              valueDegrees: c.angleDegrees,
              quadrant: c.quadrant,
            );
      case final ConstraintDto c when isLaidOutDimension(c):
        if (dimensionLayout(c, _pointAt, null) == null) return null;
        return (p) => dimensionPlacementAt(c, _pointAt, p);
      default:
        return null;
    }
  }

  /// The foot of the perpendicular from [c]'s point onto its line's infinite extension, in sketch units.
  (double, double)? pointLineFootFor(PointLineDistanceConstraintDto c) {
    final point = points[c.pointId];
    final line = lines[c.lineId];
    if (point == null || line == null) return null;
    final start = points[line.startPointId];
    final end = points[line.endPointId];
    if (start == null || end == null) return null;
    final dx = end.x - start.x;
    final dy = end.y - start.y;
    final lengthSquared = dx * dx + dy * dy;
    if (lengthSquared < 1e-18) return (start.x, start.y);
    final t = ((point.x - start.x) * dx + (point.y - start.y) * dy) / lengthSquared;
    return (start.x + t * dx, start.y + t * dy);
  }

  /// Live-updates a relationship glyph's pixel offset by [canvasDelta] (screen pixels, a raw [PointerMoveEvent.delta]); accumulates.
  /// Dimensions do not use this - see [dragLabelToPointer].
  ///
  /// [pixelsPerUnit] is the flat canvas's current `ViewTransform.pixelsPerUnit`, recorded so [labelOffsetForZoom] can rescale the offset
  /// when the view zooms.
  void updateLabelDrag(Offset canvasDelta, [double? pixelsPerUnit]) {
    final id = _draggingLabelId;
    if (id == null) return;
    _labelOffsets[id] = labelOffsetFor(id) + canvasDelta;
    if (pixelsPerUnit != null) _labelOffsetZoomReference[id] = pixelsPerUnit;
    notifyListeners();
  }

  /// Ends the current label drag (if any). The label stays where it was dropped; a dimension's placement is saved to the backend now
  /// (once per drag, not per move).
  ///
  /// P44c: mirrors [beginLabelDrag]'s own notifyListeners fix - without it, [PartViewport.isDraggingConstraintLabel] would stay stuck
  /// true after a drop, misrouting the very next cursor move as a further label drag.
  void endLabelDrag() {
    final id = _draggingLabelId;
    _draggingLabelId = null;
    _labelGrabOffset = (0.0, 0.0);
    notifyListeners();
    if (id != null && _labelPlacements.containsKey(id)) unawaited(_saveLabelPlacement(id));
  }

  /// Writes [constraintId]'s placement to the backend. One write at a time per label: a label moved again while its last write is still
  /// out is written once more when that one finishes, with the latest placement. A failure (an older server with no such route, a lost
  /// connection) leaves the placement in this session and sets [errorMessage]; it does not touch the sketch.
  Future<void> _saveLabelPlacement(String constraintId) async {
    final sketchId = _sketchId;
    if (sketchId == null) return;
    if (!_labelWritesInFlight.add(constraintId)) {
      _labelWritesQueued.add(constraintId);
      return;
    }
    try {
      do {
        _labelWritesQueued.remove(constraintId);
        final placement = _labelPlacements[constraintId];
        if (placement == null || !constraints.containsKey(constraintId)) break;
        await _api.putConstraintLabel(sketchId, constraintId, placement);
      } while (_labelWritesQueued.contains(constraintId));
    } on ApiException catch (e) {
      _labelWritesQueued.remove(constraintId);
      errorMessage = 'Could not save the dimension position: ${e.message}';
      notifyListeners();
    } finally {
      _labelWritesInFlight.remove(constraintId);
    }
  }

  /// How the user reads each dimension, by constraint id: "radius" / "diameter" for a circle's, arc's or polygon's size, "semi" / "full" for an ellipse
  /// axis (parity follow-ups F4, decision 10). The constraint always stores the *radius* (or the semi-axis) whichever way it is read - a confirmed
  /// diameter ghost is halved before it is sent ([confirmGhostValue]'s `distanceValue`) and a full axis is shown as twice the stored value - so this is
  /// purely how the value is labelled on the canvas and typed in the ribbon's editor. It is saved with the dimension's label record on the backend
  /// (`PUT .../constraints/{id}/label` with `show`, [SketchApiClient.putConstraintShow]) and read back with the constraint list, so a reload, the other
  /// app and a live session show the dimension the same way. No entry means the default: radius for a circle, the full axis for an ellipse (what the
  /// canvas has always drawn).
  final Map<String, String> _dimensionShow = {};

  /// Writes of [_dimensionShow] still out (or queued behind one): a refresh that lands meanwhile must not put an older choice over them.
  final Set<String> _showWritesInFlight = {};
  final Set<String> _showWritesQueued = {};

  bool showsDiameterFor(String constraintId) => _dimensionShow[constraintId] == 'diameter';

  /// Whether the ellipse axis dimension [constraintId] reads as the full axis (tip to tip, twice the stored value: the default) rather than the semi-axis
  /// (centre to tip, the stored value).
  bool showsFullAxisFor(String constraintId) => _dimensionShow[constraintId] != 'semi';

  /// Flips [constraintId]'s R/⌀ display mode and saves the choice - only meaningful for a [circleForDistanceConstraint]-eligible dimension, but harmless
  /// to call for any id since [SketchRibbon] only ever offers this action while such a dimension is selected.
  void toggleRadiusDiameterDisplay(String constraintId) {
    _chooseShow(constraintId, showsDiameterFor(constraintId) ? 'radius' : 'diameter');
    notifyListeners();
  }

  /// Flips an ellipse axis dimension between the full axis and the semi-axis and saves the choice (F4, C4).
  void toggleAxisDisplay(String constraintId) {
    _chooseShow(constraintId, showsFullAxisFor(constraintId) ? 'semi' : 'full');
    notifyListeners();
  }

  /// Sets [constraintId]'s choice and writes it to the backend unless it is the same as before (the defaults, "radius" and "full", are not written for a
  /// dimension that never had another choice).
  void _chooseShow(String constraintId, String show) {
    final previous = _dimensionShow[constraintId];
    _dimensionShow[constraintId] = show;
    final isDefault = show == 'radius' || show == 'full';
    if (previous == show || (previous == null && isDefault)) return;
    unawaited(_saveShow(constraintId));
  }

  Future<void> _saveShow(String constraintId) async {
    final sketchId = _sketchId;
    if (sketchId == null) return;
    if (!_showWritesInFlight.add(constraintId)) {
      _showWritesQueued.add(constraintId);
      return;
    }
    try {
      do {
        _showWritesQueued.remove(constraintId);
        final show = _dimensionShow[constraintId];
        if (show == null || !constraints.containsKey(constraintId)) break;
        await _api.putConstraintShow(sketchId, constraintId, show);
      } while (_showWritesQueued.contains(constraintId));
    } on ApiException catch (e) {
      _showWritesQueued.remove(constraintId);
      errorMessage = 'Could not save how the dimension is shown: ${e.message}';
      notifyListeners();
    } finally {
      _showWritesInFlight.remove(constraintId);
    }
  }

  /// Takes the choices the backend sent with [fetched] (noted by [SketchApiClient.showOf]), leaving alone one being written right now, and drops those of
  /// constraints that no longer exist. A constraint the backend holds no choice for (or an older server that sends none) keeps whatever this session set.
  void _absorbShows(Iterable<ConstraintDto> fetched) {
    final ids = <String>{};
    for (final constraint in fetched) {
      ids.add(constraint.id);
      final show = _api.showOf(constraint.id);
      if (show == null || _showWritesInFlight.contains(constraint.id)) continue;
      _dimensionShow[constraint.id] = show;
    }
    _dimensionShow.removeWhere((id, _) => !ids.contains(id));
  }

  /// The factor between an editable dimension's stored value and the value it is shown (and typed) as: 2 while a radius / diameter dimension reads as
  /// the diameter or an ellipse axis reads as the full axis, else 1. The ribbon's value editor shows `stored * factor` and stores `typed / factor`, so
  /// "show full, edit 80" stores 40 (F4, C4).
  double displayFactorFor(String constraintId) {
    final c = constraints[constraintId];
    if (c is! DistanceConstraintDto) return 1.0;
    if (isRadiusDistanceConstraint(c)) return showsDiameterFor(constraintId) ? 2.0 : 1.0;
    if (ellipseAxisForDistanceConstraint(c) != null) return showsFullAxisFor(constraintId) ? 2.0 : 1.0;
    return 1.0;
  }

  /// The selected single dimension's id when it is an ellipse axis (drives the ribbon's "Show full axis" / "Show semi-axis" toggle), else null.
  String? get selectedEllipseAxisConstraintId {
    if (_selectionSet.length != 1 || _selectionSet.first.kind != SelectionKind.constraint) return null;
    final id = _selectionSet.first.id;
    final constraint = constraints[id];
    return constraint is DistanceConstraintDto && ellipseAxisForDistanceConstraint(constraint) != null ? id : null;
  }

  /// The Circle a [DistanceConstraintDto] measures the radius/diameter of -
  /// true exactly when [c]'s point pair matches some Circle's own
  /// centerPointId/radiusPointId (however that DistanceConstraint was
  /// created - not just via the radius/diameter ghost flow), or null for
  /// an ordinary two-point linear/horizontal/vertical dimension. Used by
  /// [SketchCanvas] to route rendering to the radial leader instead of the
  /// generic two-point layout, and by [SketchRibbon] to gate the Radius/
  /// Diameter toggle.
  SketchCircleView? circleForDistanceConstraint(DistanceConstraintDto c) {
    for (final circle in circles.values) {
      if (circle.centerPointId == c.pointAId && circle.radiusPointId == c.pointBId) {
        return circle;
      }
    }
    return null;
  }

  /// The Arc a [DistanceConstraintDto] measures the radius of - mirrors
  /// [circleForDistanceConstraint] for the Arc case (center-start; the end
  /// Point is tied via EqualRadiusConstraint instead, see the backend's
  /// `app.sketch.models.Arc` docstring, so it's never reachable through this
  /// path). Used by [_SketchPainter]'s radius/diameter leader to know
  /// whether/how to dashed-arc-extend past the Arc's own drawn sweep.
  SketchArcView? arcForDistanceConstraint(DistanceConstraintDto c) {
    for (final arc in arcs.values) {
      if (arc.centerPointId == c.pointAId &&
          (arc.startPointId == c.pointBId || arc.endPointId == c.pointBId)) {
        return arc;
      }
    }
    return null;
  }

  /// The Polygon a [DistanceConstraintDto] measures the circumradius of -
  /// mirrors [circleForDistanceConstraint]/[arcForDistanceConstraint] for
  /// the Polygon case (center to vertex 0; every other vertex is tied via
  /// EqualRadiusConstraint instead - see `Polygon`'s own backend docstring -
  /// so it's never reachable through this path). Unlike an Ellipse's axes
  /// (deliberately excluded - see [ellipseAxisForDistanceConstraint]'s own
  /// doc comment), a regular Polygon *does* have one uniform radius by
  /// construction, so it renders/hit-tests as a radial leader exactly like
  /// a Circle/Arc, not an ordinary two-point dimension - see
  /// [isRadiusDistanceConstraint]. Also the fix for "is something hiding" -
  /// once confirmed, this constraint used to fall through to a generic
  /// linear dimension between the center Point and vertex 0 (an internal
  /// line with no drawn edge), easy to miss/misread as clutter rather than
  /// "the whole shape's size is now locked".
  SketchPolygonView? polygonForDistanceConstraint(DistanceConstraintDto c) {
    for (final polygon in polygons.values) {
      if (polygon.vertexPointIds.isNotEmpty &&
          polygon.centerPointId == c.pointAId &&
          polygon.vertexPointIds[0] == c.pointBId) {
        return polygon;
      }
    }
    return null;
  }

  /// The Ellipse axis (major or minor) a [DistanceConstraintDto] measures
  /// the centre-to-tip semi-length of - `(negPointId, posPointId)`, the
  /// axis's two real tip Points - or null for a constraint unrelated to any
  /// Ellipse. Technical-drawing-norms pass: an Ellipse has no uniform
  /// "radius" the way a Circle/Arc does, so its axes are no longer
  /// [isRadiusDistanceConstraint]-classified at all - each instead renders
  /// as an ordinary tip-to-tip length dimension (see [_SketchPainter.
  /// _paintDistanceDimension]), with the displayed value doubled from the
  /// underlying (still centre-based, semi-axis) constraint's own [c].distance
  /// - the same "double the stored value for display" trick a Circle's
  /// diameter display already uses, just applied to a straight dimension
  /// instead of a radial one. The underlying DistanceConstraint itself is
  /// unchanged (still centre-to-tip, still what the ghost-drag editor
  /// PATCHes) - this only changes how a *confirmed* axis constraint renders.
  (String, String)? ellipseAxisForDistanceConstraint(DistanceConstraintDto c) {
    for (final ellipse in ellipses.values) {
      if (ellipse.centerPointId != c.pointAId) continue;
      final full = showsFullAxisFor(c.id);
      // F4 / C4: the full axis runs tip to tip; the semi-axis runs from the centre to the tip (the stored value).
      if (ellipse.majorPointId == c.pointBId) {
        return (full ? ellipse.majorPointNegId : ellipse.centerPointId, ellipse.majorPointId);
      }
      if (ellipse.minorPointId == c.pointBId) {
        return (full ? ellipse.minorPointNegId : ellipse.centerPointId, ellipse.minorPointId);
      }
    }
    return null;
  }

  /// The value an ellipse axis dimension [c] shows: twice the stored semi-axis while it reads as the full axis, the stored value as the semi-axis (F4, C4).
  double ellipseAxisDisplayValue(DistanceConstraintDto c) => showsFullAxisFor(c.id) ? c.distance * 2 : c.distance;

  /// Whether [c] measures the radius of a Circle, an Arc, or a Polygon's
  /// circumradius - [circleForDistanceConstraint]/[arcForDistanceConstraint]/
  /// [polygonForDistanceConstraint] recognize each case. An Ellipse's axes
  /// are deliberately excluded (see [ellipseAxisForDistanceConstraint]'s
  /// own doc comment) - used wherever rendering/hit-testing/the ribbon needs
  /// to know "is this a radial leader-style dimension" without caring which
  /// shape it belongs to.
  bool isRadiusDistanceConstraint(DistanceConstraintDto c) {
    return circleForDistanceConstraint(c) != null ||
        arcForDistanceConstraint(c) != null ||
        polygonForDistanceConstraint(c) != null;
  }

  /// Whether [c] is one of a Circle's cardinal-point axis-alignment
  /// constraints (see `app.sketch.models.Sketch._add_cardinal_points`) - a
  /// zero-value DistanceConstraint from the circle's centre to one of its
  /// north/east/south/west Points, pinning that point onto the horizontal or
  /// vertical axis through the centre. These exist purely as solver plumbing
  /// (so the cardinal points stay draggable-yet-locked-to-the-circle) and
  /// were never meant to be user-visible dimensions - always zero, always
  /// redundant with the circle's own radius, showing "0.00" on the canvas
  /// would just be distracting. Used by [_SketchPainter]/[_paintDimensionOverlays]
  /// and [_constraintLabelCenter] to skip these entirely (no render, no hit
  /// test), unlike [isRadiusDistanceConstraint]'s constraints which render as
  /// radial leaders.
  ///
  /// The centre-point circle tool's own mode (see [circleForDistanceConstraint]'s
  /// own doc comment) makes [c].distance load-bearing here, not just the
  /// point pair: that mode's radius point *is* the north cardinal point, so
  /// centre->north carries two distinct DistanceConstraints - the real,
  /// user-facing radius one (never hidden, whatever its value) and this
  /// method's own always-zero axis pin - both sharing the exact same point
  /// pair, indistinguishable by id alone since a Circle's own
  /// `cardinal_constraint_ids` are never sent to the client (see the
  /// backend's `CircleResponse`). Requiring [c].distance to be (near) zero
  /// is what tells them apart.
  bool isCardinalAxisConstraint(DistanceConstraintDto c) {
    if (c.distance.abs() > 1e-9) return false;
    for (final circle in circles.values) {
      if (circle.centerPointId == c.pointAId && circle.cardinalPointIds.contains(c.pointBId)) {
        return true;
      }
    }
    return false;
  }

  /// Whether [lineAId]/[lineBId] are both edges - or both radial
  /// construction Lines - of the *same* still-existing Polygon - the on-
  /// device feedback fix for the auto-created angle/equal-length ties
  /// (`add_polygon`'s own `angle_constraint_ids`, and an earlier design's
  /// now-removed `equal_length_constraint_ids`) rendering a "45.0°"/"="
  /// label at every vertex the instant a Polygon is placed: they're
  /// implicit structure (the shape wouldn't be a regular Polygon without
  /// them), not a user-facing dimension, the same way
  /// [isCardinalAxisConstraint]'s zero-value ties are already never shown.
  /// Identified by line membership (both Lines found in the same Polygon's
  /// own [SketchPolygonView.lineIds] *or* both in its own
  /// [SketchPolygonView.radialLineIds] - never one of each, since an
  /// AngleConstraint here always pairs two radial Lines, never an edge
  /// with a radial Line) rather than a stored id, matching how
  /// [circleForDistanceConstraint]/[arcForDistanceConstraint] already
  /// identify "mine" by Point/Line membership instead of the API exposing
  /// raw constraint ids.
  ///
  /// Deliberately forward-looking: a Polygon's own `delete_polygon`
  /// currently cascades every one of its Lines/Constraints away together
  /// (so this "hide" state and a "broken, no longer whole" state can't
  /// actually diverge *yet*), but a future trim/extend tool that shortens
  /// or removes just one edge Line without deleting the whole Polygon would
  /// leave its remaining implicit ties referencing a Line no longer in
  /// [SketchPolygonView.lineIds] - at that point this returns false again,
  /// and the label reappears as real, no-longer-implicit information the
  /// user needs to see (the shape isn't a regular Polygon anymore).
  bool isImplicitPolygonEdgeTie(String lineAId, String lineBId) {
    for (final polygon in polygons.values) {
      if (polygon.lineIds.contains(lineAId) && polygon.lineIds.contains(lineBId)) {
        return true;
      }
      if (polygon.radialLineIds.contains(lineAId) && polygon.radialLineIds.contains(lineBId)) {
        return true;
      }
    }
    return false;
  }

  /// Whether [lineAId]/[lineBId] are an Ellipse's own major/minor axis
  /// construction Lines (`add_ellipse`'s own auto-created
  /// `PerpendicularConstraint`, tying them together so both axes stay
  /// perpendicular under drag) - on-device feedback ("the perpendicular
  /// constraint on the major and minor axes in an ellipse is implicit of
  /// the form of an ellipse so it shouldn't be visible"), the exact same
  /// reasoning [isImplicitPolygonEdgeTie]/[isCardinalAxisConstraint] already
  /// established for other backend-auto-created "plumbing" constraints: an
  /// Ellipse's own two axes wouldn't be an ellipse at all without being
  /// perpendicular, so this isn't a real user-facing constraint to show or
  /// let the user delete. Identified by Line membership (both axis Lines
  /// found on the same Ellipse) rather than a stored id - the backend's own
  /// `Ellipse.perpendicular_constraint_id` isn't sent to the client at all
  /// (see `EllipseResponse`), matching how [isImplicitPolygonEdgeTie] is
  /// itself identified by Line membership instead.
  bool isImplicitEllipseAxisPerpendicular(String lineAId, String lineBId) {
    for (final ellipse in ellipses.values) {
      final axisIds = {ellipse.majorAxisLineId, ellipse.minorAxisLineId};
      if (axisIds.contains(lineAId) && axisIds.contains(lineBId)) {
        return true;
      }
    }
    return false;
  }

  /// Whether [c] is an `EqualRadiusConstraint` a shape tool auto-created
  /// internally, never one the user created via the "Equal radius" flyout
  /// button - the same "hide implicit structure" reasoning
  /// [isImplicitPolygonEdgeTie]/[isImplicitEllipseAxisPerpendicular] already
  /// established. Three internal shapes: an Arc's own end Point tied back
  /// to its start Point's radius (`add_arc`'s `end_radius_constraint_id`), a
  /// Polygon's own per-vertex tie back to its first vertex (`add_polygon`'s
  /// `equal_radius_constraint_ids`) - both always reuse the exact same
  /// centre Point on *both* sides, something no genuine two-different-
  /// entity tie the user creates ever does (each Circle/Arc has its own
  /// independent centre Point) - and a Slot's own arc1<->arc2 tie (`add_
  /// slot`'s own `equal_radius_constraint_ids`), identified by its two
  /// centre Points matching a single Slot's own `center1PointId`/
  /// `center2PointId` pair, the same "identify by Point/Line membership,
  /// not a stored id" convention those two other checks already use.
  bool isImplicitEqualRadiusTie(EqualRadiusConstraintDto c) {
    if (c.center1PointId == c.center2PointId) return true;
    for (final slot in slots.values) {
      final centerIds = {slot.center1PointId, slot.center2PointId};
      if (centerIds.contains(c.center1PointId) && centerIds.contains(c.center2PointId)) {
        return true;
      }
    }
    return false;
  }

  /// Whether [c] is a Polygon's own inscribed-circle tangency: `add_polygon` (with reference circles) ties the inscribed Circle
  /// to the first edge with a real `TangentConstraint`, so the circle keeps touching the edges as the shape changes. Part of how
  /// the shape is built, the same as the ties above, so it is not shown. Identified by membership (the Tangent's circle is the
  /// Polygon's `inscribedCircleId`, its Line one of the Polygon's `lineIds`), like the other `isImplicit*` checks. A Tangent the
  /// user adds between that circle and some other Line is still real and still shown.
  bool isImplicitPolygonInscribedTangent(TangentConstraintDto c) {
    for (final polygon in polygons.values) {
      final circle = polygon.inscribedCircleId == null ? null : circles[polygon.inscribedCircleId];
      if (circle == null) continue;
      if (circle.centerPointId == c.centerPointId &&
          circle.radiusPointId == c.radiusPointId &&
          polygon.lineIds.contains(c.lineId)) {
        return true;
      }
    }
    return false;
  }

  /// Whether [lineAId]/[lineBId] carry a `LineDistanceConstraint` between
  /// them - the exact same reasoning [isImplicitPolygonEdgeTie]/
  /// [isImplicitEllipseAxisPerpendicular] already established for other
  /// backend-auto-created "plumbing" constraints: [confirmGhostValue]'s
  /// `lineDistance` branch creates a `ParallelConstraint` alongside a
  /// LineDistanceConstraint purely to make the already-implied parallelism
  /// real (see that branch's own doc comment) - the on-device ask was for
  /// this dimension to *feel* line-to-line without the parallelism ever
  /// being shown explicitly, so this Parallel isn't a real user-facing
  /// constraint to display or let the user delete on its own; the
  /// LineDistance dimension itself already communicates the relationship.
  /// Reuses [_findLineDistanceConstraint]'s existing order-independent
  /// lookup rather than a second membership scan.
  bool isImplicitLineDistanceParallel(String lineAId, String lineBId) =>
      _findLineDistanceConstraint(lineAId, lineBId) != null;

  /// The distance from (px, py) to the infinite line through a and b (a world axis Line, docs/origin-scope.md 5.4).
  /// How much closer (in sketch units) an axis Line must be than another edge to win a pick (`_entityAt`).
  static const double _axisPickTieMargin = 1e-9;

  double _distanceToInfiniteLine(double px, double py, double ax, double ay, double bx, double by) {
    final abx = bx - ax;
    final aby = by - ay;
    final length = math.sqrt(abx * abx + aby * aby);
    if (length < 1e-12) return math.sqrt((px - ax) * (px - ax) + (py - ay) * (py - ay));
    return ((px - ax) * aby - (py - ay) * abx).abs() / length;
  }

  double _distanceToSegment(
    double px,
    double py,
    double ax,
    double ay,
    double bx,
    double by,
  ) {
    final abx = bx - ax;
    final aby = by - ay;
    final lengthSquared = abx * abx + aby * aby;
    var t = lengthSquared == 0 ? 0.0 : ((px - ax) * abx + (py - ay) * aby) / lengthSquared;
    t = t.clamp(0.0, 1.0);
    final closestX = ax + t * abx;
    final closestY = ay + t * aby;
    return math.sqrt(math.pow(px - closestX, 2) + math.pow(py - closestY, 2));
  }

  /// The point at cubic Bezier parameter [t] (in `[0, 1]`) along the curve
  /// defined by control points [p0]/[p1]/[p2]/[p3] - the standard cubic
  /// Bezier formula, matching exactly what `Geom_BezierCurve`
  /// (`app.document.extrude.wire_for_profile`'s own OCCT construction for
  /// a Spline segment) evaluates, so hit-testing/rendering never disagree
  /// with the real backend geometry.
  (double, double) _cubicBezierPoint(
    (double, double) p0,
    (double, double) p1,
    (double, double) p2,
    (double, double) p3,
    double t,
  ) {
    final mt = 1 - t;
    final a = mt * mt * mt;
    final b = 3 * mt * mt * t;
    final c = 3 * mt * t * t;
    final d = t * t * t;
    return (
      a * p0.$1 + b * p1.$1 + c * p2.$1 + d * p3.$1,
      a * p0.$2 + b * p1.$2 + c * p2.$2 + d * p3.$2,
    );
  }

  /// Samples every segment of [spline] into a single polyline (in the
  /// same order as [SketchSplineView.segments]) - shared by hit-testing
  /// and rendering fallbacks so what's tappable and what's (approximately)
  /// drawn never disagree. Null if any of the Spline's own defining
  /// Points is missing (a stale/in-flight response racing a local edit).
  static const int _splineSamplesPerSegment = 16;

  List<(double, double)>? _sampledSplinePoints(SketchSplineView spline) {
    final result = <(double, double)>[];
    for (final segment in spline.segments()) {
      final p0 = points[segment.$1];
      final p1 = points[segment.$2];
      final p2 = points[segment.$3];
      final p3 = points[segment.$4];
      if (p0 == null || p1 == null || p2 == null || p3 == null) return null;
      final a = (p0.x, p0.y);
      final b = (p1.x, p1.y);
      final c = (p2.x, p2.y);
      final d = (p3.x, p3.y);
      final startIndex = result.isEmpty ? 0 : 1; // avoid a duplicate point at each segment join
      for (var i = startIndex; i <= _splineSamplesPerSegment; i++) {
        result.add(_cubicBezierPoint(a, b, c, d, i / _splineSamplesPerSegment));
      }
    }
    return result;
  }

  /// [text]'s outline as it is shown now (see [_shownTextOutline]), at its anchor Point's *current* position - null before the first
  /// answer, or if the anchor Point has since been deleted. Shared by rendering, hit-testing and bounds so what's drawn and what's
  /// tappable never disagree.
  List<SketchTextContourOffsets>? textAbsoluteContours(SketchTextView text) {
    final outline = _shownTextOutline(text);
    final anchor = points[text.anchorPointId];
    if (outline == null || anchor == null) return null;
    return outline.map((p) => (p.$1 + anchor.x, p.$2 + anchor.y)).contours;
  }

  /// The standard even-odd ray-cast point-in-polygon test, mirroring the
  /// backend's own `app.sketch.profile._loop_contains_point` - used to
  /// hit-test a tap against a Text entity's own (filled) glyph shape,
  /// since a Text tap target is its filled interior, not just a thin
  /// boundary the way every other entity's own hit-test radius is
  /// (Text is rendered as a solid fill - see [SketchCanvas] - matching
  /// what will actually be cut/embossed).
  bool _pointInPolygon(double x, double y, List<(double, double)> vertices) {
    var inside = false;
    for (var i = 0; i < vertices.length; i++) {
      final (x1, y1) = vertices[i];
      final (x2, y2) = vertices[(i + 1) % vertices.length];
      if ((y1 > y) != (y2 > y)) {
        final xIntersect = x1 + (y - y1) * (x2 - x1) / (y2 - y1);
        if (x < xIntersect) inside = !inside;
      }
    }
    return inside;
  }

  /// A human-readable reason [selection] (if it's a Point) cannot be
  /// deleted, or null if there's none. The sketch origin is the only entity
  /// that's still a hard block - a Point/Line/Circle still referenced by
  /// other geometry is no longer blocked here (see [computeDeleteCascade]/
  /// [deleteSelected], which now cascade the deletion instead, gated by a
  /// confirmation warning in the UI rather than an outright disable).
  /// Also a lone world axis Line (docs/origin-scope.md 5.3), which is never deleted.
  String? get selectedPointDeleteBlockedReason {
    if (_selectionSet.length != 1) return null;
    final current = _selectionSet.first;
    if (current.kind == SelectionKind.line && isWorldAxisLine(current.id)) {
      return "Can't delete the sketch's ${worldAxisOf(current.id)!.toUpperCase()} axis";
    }
    if (current.kind != SelectionKind.point) return null;
    if (current.id == _originPointId) {
      return "Can't delete the sketch's origin point";
    }
    if (_referenceIds.contains(current.id)) {
      return "That is the part's own corner: it goes by itself once nothing in the sketch uses it";
    }
    return null;
  }

  /// The Point/Line ids [constraint] directly references, regardless of its
  /// concrete type - used by [computeDeleteCascade] to find every
  /// Constraint that would be left dangling by deleting a given set of
  /// entities. Deliberately excludes Circle ids: no Constraint type
  /// references a Circle directly (a Circle's own radius DistanceConstraint
  /// references its center/radius Points instead, and is already
  /// auto-cascaded server-side when the Circle itself is deleted - see
  /// Sketch.delete_circle) - so a Circle never needs its own entry here.
  ({Set<String> pointIds, Set<String> lineIds}) _constraintReferences(ConstraintDto c) {
    return switch (c) {
      DistanceConstraintDto d => (pointIds: {d.pointAId, d.pointBId}, lineIds: <String>{}),
      VerticalConstraintDto d => (pointIds: {d.pointAId, d.pointBId}, lineIds: {d.lineId}),
      HorizontalConstraintDto d => (pointIds: {d.pointAId, d.pointBId}, lineIds: {d.lineId}),
      AngleConstraintDto d => (pointIds: <String>{}, lineIds: {d.line1Id, d.line2Id}),
      CoincidentConstraintDto d => (pointIds: {d.pointAId, d.pointBId}, lineIds: <String>{}),
      // Same rationale as EqualRadiusConstraintDto below - a Concentric tie
      // isn't owned by either Circle/Arc it references, so deleting either
      // one's centre Point needs this pulled into the cascade too.
      ConcentricConstraintDto d => (pointIds: {d.center1PointId, d.center2PointId}, lineIds: <String>{}),
      ParallelConstraintDto d => (pointIds: <String>{}, lineIds: {d.line1Id, d.line2Id}),
      PerpendicularConstraintDto d => (pointIds: <String>{}, lineIds: {d.line1Id, d.line2Id}),
      EqualLengthConstraintDto d => (pointIds: <String>{}, lineIds: {d.line1Id, d.line2Id}),
      CollinearConstraintDto d => (pointIds: <String>{}, lineIds: {d.line1Id, d.line2Id}),
      LineDistanceConstraintDto d => (pointIds: <String>{}, lineIds: {d.line1Id, d.line2Id}),
      PointLineDistanceConstraintDto d => (pointIds: {d.pointId}, lineIds: {d.lineId}),
      AtMidpointConstraintDto d => (pointIds: {d.pointId}, lineIds: {d.lineId}),
      // Bug fix: previously missing here meant deleting a Polygon vertex or
      // center Point (only ever referenced by this constraint type, since a
      // Polygon has no owning entity of its own to auto-cascade its own
      // ties on delete - unlike Arc/Ellipse/Slot's internal EqualRadius
      // ties, which ride along with their owning entity's own delete)
      // wouldn't pull its EqualRadiusConstraint ties into the cascade,
      // leaving the backend's own still-referenced-by-a-constraint check
      // (Sketch._point_deletion_blocker) reject the deletion outright.
      EqualRadiusConstraintDto d => (
          pointIds: {d.center1PointId, d.radius1PointId, d.center2PointId, d.radius2PointId},
          lineIds: <String>{},
        ),
      TangentConstraintDto d => (
          pointIds: {d.centerPointId, d.radiusPointId},
          lineIds: {d.lineId},
        ),
      // Bug report 2026-11-18 part D: every Point the dimension stands on, so deleting any of them (or the Arc) takes it along.
      ArcLengthConstraintDto d => (pointIds: {d.centerPointId, d.startPointId, d.endPointId}, lineIds: <String>{}),
      HorizontalAngleConstraintDto d => (pointIds: {d.lineStartId, d.lineEndId}, lineIds: {d.lineId}),
      PointAngleConstraintDto d => (pointIds: {d.vertexPointId, d.point1Id, d.point2Id}, lineIds: <String>{}),
      PointCircleDistanceConstraintDto d => (pointIds: {d.pointId, d.centerPointId, d.radiusPointId}, lineIds: <String>{}),
      LineCircleDistanceConstraintDto d => (
          pointIds: {d.lineStartId, d.lineEndId, d.centerPointId, d.radiusPointId},
          lineIds: {d.lineId},
        ),
      CircleCircleDistanceConstraintDto d => (
          pointIds: {d.center1PointId, d.radius1PointId, d.center2PointId, d.radius2PointId},
          lineIds: <String>{},
        ),
      _ => (pointIds: <String>{}, lineIds: <String>{}),
    };
  }

  /// Public wrapper around [_constraintReferences] for UI layers that need
  /// to highlight whatever a selected Constraint is driving (the Line/Point
  /// it references) - see sketch_canvas.dart's `isSelected` and
  /// sketch_screen.dart's `_embeddedSelectedEntities`, neither of which
  /// otherwise has a way to turn a `SelectionKind.constraint` selection into
  /// the entities it should highlight.
  ({Set<String> pointIds, Set<String> lineIds}) entitiesReferencedByConstraint(String constraintId) {
    final constraint = constraints[constraintId];
    if (constraint == null) return (pointIds: const <String>{}, lineIds: const <String>{});
    return _constraintReferences(constraint);
  }

  /// Everything deleting [selection] would need to also delete, computed
  /// transitively: a Point pulls in every Line/Circle/Arc that references
  /// it (start/end, center/radius, or center/start/end); every Point/Line/
  /// Arc actually being deleted (directly selected or pulled in) pulls in
  /// every Constraint that references it. Replaces the old behaviour of
  /// just disallowing deletion of a still-referenced Point/Line outright -
  /// the backend rejects (rather than auto-cascades) deleting something
  /// still referenced by other geometry, so the client now computes and
  /// performs the full cascade itself, with the UI layer (see
  /// sketch_ribbon.dart) responsible for warning the user what else is
  /// about to go.
  ({
    Set<String> points,
    Set<String> lines,
    Set<String> circles,
    Set<String> arcs,
    Set<String> ellipses,
    Set<String> ellipseArcs,
    Set<String> polygons,
    Set<String> slots,
    Set<String> rectangles,
    Set<String> collapsedPolygons,
    Set<String> collapsedSlots,
    Set<String> collapsedRectangles,
    Set<String> splines,
    Set<String> texts,
    Set<String> constraints
  }) computeDeleteCascade(Iterable<SketchSelection> selection) {
    final pointIds = <String>{};
    final lineIds = <String>{};
    final circleIds = <String>{};
    final arcIds = <String>{};
    final ellipseIds = <String>{};
    final ellipseArcIds = <String>{};
    final polygonIds = <String>{};
    final slotIds = <String>{};
    final rectangleIds = <String>{};
    // On-device feedback ("cascadeing deletion needs more finesse. if an
    // entity from a rectangle, slot, polygon is deleted it should collapse
    // into lines and constraints"): a wrapper whose own Points/Lines/Arcs
    // are only *partially* covered by this selection goes here instead of
    // [polygonIds]/[slotIds]/[rectangleIds] - its own surviving pieces are
    // never touched, only the (now-meaningless) wrapper bookkeeping record
    // is discarded (see [deleteSelected]'s own `collapsePolygon`/
    // `collapseSlot`/`collapseRectangle` calls). A wrapper only lands in
    // [polygonIds]/[slotIds]/[rectangleIds] proper when the selection
    // already independently accounts for *every* one of its own pieces
    // (e.g. Select All, or selecting the whole shape by hand) - nothing
    // survives it either way, so that case keeps the original cascade-
    // delete-everything behaviour (and its own well-tested `add_polygon`/
    // `add_slot`/`add_rectangle`-based undo).
    final collapsedPolygonIds = <String>{};
    final collapsedSlotIds = <String>{};
    final collapsedRectangleIds = <String>{};
    final splineIds = <String>{};
    final textIds = <String>{};
    final constraintIds = <String>{};
    for (final s in selection) {
      switch (s.kind) {
        case SelectionKind.point:
          if (!originGeometryPointIds.contains(s.id)) pointIds.add(s.id);
        case SelectionKind.line:
          if (!isWorldAxisLine(s.id)) lineIds.add(s.id); // origin geometry is never deleted (docs/origin-scope.md 5.3)
        case SelectionKind.circle:
          circleIds.add(s.id);
        case SelectionKind.arc:
          arcIds.add(s.id);
        case SelectionKind.ellipse:
          ellipseIds.add(s.id);
        case SelectionKind.ellipseArc:
          ellipseArcIds.add(s.id);
        case SelectionKind.spline:
          splineIds.add(s.id);
        case SelectionKind.text:
          textIds.add(s.id);
        case SelectionKind.constraint:
          constraintIds.add(s.id);
        case SelectionKind.patternInstance:
        case SelectionKind.mirrorInstance:
          // A Pattern/Mirror instance owns no real Point/entity of its own
          // to cascade (see `SketchPatternInstance`'s own docstring) -
          // deleting one is [deletePatternInstanceById]/
          // [deleteMirrorInstanceById]'s own separate, dedicated path (see
          // `sketch_ribbon.dart`'s "Delete Pattern"/"Delete Mirror"
          // dispatch), never this real-entity cascade.
          break;
      }
    }
    for (final line in lines.values) {
      if (pointIds.contains(line.startPointId) || pointIds.contains(line.endPointId)) {
        lineIds.add(line.id);
      }
    }
    for (final circle in circles.values) {
      if (pointIds.contains(circle.centerPointId) || pointIds.contains(circle.radiusPointId)) {
        circleIds.add(circle.id);
      }
    }
    for (final arc in arcs.values) {
      if (pointIds.contains(arc.centerPointId) ||
          pointIds.contains(arc.startPointId) ||
          pointIds.contains(arc.endPointId)) {
        arcIds.add(arc.id);
      }
    }
    for (final ellipse in ellipses.values) {
      // Bug fix: an Ellipse's own axis Lines/minor-axis Point are real,
      // independently selectable/deletable geometry now (see the Ellipse
      // class's own docstring) - deleting just one of them while leaving
      // the Ellipse behind would strand it pointing at a Line/Point that
      // no longer exists. Cascade UP to the Ellipse from either direction,
      // exactly like every other entity here cascades from its own Points.
      if (pointIds.contains(ellipse.centerPointId) ||
          pointIds.contains(ellipse.majorPointId) ||
          pointIds.contains(ellipse.majorPointNegId) ||
          pointIds.contains(ellipse.minorPointId) ||
          pointIds.contains(ellipse.minorPointNegId) ||
          lineIds.contains(ellipse.majorAxisLineId) ||
          lineIds.contains(ellipse.minorAxisLineId)) {
        ellipseIds.add(ellipse.id);
      }
    }
    // The backend's own Sketch.delete_ellipse already deletes both axis
    // Lines as part of deleting the Ellipse itself - if one of them is also
    // independently queued in lineIds (selected directly, or pulled in via
    // a shared Point), deleting it *first* would leave delete_ellipse
    // trying to delete an already-gone Line. Drop them from lineIds here so
    // each axis Line is deleted exactly once, via its owning Ellipse.
    for (final ellipseId in ellipseIds) {
      final ellipse = ellipses[ellipseId];
      if (ellipse == null) continue;
      lineIds.remove(ellipse.majorAxisLineId);
      lineIds.remove(ellipse.minorAxisLineId);
    }
    for (final ellipseArc in ellipseArcs.values) {
      // Same reasoning as the Ellipse block above, plus start/end - an
      // EllipseArc's own axis Lines/major/minor Points are real,
      // independently selectable/deletable geometry, and its start/end
      // Points are real chain-connection Points too (see EllipseArc's own
      // docstring), so cascade UP to the EllipseArc from any direction.
      if (pointIds.contains(ellipseArc.centerPointId) ||
          pointIds.contains(ellipseArc.majorPointId) ||
          pointIds.contains(ellipseArc.minorPointId) ||
          pointIds.contains(ellipseArc.startPointId) ||
          pointIds.contains(ellipseArc.endPointId) ||
          lineIds.contains(ellipseArc.majorAxisLineId) ||
          lineIds.contains(ellipseArc.minorAxisLineId)) {
        ellipseArcIds.add(ellipseArc.id);
      }
    }
    // Mirrors the Ellipse block's own reasoning: the backend's Sketch.
    // delete_ellipse_arc already deletes both axis Lines as part of
    // deleting the EllipseArc itself.
    for (final ellipseArcId in ellipseArcIds) {
      final ellipseArc = ellipseArcs[ellipseArcId];
      if (ellipseArc == null) continue;
      lineIds.remove(ellipseArc.majorAxisLineId);
      lineIds.remove(ellipseArc.minorAxisLineId);
    }
    for (final polygon in polygons.values) {
      // Same reasoning as the Ellipse block above - a Polygon's own edge
      // Lines/vertex Points are real, independently selectable/deletable
      // geometry, so cascade UP to the Polygon from either direction.
      final ownPointIds = {polygon.centerPointId, ...polygon.vertexPointIds};
      final ownLineIds = polygon.lineIds.toSet();
      final touchedPoints = ownPointIds.where(pointIds.contains).length;
      final touchedLines = ownLineIds.where(lineIds.contains).length;
      if (touchedPoints == 0 && touchedLines == 0) continue;
      if (touchedPoints == ownPointIds.length && touchedLines == ownLineIds.length) {
        polygonIds.add(polygon.id);
      } else {
        collapsedPolygonIds.add(polygon.id);
      }
    }
    // The backend's own Sketch.delete_polygon already deletes every one of
    // its edge Lines - and every one of its radial construction Lines - as
    // part of deleting the Polygon itself - same "already-gone Line"
    // concern the Ellipse block above avoids for its own 2 axis Lines,
    // generalized to all `sides` of each here. Only for [polygonIds] (every
    // own piece already independently selected) - a [collapsedPolygonIds]
    // entry leaves its surviving Lines exactly where they already are in
    // [lineIds], to be deleted (or not) individually.
    for (final polygonId in polygonIds) {
      final polygon = polygons[polygonId];
      if (polygon == null) continue;
      for (final lineId in polygon.lineIds) {
        lineIds.remove(lineId);
      }
      for (final lineId in polygon.radialLineIds) {
        lineIds.remove(lineId);
      }
      // Same for its reference circles: delete_polygon removes them too, so a
      // second DELETE /circles/{id} would 404 with "Circle not found".
      circleIds.remove(polygon.circumscribedCircleId);
      circleIds.remove(polygon.inscribedCircleId);
    }
    for (final slot in slots.values) {
      // On-device feedback ("some points are not deleting because they are
      // part of a slot but the slot has been deleted"): same reasoning as
      // the Ellipse/Polygon blocks above - a Slot's own corner/centre
      // Points and its own Arcs/Lines are real, independently selectable/
      // deletable geometry, so cascade UP to the Slot from any direction.
      // Missing here before now meant deleting a Slot's own Arc/Line (or a
      // Point pulling one in) never deleted the Slot entity itself - it
      // stayed behind, still referencing those same Points server-side,
      // permanently blocking their deletion afterward
      // (Sketch._point_deletion_blocker).
      final ownPointIds = {
        slot.center1PointId,
        slot.center2PointId,
        slot.aPointId,
        slot.bPointId,
        slot.cPointId,
        slot.dPointId,
      };
      final ownLineIds = slot.ownLineIds;
      final ownArcIds = {slot.arc1Id, slot.arc2Id};
      final touchedPoints = ownPointIds.where(pointIds.contains).length;
      final touchedLines = ownLineIds.where(lineIds.contains).length;
      final touchedArcs = ownArcIds.where(arcIds.contains).length;
      if (touchedPoints == 0 && touchedLines == 0 && touchedArcs == 0) continue;
      if (touchedPoints == ownPointIds.length &&
          touchedLines == ownLineIds.length &&
          touchedArcs == ownArcIds.length) {
        slotIds.add(slot.id);
      } else {
        collapsedSlotIds.add(slot.id);
      }
    }
    // The backend's own Sketch.delete_slot already deletes the centreline,
    // both end-cap Arcs, and both straight Lines as part of deleting the
    // Slot itself - same "already-gone" concern the Ellipse/Polygon blocks
    // above avoid for their own owned Lines. Only for [slotIds] - see the
    // Polygon block above for why [collapsedSlotIds] is excluded.
    for (final slotId in slotIds) {
      final slot = slots[slotId];
      if (slot == null) continue;
      lineIds.removeAll(slot.ownLineIds);
      arcIds.remove(slot.arc1Id);
      arcIds.remove(slot.arc2Id);
    }
    for (final rectangle in rectangles.values) {
      // Same reasoning as the Slot block above.
      final centerId = rectangle.centerPointId;
      final diagonalLineId = rectangle.diagonalLineId;
      final diagonal2LineId = rectangle.diagonal2LineId;
      final ownPointIds = {...rectangle.cornerPointIds, if (centerId != null) centerId};
      final ownLineIds = {
        ...rectangle.lineIds,
        if (diagonalLineId != null) diagonalLineId,
        if (diagonal2LineId != null) diagonal2LineId,
      };
      final touchedPoints = ownPointIds.where(pointIds.contains).length;
      final touchedLines = ownLineIds.where(lineIds.contains).length;
      if (touchedPoints == 0 && touchedLines == 0) continue;
      if (touchedPoints == ownPointIds.length && touchedLines == ownLineIds.length) {
        rectangleIds.add(rectangle.id);
      } else {
        collapsedRectangleIds.add(rectangle.id);
      }
    }
    // The backend's own Sketch.delete_rectangle already deletes all 4 edge
    // Lines and both diagonal construction Lines as part of deleting the
    // Rectangle itself - same "already-gone" concern as above. Only for
    // [rectangleIds] - see the Polygon block above for why
    // [collapsedRectangleIds] is excluded.
    for (final rectangleId in rectangleIds) {
      final rectangle = rectangles[rectangleId];
      if (rectangle == null) continue;
      for (final lineId in rectangle.lineIds) {
        lineIds.remove(lineId);
      }
      final diagonalLineId = rectangle.diagonalLineId;
      if (diagonalLineId != null) lineIds.remove(diagonalLineId);
      final diagonal2LineId = rectangle.diagonal2LineId;
      if (diagonal2LineId != null) lineIds.remove(diagonal2LineId);
    }
    for (final spline in splines.values) {
      if ([...spline.throughPointIds, ...spline.controlPointIds].any(pointIds.contains)) {
        splineIds.add(spline.id);
      }
    }
    for (final text in texts.values) {
      if (pointIds.contains(text.anchorPointId)) {
        textIds.add(text.id);
      }
    }
    for (final entry in constraints.entries) {
      final refs = _constraintReferences(entry.value);
      if (refs.pointIds.any(pointIds.contains) || refs.lineIds.any(lineIds.contains)) {
        constraintIds.add(entry.key);
      }
    }
    // On-device feedback ("confirm that the parallel constraint is linked
    // to the line distance dimension so that deleting the dimension also
    // deletes the parallel constraint. otherwise, an unwanted constraint
    // could be left behind and invisible"): a LineDistanceConstraint being
    // deleted here - whether directly selected itself, or only pulled in
    // above because one of its own Lines is being deleted - needs to pull
    // in its own paired ParallelConstraint too (see [confirmGhostValue]'s
    // `lineDistance` branch, which always creates one alongside on first
    // creation). That Parallel's own badge is deliberately suppressed (see
    // [isImplicitLineDistanceParallel]), so it's otherwise never
    // independently selectable/deletable - left out of the cascade, it
    // would survive deleting the dimension that implied it.
    for (final constraintId in constraintIds.toList()) {
      final constraint = constraints[constraintId];
      if (constraint is! LineDistanceConstraintDto) continue;
      final parallel = _findParallelConstraint(constraint.line1Id, constraint.line2Id);
      if (parallel != null) constraintIds.add(parallel.id);
    }
    return (
      points: pointIds,
      lines: lineIds,
      circles: circleIds,
      arcs: arcIds,
      ellipses: ellipseIds,
      ellipseArcs: ellipseArcIds,
      polygons: polygonIds,
      slots: slotIds,
      rectangles: rectangleIds,
      collapsedPolygons: collapsedPolygonIds,
      collapsedSlots: collapsedSlotIds,
      collapsedRectangles: collapsedRectangleIds,
      splines: splineIds,
      texts: textIds,
      constraints: constraintIds
    );
  }

  /// Session-scoped opt-out for the delete-cascade confirmation dialog (see
  /// sketch_ribbon.dart's `_confirmAndDelete`) - plain mutable field, same
  /// session-only/no-persistence convention as SketchScreen's other View
  /// toggles, just living on the controller since the ribbon (not the
  /// screen) is what needs to read/set it.
  bool suppressDeleteCascadeWarning = false;

  /// The single entry point for every click/tap on the 2D sketch canvas -
  /// Stage 13 item 3 replaces the old separate "move cursor, then press
  /// Click" flow with this: [sketchX]/[sketchY] is where the click commits,
  /// which is the controller's own persistent [cursorX]/[cursorY] (see
  /// [moveCursorRelative]/[moveCursorAbsoluteScreen]) - trackpad-style, a
  /// tap clicks wherever the cursor already sits, not wherever the tap
  /// itself physically landed. Dispatches on [mode]: drawing (replaces the
  /// old `click()`), selecting (replaces the old no-arg
  /// `handleCanvasTap()`), or picking a dimension target/ghost.
  /// Returns a [Future] so tests/callers that care can await the underlying
  /// network calls in [SketchMode.draw]; [SketchCanvas] itself fires this
  /// without awaiting, same as Stage 12's Click button did.
  Future<void> handleCanvasTap(double sketchX, double sketchY, [double? hitRadius]) async {
    cursorX = sketchX;
    cursorY = sketchY;
    // Prompt B item B4: dismiss the previous tap's auto-coincident
    // indicator (if any) - _clickPointTool below may set a fresh one for
    // *this* tap's own result.
    _autoCoincidentIndicatorPointId = null;
    final radius = hitRadius ?? snapRadius;
    switch (_mode) {
      case SketchMode.select:
        await _handleSelectTap(radius);
        break;
      case SketchMode.draw:
        await _handleDrawTap();
        break;
      case SketchMode.dimension:
        await _handleDimensionTap(radius);
        break;
      case SketchMode.trim:
        await _handleTrimTap(radius);
        break;
      case SketchMode.convert:
        // Convert Entities only ever creates anything from a Body
        // vertex/edge ghost tap, already handled and returned from before
        // this is reached (see SketchCanvas._dispatchTap /
        // SketchScreen._handleEmbeddedSketchEntityTap). A tap that gets
        // here missed every ghost (or landed on a real sketch entity
        // instead, which this mode has nothing to do with) - nothing to
        // do.
        break;
      case SketchMode.offset:
        await _handleOffsetTap(radius);
        break;
      case SketchMode.pattern:
        _handlePatternTap(radius);
        break;
    }
  }

  /// [SketchMode.select]'s tap handling - hovering/tapping an entity selects
  /// it and opens/keeps open the flyout. While the flyout is already open,
  /// tapping a further entity adds it to [selectionSet] instead of
  /// replacing it (Stage 13 item 6's multi-entity selection); tapping blank
  /// space while the flyout is open dismisses it back to a clean idle
  /// state, matching how a tap-outside is expected to close a contextual
  /// panel. Stage 23d: tapping blank space while the flyout is already
  /// closed is now a no-op - it used to open the flyout showing only an
  /// "Exit Sketch" action, which has moved to the hamburger menu and is no
  /// longer reachable via the canvas at all.
  ///
  /// Desktop input D2: a mouse click follows [selectClick] instead - see
  /// [selectEntity]; a Ctrl+click on blank space keeps the selection.
  Future<void> _handleSelectTap(double hitRadius) async {
    if (_busy) return;
    SketchSelection? hit;
    await _runGuarded(() async {
      hit = await _resolveSelectableAt(hitRadius);
    });

    if (hit == null) {
      if (selectClick == SelectClick.toggle) return;
      if (_ribbonVisible) {
        _selectionSet.clear();
        _ribbonVisible = false;
        notifyListeners();
      }
      return;
    }

    selectEntity(_cycleStackedPoint(hit!, hitRadius));
  }

  /// Pick cycling on a stack of Points. Two Points on top of each other (a profile that looks closed and is not) can't be picked one by one - a tap only
  /// ever finds the nearest. So when the tapped Point is already selected and another, unselected Point sits on top of it (within a quarter of the pick
  /// radius), the tap selects that one instead; a second tap on a stacked pair then adds the other Point. Anywhere else the tap is [hit], as before.
  SketchSelection _cycleStackedPoint(SketchSelection hit, double hitRadius) {
    if (hit.kind != SelectionKind.point || !_selectionSet.any((s) => s.sameAs(hit))) return hit;
    final here = points[hit.id];
    if (here == null) return hit;
    final reach = hitRadius / 4;
    String? best;
    var bestDistance = double.infinity;
    for (final candidate in points.values) {
      if (candidate.id == hit.id || candidate.id == _originPointId || isAxisTip(candidate.id)) continue;
      if (_selectionSet.any((s) => s.kind == SelectionKind.point && s.id == candidate.id)) continue;
      final distance = math.sqrt(math.pow(candidate.x - here.x, 2) + math.pow(candidate.y - here.y, 2));
      if (distance <= reach && distance < bestDistance) {
        best = candidate.id;
        bestDistance = distance;
      }
    }
    return best == null ? hit : SketchSelection(kind: SelectionKind.point, id: best);
  }

  /// Desktop input D2: how the next select click (a canvas tap, a
  /// constraint label, the embedded 3D view's pick) applies - set by
  /// whichever canvas saw the pointer press ([SketchCanvas], or
  /// `SketchScreen` for the embedded 3D view), from the pointer kind and
  /// Ctrl. [SelectClick.touch] (the default) is the touch rule
  /// [selectEntity] has always had.
  SelectClick selectClick = SelectClick.touch;

  /// Selects a Constraint directly by id - the entry point for tapping a
  /// dimension/constraint label on the canvas (Stage 13's hit-testing for
  /// those labels lives in [SketchCanvas], in screen space, since the
  /// controller only knows sketch-space coordinates - mirrors how ghost-label
  /// taps already short-circuit before reaching [handleCanvasTap]). Follows
  /// the same add-to-selection-vs-replace rule as [_handleSelectTap] (see
  /// [selectEntity], which this and the embedded 3D cursor mode's own
  /// selection-toggle path both now share).
  void selectConstraint(String constraintId) => selectEntity(SketchSelection(kind: SelectionKind.constraint, id: constraintId));

  /// P13: [selectConstraint]'s own add-to-selection-vs-replace body,
  /// generalized to any already-known [hit] rather than only a Constraint -
  /// the embedded 3D cursor mode's own tap-to-select (a [SelectionEntityRef]
  /// resolved via `PartViewport`'s ray-hit-testing, converted to a
  /// [SketchSelection] by the caller) needs the exact same rule with no
  /// hit-testing of its own to do, the same way [selectConstraint] never
  /// re-hit-tests either.
  ///
  /// Desktop input D2: for a mouse ([selectClick]) a plain click replaces
  /// the selection and a Ctrl+click adds or removes [hit] (SOLIDWORKS); the
  /// touch rule above (each tap adds while the flyout is open) is unchanged.
  void selectEntity(SketchSelection hit) {
    switch (selectClick) {
      case SelectClick.touch:
        if (_ribbonVisible && _selectionSet.isNotEmpty) {
          if (!_selectionSet.any((s) => s.sameAs(hit))) {
            _selectionSet.add(hit);
          }
        } else {
          _selectionSet
            ..clear()
            ..add(hit);
        }
      case SelectClick.replace:
        _selectionSet
          ..clear()
          ..add(hit);
      case SelectClick.toggle:
        final before = _selectionSet.length;
        _selectionSet.removeWhere((s) => s.sameAs(hit));
        if (_selectionSet.length == before) _selectionSet.add(hit);
    }
    _ribbonVisible = _selectionSet.isNotEmpty;
    notifyListeners();
  }

  /// Explicitly closes the flyout (its close button) and clears any
  /// selection - the only way to dismiss it other than starting a new
  /// chain/circle/dimension pick, since a tap on blank idle canvas re-opens
  /// it rather than closing it (see [_handleSelectTap]).
  void closeRibbon() {
    _selectionSet.clear();
    _ribbonVisible = false;
    notifyListeners();
  }

  /// Stage 23h: removes one entity from [selectionSet] without disturbing
  /// the rest - the × on each row of the flyout's Selected Entities list.
  /// Closes the ribbon entirely once the last entity is removed this way,
  /// same as any other selection becoming empty.
  void deselect(SketchSelection selection) {
    _selectionSet.removeWhere((s) => s.sameAs(selection));
    _ribbonVisible = _selectionSet.isNotEmpty;
    notifyListeners();
  }

  /// Stage 23h: a short, human-friendly label for [selection] - e.g. "Line 2" - for the flyout's Selected Entities list.
  ///
  /// Parity follow-ups F4 / A1: the number is the backend's (`number` on every response, kept in [SketchApiClient.numberOf]): given when the thing was
  /// made, never reused, so deleting Line 2 leaves Line 3 as Line 3, an undo that re-creates a line gives its old number back, and every app and a live
  /// session's observers read the same name. Dimensions share one counter (`D4`), relations are numbered per type (`Coincident 2`). Only a sketch the
  /// backend has not numbered (an older backend, a test double) falls back to the position rule: each entity map's current iteration order (creation
  /// order: [_loadExistingContent] seeds that order from the backend, every draw-tool method only appends), stable for this session only, with "Point"
  /// numbering excluding the origin Point, as every other selection path ([selectAll]/[selectInRect]) does.
  String selectionLabel(SketchSelection selection) {
    final number = _api.numberOf(selection.id);
    if (number != null) {
      final named = _numberedName(selection, number);
      if (named != null) return named;
    }
    return _positionLabel(selection);
  }

  /// The backend's name for [selection] built from its [number]; null for a kind the backend does not number (pattern / mirror instances).
  String? _numberedName(SketchSelection selection, int number) {
    switch (selection.kind) {
      case SelectionKind.point:
        return 'Point $number';
      case SelectionKind.line:
        return 'Line $number';
      case SelectionKind.circle:
        return 'Circle $number';
      case SelectionKind.arc:
        return 'Arc $number';
      case SelectionKind.ellipse:
        return 'Ellipse $number';
      case SelectionKind.ellipseArc:
        return 'Ellipse Arc $number';
      case SelectionKind.spline:
        return 'Spline $number';
      case SelectionKind.text:
        return 'Text $number';
      case SelectionKind.constraint:
        if (isOffsetGroupId(selection.id)) return 'Offset D$number';
        final constraint = constraints[selection.id];
        if (constraint == null) return null;
        final relation = constraintRelationName(constraint);
        return relation == null ? 'D$number' : '$relation $number';
      case SelectionKind.patternInstance:
      case SelectionKind.mirrorInstance:
        return null;
    }
  }

  String _positionLabel(SketchSelection selection) {
    switch (selection.kind) {
      case SelectionKind.point:
        final ids = points.keys.where((id) => !originGeometryPointIds.contains(id)).toList();
        return 'Point ${ids.indexOf(selection.id) + 1}';
      case SelectionKind.line:
        final axis = worldAxisOf(selection.id);
        if (axis != null) return '${axis.toUpperCase()} axis';
        return 'Line ${lines.keys.where((id) => !isWorldAxisLine(id)).toList().indexOf(selection.id) + 1}';
      case SelectionKind.circle:
        return 'Circle ${circles.keys.toList().indexOf(selection.id) + 1}';
      case SelectionKind.arc:
        return 'Arc ${arcs.keys.toList().indexOf(selection.id) + 1}';
      case SelectionKind.ellipse:
        return 'Ellipse ${ellipses.keys.toList().indexOf(selection.id) + 1}';
      case SelectionKind.ellipseArc:
        return 'Ellipse Arc ${ellipseArcs.keys.toList().indexOf(selection.id) + 1}';
      case SelectionKind.spline:
        return 'Spline ${splines.keys.toList().indexOf(selection.id) + 1}';
      case SelectionKind.text:
        return 'Text ${texts.keys.toList().indexOf(selection.id) + 1}';
      case SelectionKind.constraint:
        if (isOffsetGroupId(selection.id)) return 'Offset ${_offsetGroups.keys.toList().indexOf(selection.id) + 1}';
        return 'Constraint ${constraints.keys.toList().indexOf(selection.id) + 1}';
      case SelectionKind.patternInstance:
        return 'Pattern ${patternInstances.keys.toList().indexOf(selection.id) + 1}';
      case SelectionKind.mirrorInstance:
        return 'Mirror ${mirrorInstances.keys.toList().indexOf(selection.id) + 1}';
    }
  }

  /// Stage 19b item 5: selects every Line/Circle/Point - excluding the
  /// sketch's origin Point, which is pinned by the solver and so isn't a
  /// meaningful delete/constrain target - via the same multi-entity
  /// [selectionSet] every other multi-select path uses. Only meaningful in
  /// [SketchMode.select]; the toolbar button itself is hidden in draw mode.
  void selectAll() {
    if (_mode != SketchMode.select) return;
    _selectionSet
      ..clear()
      ..addAll(points.keys.where((id) => !originGeometryPointIds.contains(id)).map(
            (id) => SketchSelection(kind: SelectionKind.point, id: id),
          ))
      ..addAll(lines.keys.where((id) => !isWorldAxisLine(id)).map((id) => SketchSelection(kind: SelectionKind.line, id: id)))
      ..addAll(circles.keys.map((id) => SketchSelection(kind: SelectionKind.circle, id: id)))
      ..addAll(arcs.keys.map((id) => SketchSelection(kind: SelectionKind.arc, id: id)))
      ..addAll(ellipses.keys.map((id) => SketchSelection(kind: SelectionKind.ellipse, id: id)))
      ..addAll(ellipseArcs.keys.map((id) => SketchSelection(kind: SelectionKind.ellipseArc, id: id)))
      ..addAll(splines.keys.map((id) => SketchSelection(kind: SelectionKind.spline, id: id)))
      ..addAll(texts.keys.map((id) => SketchSelection(kind: SelectionKind.text, id: id)))
      // Stage 21 item 4: without this, deleteSelected()'s constraints-first
      // ordering only ever covers constraints the user explicitly tapped -
      // any constraint on a selected Point/Line that select-all itself
      // didn't pick up still blocks that Point's deletion server-side
      // ("Point is still referenced by constraint ..."), since deleting a
      // Line never auto-deletes the constraints that reference it.
      ..addAll(constraints.keys.map((id) => SketchSelection(kind: SelectionKind.constraint, id: id)));
    _ribbonVisible = _selectionSet.isNotEmpty;
    notifyListeners();
  }

  /// Stage 23g: whether any selectable entity sits within [radius] of
  /// (x, y), in sketch coordinates - used to tell a long-press on truly
  /// empty canvas (which should start the marquee gesture) apart from one
  /// that lands on or near existing geometry (which shouldn't). Reuses the
  /// same hit-test core as ordinary tap-select/hover, including the origin
  /// Point.
  bool hasEntityNear(double x, double y, double radius) {
    return _entityAt(x, y, radius, includeOrigin: true) != null;
  }

  /// Stage 23g: replaces [selectionSet] with every Point/Line/Circle whose
  /// geometry falls *entirely* inside [sketchRect] (already converted to
  /// sketch coordinates by the caller) - the marquee-drag analogue of
  /// [selectAll]. The origin Point is excluded, same as [selectAll], since
  /// it's pinned by the solver and not a meaningful delete/constrain
  /// target. A Line/Circle only counts as "inside" when both its endpoints
  /// (or its full bounding box, for a Circle) lie within the rect.
  ///
  /// Deliberately does NOT auto-include each selected entity's
  /// Constraints the way [selectAll] does (see that method's Stage 21 item
  /// 4 comment) - the brief only asks for "entities fully inside the box,"
  /// and the ordinary tap-based multi-select path has the same
  /// constraints-not-auto-included limitation today, so this stays
  /// consistent with existing behavior rather than introducing new
  /// special-casing.
  ///
  /// Desktop input D2 (`docs/desktop-input-scope.md`): [crossing] (a mouse
  /// box dragged right to left) also picks every entity any part of which
  /// touches the box - see `marquee_selection.dart`; [additive] (Ctrl held)
  /// adds to [selectionSet] instead of replacing it. Both default off, which
  /// is the touch marquee's behaviour unchanged.
  void selectInRect(Rect sketchRect, {bool crossing = false, bool additive = false}) {
    bool insideRect(double x, double y) {
      return x >= sketchRect.left &&
          x <= sketchRect.right &&
          y >= sketchRect.top &&
          y <= sketchRect.bottom;
    }

    // Crossing box only: whether [polyline] (sketch coordinates) touches
    // the box anywhere. A window box never asks.
    bool touches(List<Offset> polyline, {bool closed = false}) =>
        crossing && polylineTouchesRect(polyline, sketchRect, closed: closed);
    Offset at(SketchPointView p) => Offset(p.x, p.y);

    final selected = <SketchSelection>[];
    for (final point in points.values) {
      if (point.id == _originPointId || isAxisTip(point.id)) continue;
      if (insideRect(point.x, point.y)) {
        selected.add(SketchSelection(kind: SelectionKind.point, id: point.id));
      }
    }
    for (final line in lines.values) {
      if (isWorldAxisLine(line.id)) continue; // the whole axis: never inside a box, and box-selecting it would catch it from anywhere
      final start = points[line.startPointId];
      final end = points[line.endPointId];
      if (start == null || end == null) continue;
      if ((insideRect(start.x, start.y) && insideRect(end.x, end.y)) || touches([at(start), at(end)])) {
        selected.add(SketchSelection(kind: SelectionKind.line, id: line.id));
      }
    }
    for (final circle in circles.values) {
      final center = points[circle.centerPointId];
      final edge = points[circle.radiusPointId];
      if (center == null || edge == null) continue;
      final radius = math.sqrt(
        math.pow(edge.x - center.x, 2) + math.pow(edge.y - center.y, 2),
      );
      if ((insideRect(center.x - radius, center.y - radius) && insideRect(center.x + radius, center.y + radius)) ||
          touches(ellipsePolyline(at(center), radius, radius, 0, 0, 2 * math.pi), closed: true)) {
        selected.add(SketchSelection(kind: SelectionKind.circle, id: circle.id));
      }
    }
    for (final arc in arcs.values) {
      final center = points[arc.centerPointId];
      final start = points[arc.startPointId];
      final end = points[arc.endPointId];
      if (center == null || start == null || end == null) continue;
      final radius = math.sqrt(math.pow(start.x - center.x, 2) + math.pow(start.y - center.y, 2));
      // Conservative: the full circle's bounding box, same as Circle's
      // own check - a superset of the arc's actual (smaller) extent, so
      // this only ever under-selects a marquee-enclosed Arc, never
      // wrongly includes one that isn't fully inside.
      final arcStart = math.atan2(start.y - center.y, start.x - center.x);
      final arcSweep = normalizeSketchAngle(math.atan2(end.y - center.y, end.x - center.x) - arcStart);
      if ((insideRect(center.x - radius, center.y - radius) && insideRect(center.x + radius, center.y + radius)) ||
          touches(ellipsePolyline(at(center), radius, radius, 0, arcStart, arcSweep))) {
        selected.add(SketchSelection(kind: SelectionKind.arc, id: arc.id));
      }
    }
    for (final ellipse in ellipses.values) {
      final center = points[ellipse.centerPointId];
      final major = points[ellipse.majorPointId];
      if (center == null || major == null) continue;
      // Conservative: a square of half-width majorRadius around the
      // center, same simplification [geometryBoundingBox] uses - this
      // only ever under-selects a marquee-enclosed Ellipse, never wrongly
      // includes one that isn't fully inside.
      final majorRadius = math.sqrt(
        math.pow(major.x - center.x, 2) + math.pow(major.y - center.y, 2),
      );
      final ellipseMinor = points[ellipse.minorPointId];
      final ellipseMinorRadius = ellipseMinor == null ? ellipse.minorRadius : _distanceXY((center.x, center.y), (ellipseMinor.x, ellipseMinor.y));
      final ellipseRotation = math.atan2(major.y - center.y, major.x - center.x);
      if ((insideRect(center.x - majorRadius, center.y - majorRadius) &&
              insideRect(center.x + majorRadius, center.y + majorRadius)) ||
          touches(ellipsePolyline(at(center), majorRadius, ellipseMinorRadius, ellipseRotation, 0, 2 * math.pi), closed: true)) {
        selected.add(SketchSelection(kind: SelectionKind.ellipse, id: ellipse.id));
      }
    }
    for (final ellipseArc in ellipseArcs.values) {
      final center = points[ellipseArc.centerPointId];
      final major = points[ellipseArc.majorPointId];
      if (center == null || major == null) continue;
      // Conservative, same simplification as the Ellipse block above.
      final majorRadius = math.sqrt(
        math.pow(major.x - center.x, 2) + math.pow(major.y - center.y, 2),
      );
      if ((insideRect(center.x - majorRadius, center.y - majorRadius) &&
              insideRect(center.x + majorRadius, center.y + majorRadius)) ||
          (crossing && _ellipseArcTouchesRect(ellipseArc, sketchRect))) {
        selected.add(SketchSelection(kind: SelectionKind.ellipseArc, id: ellipseArc.id));
      }
    }
    for (final spline in splines.values) {
      // Exact, not conservative: a cubic Bezier never leaves its own
      // control polygon's convex hull, so "every defining Point is inside
      // the rect" is both necessary and sufficient.
      final definingPoints = [
        for (final id in [...spline.throughPointIds, ...spline.controlPointIds]) points[id],
      ];
      if (definingPoints.any((p) => p == null)) continue;
      if (definingPoints.every((p) => insideRect(p!.x, p.y)) ||
          (crossing &&
              spline.segments().any((segment) {
                final (p0, c1, c2, p3) = segment;
                final ends = [points[p0], points[c1], points[c2], points[p3]];
                if (ends.any((p) => p == null)) return false;
                return touches(cubicPolyline(at(ends[0]!), at(ends[1]!), at(ends[2]!), at(ends[3]!)));
              }))) {
        selected.add(SketchSelection(kind: SelectionKind.spline, id: spline.id));
      }
    }
    for (final text in texts.values) {
      // Conservative, mirroring Circle/Ellipse/Arc above: every outer
      // contour point must fall inside the rect (holes are always inside
      // their own outer boundary, so they need no separate check).
      final contours = textAbsoluteContours(text);
      if (contours == null) continue;
      List<Offset> loop(List<(double, double)> contour) => [for (final p in contour) Offset(p.$1, p.$2)];
      if (contours.every((c) => c.outer.every((p) => insideRect(p.$1, p.$2))) ||
          contours.any((c) => touches(loop(c.outer), closed: true) || c.holes.any((h) => touches(loop(h), closed: true)))) {
        selected.add(SketchSelection(kind: SelectionKind.text, id: text.id));
      }
    }
    if (!additive) _selectionSet.clear();
    for (final selection in selected) {
      if (!_selectionSet.any((s) => s.sameAs(selection))) _selectionSet.add(selection);
    }
    _ribbonVisible = _selectionSet.isNotEmpty;
    notifyListeners();
  }

  /// [selectInRect]'s crossing test for an Ellipse Arc: the same parametric
  /// angles and counter-clockwise sweep the canvas draws it with
  /// (`_ellipseArcScreenAngles`, `sketch_canvas.dart`).
  bool _ellipseArcTouchesRect(SketchEllipseArcView ellipseArc, Rect rect) {
    final center = points[ellipseArc.centerPointId];
    final major = points[ellipseArc.majorPointId];
    final minor = points[ellipseArc.minorPointId];
    final start = points[ellipseArc.startPointId];
    final end = points[ellipseArc.endPointId];
    if (center == null || major == null || minor == null || start == null || end == null) return false;
    final a = _distanceXY((center.x, center.y), (major.x, major.y));
    final b = _distanceXY((center.x, center.y), (minor.x, minor.y));
    if (a < 1e-9 || b < 1e-9) return false;
    final rotation = math.atan2(major.y - center.y, major.x - center.x);
    double localAngle(SketchPointView p) {
      final dx = p.x - center.x, dy = p.y - center.y;
      final cosR = math.cos(-rotation), sinR = math.sin(-rotation);
      return math.atan2((dx * sinR + dy * cosR) / b, (dx * cosR - dy * sinR) / a);
    }

    final startAngle = localAngle(start);
    final sweep = normalizeSketchAngle(localAngle(end) - startAngle);
    return polylineTouchesRect(ellipsePolyline(Offset(center.x, center.y), a, b, rotation, startAngle, sweep), rect);
  }

  /// Deletes every entity in [selectionSet], cascaded via
  /// [computeDeleteCascade] to also remove whatever depends on it (a Line/
  /// Circle a deleted Point still anchored, a Constraint any of that would
  /// leave dangling) - previously this only ever deleted the literal
  /// selection and let the backend reject anything still referenced; the UI
  /// layer (sketch_ribbon.dart's `_confirmAndDelete`) is responsible for
  /// warning the user what the cascade adds before calling this. Same
  /// backend-is-truth refresh as every other mutation; a rejected delete
  /// (e.g. a Constraint the client doesn't track locally) surfaces via
  /// [errorMessage], same as any other API failure, and entities already
  /// deleted before the failure stay removed.
  ///
  /// On-device feedback ("a previous fix went against a design requirement.
  /// Now if I create a rectangle and I delete one line the whole rectangle
  /// gets deleted. cascadeing deletion needs more finesse. if an entity
  /// from a rectangle, slot, polygon is deleted it should collapse into
  /// lines and constraints"): a Polygon/Slot/Rectangle whose selection only
  /// covers *some* of its own Points/Lines/Arcs is never cascade-deleted
  /// wholesale anymore - only its own now-meaningless wrapper bookkeeping
  /// record is discarded (`collapsePolygon`/`collapseSlot`/
  /// `collapseRectangle`), and every one of its surviving pieces stays
  /// exactly as it was. The old cascade-delete-everything behaviour (via
  /// `deletePolygon`/`deleteSlot`/`deleteRectangle`) still applies, but only
  /// once the selection already independently accounts for the *entire*
  /// shape (e.g. Select All, or hand-selecting every one of its pieces) -
  /// see [computeDeleteCascade]'s own doc comment on
  /// `collapsedPolygons`/`collapsedSlots`/`collapsedRectangles` for the
  /// exact split.
  Future<void> deleteSelected() {
    final selection = List.of(_selectionSet);
    return _undoRestoresDissolvedOffsets(
      _deleteSelectedBody,
      restoreInputs: () => _selectionSet
        ..clear()
        ..addAll(selection),
    );
  }

  Future<void> _deleteSelectedBody() async {
    if (_selectionSet.isEmpty || _busy || _sketchId == null) return;
    // W1: deleting a linked offset's dimension dissolves the offset (the geometry stays, unlinked); the rest of the selection is deleted as usual.
    final groupLabels = [
      for (final s in _selectionSet)
        if (s.kind == SelectionKind.constraint && isOffsetGroupId(s.id)) s.id,
    ];
    if (groupLabels.isNotEmpty) {
      final sketchId = _sketchId!;
      await _runGuarded(() async {
        for (final groupId in groupLabels) {
          await _dissolveOffsetGroupWithUndo(sketchId, groupId);
        }
        _selectionSet.removeWhere((s) => s.kind == SelectionKind.constraint && groupLabels.contains(s.id));
        if (_selectionSet.isEmpty) {
          _ribbonVisible = false;
          await _solveAndTrackDof();
        }
      });
      if (_selectionSet.isEmpty || errorMessage != null) return;
    }
    final cascade = computeDeleteCascade(_selectionSet);
    final toDelete = <SketchSelection>[
      for (final id in cascade.points) SketchSelection(kind: SelectionKind.point, id: id),
      for (final id in cascade.lines) SketchSelection(kind: SelectionKind.line, id: id),
      for (final id in cascade.circles) SketchSelection(kind: SelectionKind.circle, id: id),
      for (final id in cascade.arcs) SketchSelection(kind: SelectionKind.arc, id: id),
      for (final id in cascade.ellipses) SketchSelection(kind: SelectionKind.ellipse, id: id),
      for (final id in cascade.ellipseArcs) SketchSelection(kind: SelectionKind.ellipseArc, id: id),
      for (final id in cascade.splines) SketchSelection(kind: SelectionKind.spline, id: id),
      for (final id in cascade.texts) SketchSelection(kind: SelectionKind.text, id: id),
      for (final id in cascade.constraints) SketchSelection(kind: SelectionKind.constraint, id: id),
    ];
    // Bug fix (on-device feedback: "some points are not deleting because
    // they are part of a slot but the slot has been deleted"): Polygon/
    // Slot/Rectangle have no SelectionKind, so they never appear in
    // [toDelete] itself - checking only [toDelete] here meant selecting a
    // single owned Line/Point of an otherwise-untouched shape silently
    // no-opped the *whole* delete whenever computeDeleteCascade's own
    // dedup (avoiding a double-delete of a Line the owning shape's own
    // server-side cascade already removes) happened to empty [toDelete]
    // out entirely, even though the shape itself still had a real,
    // non-empty cascade to run.
    if (toDelete.isEmpty &&
        cascade.polygons.isEmpty &&
        cascade.slots.isEmpty &&
        cascade.rectangles.isEmpty &&
        cascade.collapsedPolygons.isEmpty &&
        cascade.collapsedSlots.isEmpty &&
        cascade.collapsedRectangles.isEmpty) {
      return;
    }

    // Stage 19b item 4: captured before anything is actually removed, so
    // the undo entry pushed below has the data needed to recreate each one
    // (the backend always assigns fresh ids on recreation - see
    // [_restoreDeletedEntities]).
    final capturedPoints = <SketchPointView>[];
    final capturedLines = <SketchLineView>[];
    final capturedCircles = <SketchCircleView>[];
    final capturedArcs = <SketchArcView>[];
    final capturedEllipses = <SketchEllipseView>[];
    final capturedEllipseArcs = <SketchEllipseArcView>[];
    final capturedSplines = <SketchSplineView>[];
    final capturedTexts = <SketchTextView>[];
    final capturedConstraints = <ConstraintDto>[];
    // Polygon/Slot/Rectangle have no SelectionKind (see the comment on
    // cascade.polygons' own deletion loop below), so they're captured
    // separately here rather than inside the toDelete switch below.
    final capturedPolygons = [for (final id in cascade.polygons) polygons[id]].whereType<SketchPolygonView>().toList();
    // A Slot's own radius isn't a field on SketchSlotView (unlike Polygon's
    // `sides`/Ellipse's `minorRadius`) - captured alongside it here, from
    // the still-live center1/a Points, since add_slot's own create call
    // needs it back as a plain double.
    final capturedSlots = <(SketchSlotView, double)>[];
    for (final id in cascade.slots) {
      final slot = slots[id];
      final center = slot == null ? null : points[slot.center1PointId];
      final rim = slot == null ? null : points[slot.aPointId];
      if (slot != null && center != null && rim != null) {
        capturedSlots.add((slot, math.sqrt(math.pow(rim.x - center.x, 2) + math.pow(rim.y - center.y, 2))));
      }
    }
    final capturedRectangles =
        [for (final id in cascade.rectangles) rectangles[id]].whereType<SketchRectangleView>().toList();
    for (final current in toDelete) {
      switch (current.kind) {
        case SelectionKind.line:
          final line = lines[current.id];
          if (line != null) capturedLines.add(line);
          break;
        case SelectionKind.circle:
          final circle = circles[current.id];
          if (circle != null) capturedCircles.add(circle);
          break;
        case SelectionKind.arc:
          final arc = arcs[current.id];
          if (arc != null) capturedArcs.add(arc);
          break;
        case SelectionKind.ellipse:
          final ellipse = ellipses[current.id];
          if (ellipse != null) capturedEllipses.add(ellipse);
          break;
        case SelectionKind.ellipseArc:
          final ellipseArc = ellipseArcs[current.id];
          if (ellipseArc != null) capturedEllipseArcs.add(ellipseArc);
          break;
        case SelectionKind.spline:
          final spline = splines[current.id];
          if (spline != null) capturedSplines.add(spline);
          break;
        case SelectionKind.text:
          final text = texts[current.id];
          if (text != null) capturedTexts.add(text);
          break;
        case SelectionKind.point:
          final point = points[current.id];
          if (point != null) capturedPoints.add(point);
          break;
        case SelectionKind.constraint:
          final constraint = constraints[current.id];
          if (constraint != null) capturedConstraints.add(constraint);
          break;
        case SelectionKind.patternInstance:
        case SelectionKind.mirrorInstance:
          // Never actually reached - [computeDeleteCascade] never adds
          // either kind to [toDelete] (see its own doc comment); a Pattern/
          // Mirror instance is deleted via [deletePatternInstanceById]/
          // [deleteMirrorInstanceById] instead, dispatched directly by
          // `sketch_ribbon.dart`'s own Delete action for those kinds.
          break;
      }
    }

    await _runGuarded(() async {
      // Backend rejects deleting a Point still referenced by a Line/Circle/
      // Arc/Ellipse/Spline/Text, and a Line/Circle/Arc/Ellipse/Spline/Text
      // can itself still be referenced by a Constraint - so deletion must
      // run in the reverse of creation/dependency order (Constraints, then
      // Lines/Circles/Arcs/Ellipses/Splines/Texts, then Points), regardless
      // of the order entities happened to be selected/tapped in. Mirrors
      // [_restoreDeletedEntities]'s own (forward) Points ->
      // Lines/Circles/Arcs/Ellipses/Splines/Texts -> Constraints ordering.
      final constraintsToDelete = toDelete.where((s) => s.kind == SelectionKind.constraint);
      final shapesToDelete = toDelete.where(
        (s) =>
            s.kind == SelectionKind.line ||
            s.kind == SelectionKind.circle ||
            s.kind == SelectionKind.arc ||
            s.kind == SelectionKind.ellipse ||
            s.kind == SelectionKind.ellipseArc ||
            s.kind == SelectionKind.spline ||
            s.kind == SelectionKind.text,
      );
      final pointsToDelete = toDelete.where((s) => s.kind == SelectionKind.point);
      // On-device feedback ("when deleting lines, curves, trimming I end
      // up with floating, redundant points"): every shape-delete call
      // below now also auto-prunes whichever of its own defining Points
      // nothing else references anymore (`Sketch._prune_orphaned_points`)
      // - `autoPrunedPointIds` tracks every id reported that way across
      // this whole batch, so (a) `pointsToDelete`'s own explicit deletes
      // further below can skip any id a shape-delete already removed
      // server-side (calling `DELETE .../points/{id}` on an id that's
      // already gone would 404 and abort the whole cascade), and (b) each
      // one's pre-delete view gets folded into `capturedPoints` for undo,
      // exactly like every other Point this cascade explicitly deletes -
      // `computeDeleteCascade` can't have known about these ahead of time,
      // since whether a given Point becomes orphaned is a property of the
      // *result* of deleting its owning shape(s), not of the selection.
      // Declared before the Polygon/Slot/Rectangle loops below (not just
      // shapesToDelete's own loop further down) - bug fix (on-device
      // feedback: "Server returned 404: Point not found" after Select All
      // then Delete on a Slot): those loops' own delete_polygon/delete_
      // slot/delete_rectangle calls prune orphaned corner/centre Points
      // server-side too, exactly like delete_line/delete_circle/etc.
      // already did - Select All puts every one of those same Points
      // directly in pointsToDelete as well, and without feeding their
      // pruned ids through here too, the explicit per-Point delete below
      // would blindly retry one the shape's own cascade had already
      // removed.
      final autoPrunedPointIds = <String>{};
      final alreadyCapturedPointIds = capturedPoints.map((p) => p.id).toSet();
      void applyPrunedPoints(List<String> prunedPointIds) {
        for (final pointId in prunedPointIds) {
          // A point already directly in the selection (so already
          // captured, pre-delete, by the loop above this one) must not be
          // captured a second time here - it would otherwise be recreated
          // twice on undo.
          if (!alreadyCapturedPointIds.contains(pointId)) {
            final point = points[pointId];
            if (point != null) capturedPoints.add(point);
          }
          points.remove(pointId);
          autoPrunedPointIds.add(pointId);
        }
      }

      // Polygon isn't independently tap-selectable (no SelectionKind.polygon
      // - only its own vertex Points/edge Lines are, same as it always was
      // before it became a real entity), so it isn't routed through the
      // generic toDelete/SketchSelection list above - deleted directly here
      // instead, in the same "before its own Points" dependency slot
      // shapesToDelete already occupies. delete_polygon cascades its own
      // radius/equal-radius/equal-length/angle constraints server-side
      // regardless of whether this client's local cascade computation
      // identified them individually - refreshConstraints() below re-syncs
      // the local cache afterward, same as every other entity's own
      // internal constraints already rely on.
      for (final id in cascade.polygons) {
        final polygon = polygons[id];
        applyPrunedPoints(await _api.deletePolygon(_sketchId!, id));
        polygons.remove(id);
        // Same reasoning as the Slot/Rectangle blocks below: delete_polygon
        // cascades its own edge/radial Lines and reference Circles
        // server-side, but computeDeleteCascade never lists them (they're
        // deliberately excluded to avoid a redundant/404ing delete call -
        // see that method's own doc comment), so nothing else prunes them
        // from these local maps. Left stale, a later selectAll() would
        // still pick up their (already backend-deleted) ids, and deleting
        // that selection would then 404 with "line not found".
        if (polygon != null) {
          for (final lineId in polygon.lineIds) {
            lines.remove(lineId);
          }
          for (final lineId in polygon.radialLineIds) {
            lines.remove(lineId);
          }
          final circumscribedCircleId = polygon.circumscribedCircleId;
          if (circumscribedCircleId != null) circles.remove(circumscribedCircleId);
          final inscribedCircleId = polygon.inscribedCircleId;
          if (inscribedCircleId != null) circles.remove(inscribedCircleId);
        }
      }
      // Bug fix (on-device feedback: "select all > delete doesn't work on
      // polygons, says constraint not found"): delete_polygon cascades its
      // own radius/equal-radius/equal-length/angle constraints server-side
      // (see the comment above) - if computeDeleteCascade also
      // independently identified one of those same constraint ids (e.g.
      // because the Polygon's own vertex Points/edge Lines were directly
      // in the selection too, which "select all" always includes), the
      // explicit deleteConstraint call below 404'd on an id the polygon's
      // own server-side cascade had already removed. Re-fetching here
      // (only when a polygon was actually involved, to avoid an
      // unnecessary round-trip otherwise) keeps the containsKey check just
      // below honest about what's actually still there to delete.
      if (cascade.polygons.isNotEmpty) {
        await _refreshConstraints();
      }
      // Slot/Rectangle have no SelectionKind either - same reasoning and
      // same "delete server-side, then re-sync constraints" pattern as the
      // Polygon block above. On-device feedback ("some points are not
      // deleting because they are part of a slot but the slot has been
      // deleted"): before this cascade.slots/cascade.rectangles existed at
      // all, deleting a Slot's/Rectangle's own Arc/Line (or a Point pulling
      // one in) never deleted the owning entity itself - it stayed behind
      // server-side, still referencing those same Points, permanently
      // blocking their deletion afterward.
      for (final id in cascade.slots) {
        final slot = slots[id];
        applyPrunedPoints(await _api.deleteSlot(_sketchId!, id));
        slots.remove(id);
        // The generic shapesToDelete loop below never sees these ids -
        // computeDeleteCascade already dedup'd them out of cascade.lines/
        // cascade.arcs (delete_slot cascades them server-side) - so they'd
        // otherwise linger as stale entries in the local lines/arcs maps
        // even though the backend has already dropped them, exactly
        // mirroring _clickSlotTool's own creation-undo cleanup.
        if (slot != null) {
          for (final entityId in [slot.centerlineId, slot.arc1Id, slot.arc2Id]) {
            arcs.remove(entityId);
            lines.remove(entityId);
          }
          lines.remove(slot.line1Id);
          lines.remove(slot.line2Id);
          for (final chordId in slot.chordIds ?? const <String>[]) {
            lines.remove(chordId);
          }
        }
      }
      if (cascade.slots.isNotEmpty) {
        await _refreshConstraints();
      }
      for (final id in cascade.rectangles) {
        final rectangle = rectangles[id];
        applyPrunedPoints(await _api.deleteRectangle(_sketchId!, id));
        rectangles.remove(id);
        // Same reasoning as the Slot block above.
        if (rectangle != null) {
          for (final lineId in rectangle.lineIds) {
            lines.remove(lineId);
          }
          final diagonalLineId = rectangle.diagonalLineId;
          if (diagonalLineId != null) lines.remove(diagonalLineId);
          final diagonal2LineId = rectangle.diagonal2LineId;
          if (diagonal2LineId != null) lines.remove(diagonal2LineId);
        }
      }
      if (cascade.rectangles.isNotEmpty) {
        await _refreshConstraints();
      }

      // On-device feedback ("cascadeing deletion needs more finesse. if an
      // entity from a rectangle, slot, polygon is deleted it should
      // collapse into lines and constraints"): a wrapper that only had
      // *some* of its own Points/Lines/Arcs directly deleted this batch
      // (computeDeleteCascade's [collapsedPolygons]/[collapsedSlots]/
      // [collapsedRectangles], as opposed to [cascade.polygons]/[slots]/
      // [rectangles] above, whose selection already independently covered
      // every one of a wrapper's own pieces) must NOT cascade-delete the
      // rest - those survive untouched, already scheduled for deletion (or
      // not) individually via the ordinary shapesToDelete/pointsToDelete
      // loops below exactly like any other standalone Line/Arc/Point.
      // Collapsing here (before those loops) only discards the now-
      // meaningless wrapper bookkeeping record itself, early enough that a
      // Point blocked solely by that record (Sketch._point_deletion_
      // blocker) is unblocked in time for its own delete_point call
      // further below. No pruned points to fold in - unlike delete_
      // polygon/delete_slot/delete_rectangle, collapse never deletes
      // anything besides the wrapper record.
      //
      // Undo does not restore the wrapper record itself here (see
      // deleteSelected's own doc comment for why - there is no backend
      // primitive to reattach a Polygon/Slot/Rectangle wrapper to already-
      // existing geometry) - the surviving/deleted Points/Lines/Arcs and
      // Constraints undo normally, generically, exactly as if this had
      // never been part of a shape; only the "this is a smart Rectangle/
      // Slot/Polygon for corner-drag purposes" bookkeeping is not brought
      // back.
      for (final id in cascade.collapsedPolygons) {
        await _api.collapsePolygon(_sketchId!, id);
        polygons.remove(id);
      }
      for (final id in cascade.collapsedSlots) {
        await _api.collapseSlot(_sketchId!, id);
        slots.remove(id);
      }
      for (final id in cascade.collapsedRectangles) {
        await _api.collapseRectangle(_sketchId!, id);
        rectangles.remove(id);
      }

      for (final current in [...constraintsToDelete, ...shapesToDelete]) {
        switch (current.kind) {
          case SelectionKind.constraint:
            if (!constraints.containsKey(current.id)) break;
            await _api.deleteConstraint(_sketchId!, current.id);
            constraints.remove(current.id);
            break;
          case SelectionKind.line:
            applyPrunedPoints(await _api.deleteLine(_sketchId!, current.id));
            lines.remove(current.id);
            break;
          case SelectionKind.circle:
            applyPrunedPoints(await _api.deleteCircle(_sketchId!, current.id));
            circles.remove(current.id);
            break;
          case SelectionKind.arc:
            applyPrunedPoints(await _api.deleteArc(_sketchId!, current.id));
            arcs.remove(current.id);
            break;
          case SelectionKind.ellipse:
            final ellipse = ellipses[current.id];
            applyPrunedPoints(await _api.deleteEllipse(_sketchId!, current.id));
            ellipses.remove(current.id);
            if (ellipse != null) {
              lines.remove(ellipse.majorAxisLineId);
              lines.remove(ellipse.minorAxisLineId);
            }
            break;
          case SelectionKind.ellipseArc:
            final ellipseArc = ellipseArcs[current.id];
            applyPrunedPoints(await _api.deleteEllipseArc(_sketchId!, current.id));
            ellipseArcs.remove(current.id);
            if (ellipseArc != null) {
              lines.remove(ellipseArc.majorAxisLineId);
              lines.remove(ellipseArc.minorAxisLineId);
            }
            break;
          case SelectionKind.spline:
            applyPrunedPoints(await _api.deleteSpline(_sketchId!, current.id));
            splines.remove(current.id);
            break;
          case SelectionKind.text:
            applyPrunedPoints(await _api.deleteText(_sketchId!, current.id));
            texts.remove(current.id);
            break;
          case SelectionKind.point:
            break; // unreachable - constraintsToDelete/shapesToDelete never contain a point.
          case SelectionKind.patternInstance:
          case SelectionKind.mirrorInstance:
            break; // unreachable - see [computeDeleteCascade]'s own doc comment.
        }
      }
      for (final current in pointsToDelete) {
        if (autoPrunedPointIds.contains(current.id)) continue;
        await _api.deletePoint(_sketchId!, current.id);
        points.remove(current.id);
      }
      _pushUndo(() => _restoreDeletedEntities(
            capturedPoints,
            capturedLines,
            capturedCircles,
            capturedArcs,
            capturedEllipses,
            capturedEllipseArcs,
            capturedPolygons,
            capturedSlots,
            capturedRectangles,
            capturedSplines,
            capturedTexts,
            capturedConstraints,
          ));
      // Bug-fix round 2: always re-solve/refresh here, not just when a
      // Constraint was directly in the selection (the old behaviour).
      // Deleting a Circle also cascades to remove its own radius
      // DistanceConstraint server-side (see Sketch.delete_circle) - that
      // changes the system's degrees of freedom exactly as much as an
      // explicit Constraint deletion does, but the old conditional only
      // looked at what the user actually selected, so this case fell
      // through it and left `_dof`/`isUnderConstrained` (and so the "fully
      // constrained" indicator) stale until some *other* mutation happened
      // to trigger a fresh solve.
      await _solveAndTrackDof();
      _selectionSet.clear();
      _ribbonVisible = false;
    });
  }

  /// [deleteSelected]'s undo: recreates every captured entity in dependency
  /// order (Points, then Lines/Circles, then Constraints) since the backend
  /// always assigns fresh ids to a recreated entity - [idMap] tracks each
  /// old id -> new id as Points/Lines/Circles are recreated, so the Lines/
  /// Circles/Constraints recreated after them substitute the right (new) id
  /// for whichever endpoint they referenced; an id with no entry in [idMap]
  /// was never deleted, so the original id is still valid as-is.
  Future<void> _restoreDeletedEntities(
    List<SketchPointView> capturedPoints,
    List<SketchLineView> capturedLines,
    List<SketchCircleView> capturedCircles,
    List<SketchArcView> capturedArcs,
    List<SketchEllipseView> capturedEllipses,
    List<SketchEllipseArcView> capturedEllipseArcs,
    List<SketchPolygonView> capturedPolygons,
    List<(SketchSlotView, double)> capturedSlots,
    List<SketchRectangleView> capturedRectangles,
    List<SketchSplineView> capturedSplines,
    List<SketchTextView> capturedTexts,
    List<ConstraintDto> capturedConstraints,
  ) async {
    final idMap = <String, String>{};

    for (final point in capturedPoints) {
      final created = await _api.createPoint(_sketchId!, point.x, point.y, number: _api.numberOf(point.id));
      idMap[point.id] = created.id;
      points[created.id] = SketchPointView(id: created.id, x: created.x, y: created.y);
    }
    for (final line in capturedLines) {
      final created = await _api.createLine(
        _sketchId!,
        idMap[line.startPointId] ?? line.startPointId,
        idMap[line.endPointId] ?? line.endPointId,
        construction: line.construction, number: _api.numberOf(line.id),
      );
      idMap[line.id] = created.id;
      lines[created.id] = SketchLineView(
        id: created.id,
        startPointId: created.startPointId,
        endPointId: created.endPointId,
        construction: created.construction,
      );
    }
    for (final circle in capturedCircles) {
      final created = await _api.createCircle(
        _sketchId!,
        idMap[circle.centerPointId] ?? circle.centerPointId,
        idMap[circle.radiusPointId] ?? circle.radiusPointId,
        construction: circle.construction, number: _api.numberOf(circle.id),
      );
      idMap[circle.id] = created.id;
      _noteStructural(created.id, created.structuralConstraintIds);
      circles[created.id] = SketchCircleView(
        id: created.id,
        centerPointId: created.centerPointId,
        radiusPointId: created.radiusPointId,
        construction: created.construction,
        cardinalPointIds: created.cardinalPointIds,
      );
      // The four cardinal Points are always freshly created server-side
      // (see Circle.cardinal_point_ids' own docstring) - same
      // fetch-and-cache as Ellipse's own minor/negative-tip Points above.
      for (final id in created.cardinalPointIds) {
        final point = await _api.getPoint(_sketchId!, id);
        points[point.id] = SketchPointView(id: point.id, x: point.x, y: point.y);
      }
    }
    for (final arc in capturedArcs) {
      final created = await _api.createArc(
        _sketchId!,
        idMap[arc.centerPointId] ?? arc.centerPointId,
        idMap[arc.startPointId] ?? arc.startPointId,
        idMap[arc.endPointId] ?? arc.endPointId,
        construction: arc.construction, number: _api.numberOf(arc.id),
      );
      idMap[arc.id] = created.id;
      _noteStructural(created.id, created.structuralConstraintIds);
      arcs[created.id] = SketchArcView(
        id: created.id,
        centerPointId: created.centerPointId,
        startPointId: created.startPointId,
        endPointId: created.endPointId,
        construction: created.construction,
      );
    }
    for (final ellipse in capturedEllipses) {
      final created = await _api.createEllipse(
        _sketchId!,
        idMap[ellipse.centerPointId] ?? ellipse.centerPointId,
        idMap[ellipse.majorPointId] ?? ellipse.majorPointId,
        ellipse.minorRadius,
        construction: ellipse.construction, number: _api.numberOf(ellipse.id),
      );
      idMap[ellipse.id] = created.id;
      _noteStructural(created.id, created.structuralConstraintIds);
      ellipses[created.id] = SketchEllipseView(
        id: created.id,
        centerPointId: created.centerPointId,
        majorPointId: created.majorPointId,
        majorPointNegId: created.majorPointNegId,
        minorPointId: created.minorPointId,
        minorPointNegId: created.minorPointNegId,
        majorAxisLineId: created.majorAxisLineId,
        minorAxisLineId: created.minorAxisLineId,
        minorRadius: created.minorRadius,
        construction: created.construction,
      );
      lines[created.majorAxisLineId] = SketchLineView(
        id: created.majorAxisLineId,
        startPointId: created.majorPointNegId,
        endPointId: created.majorPointId,
        construction: true,
      );
      lines[created.minorAxisLineId] = SketchLineView(
        id: created.minorAxisLineId,
        startPointId: created.minorPointNegId,
        endPointId: created.minorPointId,
        construction: true,
      );
      // The new minor-axis and negative-tip Points aren't locally known
      // yet - see the main Ellipse-tool creation flow's own comment for
      // why this needs an explicit fetch.
      for (final id in [created.minorPointId, created.majorPointNegId, created.minorPointNegId]) {
        final point = await _api.getPoint(_sketchId!, id);
        points[point.id] = SketchPointView(id: point.id, x: point.x, y: point.y);
      }
    }
    // Start/end angle aren't stored on SketchEllipseArcView (see that
    // class's own doc comment, mirroring the backend's EllipseArc) - re-
    // derived here from each captured Point's own pre-delete (x, y), the
    // same ellipse-parametric-angle formula as the backend's own
    // EllipseArc.local_angle, so createEllipseArc below can place a new
    // start/end Point back on the curve at (very close to, modulo floating-
    // point round-trip through atan2/cos/sin - acceptable for an undo
    // restore, same tolerance every other recomputed-not-replayed field
    // here already accepts) the original position.
    final capturedPointsById = {for (final p in capturedPoints) p.id: p};
    double ellipseLocalAngle(
      SketchPointView center,
      SketchPointView major,
      double minorRadius,
      SketchPointView point,
    ) {
      final majorRadius = math.sqrt(math.pow(major.x - center.x, 2) + math.pow(major.y - center.y, 2));
      final rotation = math.atan2(major.y - center.y, major.x - center.x);
      final dx = point.x - center.x, dy = point.y - center.y;
      final cosR = math.cos(-rotation), sinR = math.sin(-rotation);
      final u = dx * cosR - dy * sinR;
      final v = dx * sinR + dy * cosR;
      return math.atan2(v / minorRadius, u / majorRadius);
    }

    for (final ellipseArc in capturedEllipseArcs) {
      final center = capturedPointsById[ellipseArc.centerPointId];
      final major = capturedPointsById[ellipseArc.majorPointId];
      final start = capturedPointsById[ellipseArc.startPointId];
      final end = capturedPointsById[ellipseArc.endPointId];
      if (center == null || major == null || start == null || end == null) continue;
      final created = await _api.createEllipseArc(
        _sketchId!,
        idMap[ellipseArc.centerPointId] ?? ellipseArc.centerPointId,
        idMap[ellipseArc.majorPointId] ?? ellipseArc.majorPointId,
        ellipseArc.minorRadius,
        ellipseLocalAngle(center, major, ellipseArc.minorRadius, start),
        ellipseLocalAngle(center, major, ellipseArc.minorRadius, end),
        construction: ellipseArc.construction, number: _api.numberOf(ellipseArc.id),
      );
      idMap[ellipseArc.id] = created.id;
      _noteStructural(created.id, created.structuralConstraintIds);
      ellipseArcs[created.id] = SketchEllipseArcView(
        id: created.id,
        centerPointId: created.centerPointId,
        majorPointId: created.majorPointId,
        minorPointId: created.minorPointId,
        startPointId: created.startPointId,
        endPointId: created.endPointId,
        majorAxisLineId: created.majorAxisLineId,
        minorAxisLineId: created.minorAxisLineId,
        minorRadius: created.minorRadius,
        construction: created.construction,
      );
      lines[created.majorAxisLineId] = SketchLineView(
        id: created.majorAxisLineId,
        startPointId: created.centerPointId,
        endPointId: created.majorPointId,
        construction: true,
      );
      lines[created.minorAxisLineId] = SketchLineView(
        id: created.minorAxisLineId,
        startPointId: created.centerPointId,
        endPointId: created.minorPointId,
        construction: true,
      );
      // The new minor/start/end Points aren't locally known yet - same
      // reasoning as the Ellipse restore block above.
      for (final id in [created.minorPointId, created.startPointId, created.endPointId]) {
        final point = await _api.getPoint(_sketchId!, id);
        points[point.id] = SketchPointView(id: point.id, x: point.x, y: point.y);
      }
    }
    for (final polygon in capturedPolygons) {
      final created = await _api.createPolygon(
        _sketchId!,
        idMap[polygon.centerPointId] ?? polygon.centerPointId,
        idMap[polygon.vertexPointIds[0]] ?? polygon.vertexPointIds[0],
        polygon.sides,
        construction: polygon.construction,
        referenceCircles: polygon.circumscribedCircleId != null, number: _api.numberOf(polygon.id),
      );
      idMap[polygon.id] = created.id;
      // Reference circles are recreated with the polygon (they are no longer
      // captured as ordinary circles), so constraints on them follow the new ids.
      final oldCircumscribed = polygon.circumscribedCircleId;
      final newCircumscribed = created.circumscribedCircleId;
      if (oldCircumscribed != null && newCircumscribed != null) idMap[oldCircumscribed] = newCircumscribed;
      final oldInscribed = polygon.inscribedCircleId;
      final newInscribed = created.inscribedCircleId;
      if (oldInscribed != null && newInscribed != null) idMap[oldInscribed] = newInscribed;
      polygons[created.id] = SketchPolygonView(
        id: created.id,
        centerPointId: created.centerPointId,
        vertexPointIds: created.vertexPointIds,
        lineIds: created.lineIds,
        radialLineIds: created.radialLineIds,
        sides: created.sides,
        construction: created.construction,
        circumscribedCircleId: created.circumscribedCircleId,
        inscribedCircleId: created.inscribedCircleId,
        structuralConstraintIds: created.structuralConstraintIds.toSet(),
      );
      for (var i = 0; i < created.lineIds.length; i++) {
        lines[created.lineIds[i]] = SketchLineView(
          id: created.lineIds[i],
          startPointId: created.vertexPointIds[i],
          endPointId: created.vertexPointIds[(i + 1) % created.vertexPointIds.length],
        );
      }
      for (var i = 0; i < created.radialLineIds.length; i++) {
        lines[created.radialLineIds[i]] = SketchLineView(
          id: created.radialLineIds[i],
          startPointId: created.centerPointId,
          endPointId: created.vertexPointIds[i],
          construction: true,
        );
      }
      // Vertex 0 is the (already-restored) first vertex passed above -
      // vertices 1..sides-1 are freshly created server-side by
      // add_polygon and aren't locally known yet, same as Ellipse's own
      // minor/negative-tip Points above.
      for (final id in created.vertexPointIds.skip(1)) {
        final point = await _api.getPoint(_sketchId!, id);
        points[point.id] = SketchPointView(id: point.id, x: point.x, y: point.y);
      }
      await _loadPolygonReferenceCircles(created);
    }
    for (final (slot, radius) in capturedSlots) {
      final created = await _api.createSlot(
        _sketchId!,
        idMap[slot.center1PointId] ?? slot.center1PointId,
        idMap[slot.center2PointId] ?? slot.center2PointId,
        radius,
        construction: slot.construction, number: _api.numberOf(slot.id),
      );
      idMap[slot.id] = created.id;
      _noteStructural(created.id, created.structuralConstraintIds);
      slots[created.id] = SketchSlotView(
        id: created.id,
        center1PointId: created.center1PointId,
        center2PointId: created.center2PointId,
        centerlineId: created.centerlineId,
        arc1Id: created.arc1Id,
        arc2Id: created.arc2Id,
        line1Id: created.line1Id,
        line2Id: created.line2Id,
        aPointId: created.aPointId,
        bPointId: created.bPointId,
        cPointId: created.cPointId,
        dPointId: created.dPointId,
        construction: created.construction,
        chord1Id: created.chord1Id,
        chord2Id: created.chord2Id,
      );
      lines[created.centerlineId] = SketchLineView(
        id: created.centerlineId,
        startPointId: created.center1PointId,
        endPointId: created.center2PointId,
        construction: true,
      );
      arcs[created.arc1Id] = SketchArcView(
        id: created.arc1Id,
        centerPointId: created.center1PointId,
        startPointId: created.aPointId,
        endPointId: created.bPointId,
      );
      arcs[created.arc2Id] = SketchArcView(
        id: created.arc2Id,
        centerPointId: created.center2PointId,
        startPointId: created.cPointId,
        endPointId: created.dPointId,
      );
      lines[created.line1Id] =
          SketchLineView(id: created.line1Id, startPointId: created.bPointId, endPointId: created.cPointId);
      lines[created.line2Id] =
          SketchLineView(id: created.line2Id, startPointId: created.dPointId, endPointId: created.aPointId);
      _addSlotChordLines(created.chord1Id, created.chord2Id, created);
      // The 4 corners are freshly created server-side by add_slot and
      // aren't locally known yet, same as Polygon's own extra vertices.
      for (final id in [created.aPointId, created.bPointId, created.cPointId, created.dPointId]) {
        final point = await _api.getPoint(_sketchId!, id);
        points[point.id] = SketchPointView(id: point.id, x: point.x, y: point.y);
      }
    }
    for (final rectangle in capturedRectangles) {
      final cornerIds = [for (final id in rectangle.cornerPointIds) idMap[id] ?? id];
      final created = await _api.createRectangle(
        _sketchId!,
        cornerIds,
        axisAligned: rectangle.axisAligned,
        construction: rectangle.construction, number: _api.numberOf(rectangle.id),
      );
      idMap[rectangle.id] = created.id;
      _noteStructural(created.id, created.structuralConstraintIds);
      rectangles[created.id] = SketchRectangleView(
        id: created.id,
        cornerPointIds: created.cornerPointIds,
        lineIds: created.lineIds,
        axisAligned: created.axisAligned,
        centerPointId: created.centerPointId,
        diagonalLineId: created.diagonalLineId,
        diagonal2LineId: created.diagonal2LineId,
        construction: created.construction,
      );
      for (var i = 0; i < 4; i++) {
        lines[created.lineIds[i]] = SketchLineView(
          id: created.lineIds[i],
          startPointId: cornerIds[i],
          endPointId: cornerIds[(i + 1) % 4],
        );
      }
      final diagonalLineId = created.diagonalLineId;
      if (diagonalLineId != null) {
        lines[diagonalLineId] =
            SketchLineView(id: diagonalLineId, startPointId: cornerIds[0], endPointId: cornerIds[2], construction: true);
      }
      final diagonal2LineId = created.diagonal2LineId;
      if (diagonal2LineId != null) {
        lines[diagonal2LineId] =
            SketchLineView(id: diagonal2LineId, startPointId: cornerIds[1], endPointId: cornerIds[3], construction: true);
      }
      // The centre Point (axis-aligned only) is freshly created server-side
      // and isn't locally known yet, same as Slot's own corners above.
      final centerId = created.centerPointId;
      if (centerId != null) {
        final point = await _api.getPoint(_sketchId!, centerId);
        points[point.id] = SketchPointView(id: point.id, x: point.x, y: point.y);
      }
    }
    for (final spline in capturedSplines) {
      // Unlike Circle/Arc/Ellipse, only the through-points are passed
      // back in - the backend always creates a fresh set of
      // control-handle Points for a new Spline (see Sketch.add_spline),
      // so the originals' own ids/positions aren't recreated or reused.
      final created = await _api.createSpline(
        _sketchId!,
        [for (final id in spline.throughPointIds) idMap[id] ?? id],
        construction: spline.construction, number: _api.numberOf(spline.id),
      );
      idMap[spline.id] = created.id;
      // Same fetch-and-cache as [finishSpline] - these fresh control-handle
      // Points are new to the client; fetched eagerly here so they're
      // available for immediate local use before [_refreshAllPoints] (called
      // after this by [undo]) resolves, even though that call would also
      // pick them up itself now.
      for (final id in created.controlPointIds) {
        final point = await _api.getPoint(_sketchId!, id);
        points[id] = SketchPointView(id: point.id, x: point.x, y: point.y);
      }
      splines[created.id] = SketchSplineView(
        id: created.id,
        throughPointIds: created.throughPointIds,
        controlPointIds: created.controlPointIds,
        construction: created.construction,
      );
    }
    for (final text in capturedTexts) {
      final created = await _api.createText(
        _sketchId!,
        idMap[text.anchorPointId] ?? text.anchorPointId,
        text.fields,
        construction: text.construction,
        number: _api.numberOf(text.id),
      );
      idMap[text.id] = created.id;
      await _putText(created);
    }
    for (final constraint in capturedConstraints) {
      await _recreateConstraint(constraint, idMap);
    }
  }

  /// [_restoreDeletedEntities]'s per-subtype dispatcher - each
  /// [ConstraintDto] subtype needs a different [SketchApiClient]
  /// `create*Constraint` call, with its Point/Line ids substituted through
  /// [idMap] (falling back to the original id when it was never deleted).
  Future<void> _recreateConstraint(ConstraintDto dto, Map<String, String> idMap) async {
    String mapped(String id) => idMap[id] ?? id;
    // F4 / A1: the re-created constraint asks for the number it had, so its name (`D4`, `Coincident 2`) comes back with it.
    final number = _api.numberOf(dto.id);
    if (dto is VerticalConstraintDto) {
      await _api.createVerticalConstraint(_sketchId!, mapped(dto.lineId), number: number);
    } else if (dto is HorizontalConstraintDto) {
      await _api.createHorizontalConstraint(_sketchId!, mapped(dto.lineId), number: number);
    } else if (dto is AngleConstraintDto) {
      await _api.createAngleConstraint(
        _sketchId!,
        mapped(dto.line1Id),
        mapped(dto.line2Id),
        dto.angleDegrees, number: number,
      );
    } else if (dto is CoincidentConstraintDto) {
      await _api.createCoincidentConstraint(_sketchId!, mapped(dto.pointAId), mapped(dto.pointBId), number: number);
    } else if (dto is ParallelConstraintDto) {
      await _api.createParallelConstraint(_sketchId!, mapped(dto.line1Id), mapped(dto.line2Id), number: number);
    } else if (dto is PerpendicularConstraintDto) {
      await _api.createPerpendicularConstraint(_sketchId!, mapped(dto.line1Id), mapped(dto.line2Id), number: number);
    } else if (dto is EqualLengthConstraintDto) {
      await _api.createEqualLengthConstraint(_sketchId!, mapped(dto.line1Id), mapped(dto.line2Id), number: number);
    } else if (dto is CollinearConstraintDto) {
      await _api.createCollinearConstraint(_sketchId!, mapped(dto.line1Id), mapped(dto.line2Id), number: number);
    } else if (dto is LineDistanceConstraintDto) {
      await _api.createLineDistanceConstraint(
        _sketchId!,
        mapped(dto.line1Id),
        mapped(dto.line2Id),
        dto.distance, number: number,
      );
    } else if (dto is PointLineDistanceConstraintDto) {
      await _api.createPointLineDistanceConstraint(
        _sketchId!,
        mapped(dto.pointId),
        mapped(dto.lineId),
        dto.distance, number: number,
      );
    } else if (dto is AtMidpointConstraintDto) {
      await _api.createAtMidpointConstraint(_sketchId!, mapped(dto.pointId), mapped(dto.lineId), number: number);
    } else if (dto is DistanceConstraintDto) {
      await _api.createDistanceConstraint(
        _sketchId!,
        mapped(dto.pointAId),
        mapped(dto.pointBId),
        dto.distance,
        orientation: dto.orientation, number: number,
      );
    }
  }

  /// The currently selected single Constraint's editable numeric value
  /// (Distance's `distance`, Angle's `angle_degrees`, or a Line/Point-Line
  /// distance's own `distance`), or null if the selection isn't exactly one
  /// Constraint, or that Constraint has no value (Vertical/Horizontal) -
  /// drives the ribbon's change-value editor (new work package item 3).
  ///
  /// Bug fix (on-device feedback: "before this work any dimension could be
  /// edited... this has been lost on certain dimension types"): confirmed
  /// pre-existing (this getter never covered `LineDistanceConstraintDto`/
  /// `PointLineDistanceConstraintDto` even before this session's rendering
  /// work), not a regression - just far more noticeable now that both
  /// dimension kinds render as real, prominent extension-line dimensions
  /// instead of a barely-visible floating chip. The backend's own PATCH
  /// endpoint (`update_constraint_value`) already supported
  /// `LineDistanceConstraint`; `PointLineDistanceConstraint` needed a
  /// matching backend fix too (see that endpoint's own updated switch).
  double? get selectedConstraintValue {
    if (_selectionSet.length != 1 || _selectionSet.first.kind != SelectionKind.constraint) {
      return null;
    }
    final constraint = constraints[_selectionSet.first.id];
    if (constraint == null) return _selectedOffsetGroupValue;
    if (constraint is DistanceConstraintDto) return constraint.distance;
    if (constraint is AngleConstraintDto) return constraint.angleDegrees;
    if (constraint is LineDistanceConstraintDto) return constraint.distance;
    if (constraint is PointLineDistanceConstraintDto) return constraint.distance;
    if (isLaidOutDimension(constraint)) return storedDimensionValue(constraint);
    return null;
  }

  /// Whether [selectedConstraintValue] has a value worth showing an editor
  /// for - false (not just null) for a non-Constraint or no selection too,
  /// so the ribbon can use this directly as a render condition.
  bool get selectedConstraintHasValue => selectedConstraintValue != null;

  /// Whether the selected single Constraint is an Angle (drives the
  /// ribbon's value-editor suffix, "°" vs "mm").
  bool get selectedConstraintIsAngle {
    if (_selectionSet.length != 1 || _selectionSet.first.kind != SelectionKind.constraint) {
      return false;
    }
    final constraint = constraints[_selectionSet.first.id];
    return constraint is AngleConstraintDto || (constraint != null && isAngularDimension(constraint));
  }

  /// The selected single Constraint's id, if it's a circle radius/diameter
  /// dimension (see [circleForDistanceConstraint]) - drives the ribbon's
  /// Radius/Diameter toggle, matching [selectedConstraintValue]'s
  /// single-Constraint-selection gating exactly.
  String? get selectedRadiusDiameterConstraintId {
    if (_selectionSet.length != 1 || _selectionSet.first.kind != SelectionKind.constraint) {
      return null;
    }
    final id = _selectionSet.first.id;
    final constraint = constraints[id];
    if (constraint is DistanceConstraintDto && isRadiusDistanceConstraint(constraint)) {
      return id;
    }
    return null;
  }

  /// [lineId]'s current length in sketch units, or null if it isn't a known
  /// Line - drives Stage 19b item 6's "Set Length" dialog's pre-filled
  /// value.
  double? lineLength(String lineId) {
    final line = lines[lineId];
    if (line == null) return null;
    final start = points[line.startPointId];
    final end = points[line.endPointId];
    if (start == null || end == null) return null;
    return math.sqrt(math.pow(end.x - start.x, 2) + math.pow(end.y - start.y, 2));
  }

  /// Stage 19b item 6's ribbon "Set Length" action: the same flow
  /// [confirmGhostValue]'s `length` ghost would run (a plain
  /// `DistanceConstraint` between the Line's two endpoints - the backend's
  /// only way to represent a Line's length, see [_buildLineLengthGhost]),
  /// callable directly from the ribbon without first entering Dimension mode
  /// and tapping the ghost label.
  Future<void> setLineLength(String lineId, double value) async {
    if (_busy || _sketchId == null) return;
    final line = lines[lineId];
    if (line == null) return;
    final pointAId = line.startPointId;
    final pointBId = line.endPointId;

    await _runGuarded(() async {
      final existing = _findDistanceConstraint(pointAId, pointBId);
      // See [autoFitRequestToken]'s own doc comment - must be read *before*
      // the mutation below, since confirming this value is what would make
      // it no longer "first".
      final isFirstDimension = _isFirstDimension(existing?.id ?? '');
      var solved = false;
      if (existing != null) {
        final oldValue = existing.distance;
        await _api.updateConstraintValue(_sketchId!, existing.id, value);
        _pushUndo(() async => _api.updateConstraintValue(_sketchId!, existing.id, oldValue));
      } else {
        final constraint = await _api.createDistanceConstraint(_sketchId!, pointAId, pointBId, value);
        if (!await _solveKeeping([constraint.id], what: 'dimension')) return;
        solved = true;
        _pushUndo(() async => _api.deleteConstraint(_sketchId!, constraint.id));
      }
      // On-device feedback (bug fix): this used to only solve in the
      // new-constraint branch above - PATCHing an *existing* constraint's
      // value still re-solves server-side (update_constraint_value's own
      // response is a fresh SolveResultResponse), but this client's own
      // cached _dof/_lastSolveConverged (everything isFullyConstrained/
      // isUnderConstrained/the green-red coloring reads) never picked that
      // up, so it kept showing whatever the *previous* solve reported until
      // some later, unrelated mutation forced a fresh one - or the sketch
      // was closed and reopened, which does a full re-adopt.
      if (!solved) await _solveAndTrackDof();
      if (isFirstDimension) autoFitRequestToken++;
    });
  }

  /// PATCHes the selected single Constraint's value (new work package item
  /// 3's "change value" ribbon action) - mirrors [confirmGhostValue]'s
  /// PATCH-existing-constraint path, then deselects and closes the ribbon on
  /// success, same as every other constraint mutation (item 7).
  Future<void> updateSelectedConstraintValue(double value) async {
    if (_selectionSet.length != 1 || _busy || _sketchId == null) return;
    final current = _selectionSet.first;
    if (current.kind != SelectionKind.constraint) return;
    if (isOffsetGroupId(current.id)) {
      // W1: the linked offset's own dimension (its own route; a typed minus sign flips the side), then the same deselect as any other value edit.
      await updateOffsetGroupDistance(current.id, value);
      if (errorMessage == null) {
        _selectionSet.clear();
        _ribbonVisible = false;
        notifyListeners();
      }
      return;
    }

    final oldValue = selectedConstraintValue;
    // The label shows the magnitude only, so the typed number is a magnitude
    // too: it keeps the current side, a leading minus flips it.
    if (oldValue != null) value = resolveDimensionSign(value, oldValue);
    // See [autoFitRequestToken]'s own doc comment - only a DistanceConstraint
    // triggers the backend's whole-sketch scale (LineDistance/PointLine
    // Distance/Angle never do, regardless of [_isFirstDimension]), and must
    // be read before the mutation below changes what "first" means.
    final isFirstDimension = constraints[current.id] is DistanceConstraintDto && _isFirstDimension(current.id);
    await _runGuarded(() async {
      await _api.updateConstraintValue(_sketchId!, current.id, value);
      if (oldValue != null) {
        _pushUndo(() async => _api.updateConstraintValue(_sketchId!, current.id, oldValue));
      }
      // On-device feedback (bug fix): never called here at all, so editing
      // an existing Constraint's value via the ribbon left _dof/
      // _lastSolveConverged (and so isFullyConstrained/isUnderConstrained/
      // the green-red coloring) stuck on whatever the last unrelated solve
      // reported - see [setLineLength]'s own matching fix for the full
      // reasoning (update_constraint_value already re-solves server-side;
      // this client-side cache just never picked it up).
      await _solveAndTrackDof();
      if (isFirstDimension) autoFitRequestToken++;
      _selectionSet.clear();
      _ribbonVisible = false;
    });
  }

  /// Whether [selection] is a Line/Circle currently marked construction -
  /// drives the flyout's Make-Construction/Make-Solid toggle label. Null
  /// (rather than false) when there isn't exactly one Line/Circle selected,
  /// so the flyout knows not to show the toggle for a Point selection or a
  /// multi-entity selection.
  bool? get selectedIsConstruction {
    if (_selectionSet.length != 1) return null;
    return _constructionFlagOf(_selectionSet.first);
  }

  /// The one entity kind -> current-construction-flag lookup shared by
  /// [selectedIsConstruction], [availableConstructionToggles], and every
  /// construction-toggling method below - `null` for a kind with no such
  /// flag at all (Point/Constraint).
  bool? _constructionFlagOf(SketchSelection selection) => switch (selection.kind) {
        SelectionKind.line => isWorldAxisLine(selection.id) ? null : lines[selection.id]?.construction,
        SelectionKind.circle => circles[selection.id]?.construction,
        SelectionKind.arc => arcs[selection.id]?.construction,
        SelectionKind.ellipse => ellipses[selection.id]?.construction,
        SelectionKind.ellipseArc => ellipseArcs[selection.id]?.construction,
        SelectionKind.spline => splines[selection.id]?.construction,
        SelectionKind.text => texts[selection.id]?.construction,
        SelectionKind.point ||
        SelectionKind.constraint ||
        SelectionKind.patternInstance ||
        SelectionKind.mirrorInstance =>
          null,
      };

  /// Sets [target]'s construction flag to [construction] via the backend
  /// PATCH endpoint and updates local state - the single-entity core
  /// [toggleSelectedConstruction]/[setSelectedConstruction] both apply
  /// per target, factored out once those two calling shapes (exactly-one
  /// vs. every-applicable-entity-in-a-multi-selection) needed to share it.
  /// Caller's responsibility to wrap in [_runGuarded] and to have already
  /// confirmed [target]'s kind actually has a construction flag.
  Future<void> _applyConstruction(SketchSelection target, bool construction) async {
    switch (target.kind) {
      case SelectionKind.line:
        final updated = await _api.updateLine(_sketchId!, target.id, construction: construction);
        lines[target.id] = SketchLineView(
          id: updated.id,
          startPointId: updated.startPointId,
          endPointId: updated.endPointId,
          construction: updated.construction,
        );
      case SelectionKind.circle:
        final updated = await _api.updateCircle(_sketchId!, target.id, construction: construction);
        _noteStructural(updated.id, updated.structuralConstraintIds);
        circles[target.id] = SketchCircleView(
          id: updated.id,
          centerPointId: updated.centerPointId,
          radiusPointId: updated.radiusPointId,
          construction: updated.construction,
          cardinalPointIds: updated.cardinalPointIds,
        );
      case SelectionKind.arc:
        final updated = await _api.updateArc(_sketchId!, target.id, construction: construction);
        _noteStructural(updated.id, updated.structuralConstraintIds);
        arcs[target.id] = SketchArcView(
          id: updated.id,
          centerPointId: updated.centerPointId,
          startPointId: updated.startPointId,
          endPointId: updated.endPointId,
          construction: updated.construction,
        );
      case SelectionKind.ellipse:
        final updated = await _api.updateEllipse(_sketchId!, target.id, construction: construction);
        _noteStructural(updated.id, updated.structuralConstraintIds);
        ellipses[target.id] = SketchEllipseView(
          id: updated.id,
          centerPointId: updated.centerPointId,
          majorPointId: updated.majorPointId,
          majorPointNegId: updated.majorPointNegId,
          minorPointId: updated.minorPointId,
          minorPointNegId: updated.minorPointNegId,
          majorAxisLineId: updated.majorAxisLineId,
          minorAxisLineId: updated.minorAxisLineId,
          minorRadius: updated.minorRadius,
          construction: updated.construction,
        );
      case SelectionKind.ellipseArc:
        final updated = await _api.updateEllipseArc(_sketchId!, target.id, construction: construction);
        _noteStructural(updated.id, updated.structuralConstraintIds);
        ellipseArcs[target.id] = SketchEllipseArcView(
          id: updated.id,
          centerPointId: updated.centerPointId,
          majorPointId: updated.majorPointId,
          minorPointId: updated.minorPointId,
          startPointId: updated.startPointId,
          endPointId: updated.endPointId,
          majorAxisLineId: updated.majorAxisLineId,
          minorAxisLineId: updated.minorAxisLineId,
          minorRadius: updated.minorRadius,
          construction: updated.construction,
        );
      case SelectionKind.spline:
        final updated = await _api.updateSpline(_sketchId!, target.id, construction: construction);
        splines[target.id] = SketchSplineView(
          id: updated.id,
          throughPointIds: updated.throughPointIds,
          controlPointIds: updated.controlPointIds,
          construction: updated.construction,
        );
      case SelectionKind.text:
        final updated = await _api.updateText(_sketchId!, target.id, construction: construction);
        texts[target.id] = SketchTextView.fromDto(updated, outline: texts[target.id]?.outline);
      case SelectionKind.point:
      case SelectionKind.constraint:
      case SelectionKind.patternInstance:
      case SelectionKind.mirrorInstance:
        break;
    }
  }

  /// Flips [selection]'s construction flag via the backend PATCH endpoint -
  /// immediate, no confirmation, mirroring [deleteSelected]'s
  /// backend-is-truth pattern. A no-op if nothing applicable is selected.
  Future<void> toggleSelectedConstruction() async {
    final currentlyConstruction = selectedIsConstruction;
    if (currentlyConstruction == null || _busy || _sketchId == null) return;
    final current = _selectionSet.first;
    await _runGuarded(() => _applyConstruction(current, !currentlyConstruction));
  }

  /// On-device feedback: which of Make-Construction/Make-Solid the ribbon
  /// should offer for the current (possibly multi-entity) [selectionSet] -
  /// [selectedIsConstruction]'s multi-selection sibling. Both come back
  /// true when the selection mixes construction and solid entities (there's
  /// no single "next state" to toggle to at that point, so both directions
  /// are offered as separate actions instead - see [setSelectedConstruction]).
  ({bool showMakeConstruction, bool showMakeSolid}) get availableConstructionToggles {
    final flags = _selectionSet.map(_constructionFlagOf).whereType<bool>().toList();
    if (flags.isEmpty) return (showMakeConstruction: false, showMakeSolid: false);
    return (showMakeConstruction: flags.contains(false), showMakeSolid: flags.contains(true));
  }

  /// Sets every applicable entity in [selectionSet] (Line/Circle/Arc/
  /// Ellipse/Spline/Text - anything [_constructionFlagOf] resolves) to
  /// [construction], skipping any already in that state. [toggleSelected
  /// Construction]'s multi-selection sibling - see [availableConstruction
  /// Toggles]'s own doc comment for when the ribbon offers this instead of
  /// (or alongside) the single toggle.
  Future<void> setSelectedConstruction(bool construction) async {
    if (_busy || _sketchId == null) return;
    final targets = _selectionSet
        .where((selection) => _constructionFlagOf(selection) == !construction)
        .toList();
    if (targets.isEmpty) return;
    await _runGuarded(() async {
      for (final target in targets) {
        await _applyConstruction(target, construction);
      }
    });
  }

  /// Whether [selection] names at least one Point-owning entity and every one of those Points is already pinned: an external (body) reference, a Fix,
  /// or the sketch's own origin - the "nothing is offered between two pinned things" rule shared by dimension ghosts and ribbon constraint options.
  bool _everyPointPinned(Iterable<SketchSelection> selection) {
    final pointIds = {for (final s in selection) ..._pointIdsForSelection(s)};
    final origin = originGeometryPointIds;
    return pointIds.isNotEmpty && pointIds.every((id) => origin.contains(id) || _lockedPointIds.contains(id));
  }

  /// Every Point id [selection] itself references - the client-side mirror
  /// of the backend's `Sketch._entity_defining_point_ids` (used there by
  /// `add_fixed_constraint`/the deletion-cascade path for the same "which
  /// Points does this entity own" question). Only used to *decide* whether
  /// Fix/Unfix should be offered for [selectionSet] (see
  /// [availableFixToggles]) - creating a Fix itself just passes the
  /// entity's own id straight through to [SketchApiClient.
  /// createFixedConstraint], which resolves this same set server-side.
  Set<String> _pointIdsForSelection(SketchSelection selection) => switch (selection.kind) {
        SelectionKind.point => {selection.id},
        SelectionKind.line => {
            if (lines[selection.id] case final line?) ...[line.startPointId, line.endPointId],
          },
        SelectionKind.circle => {
            if (circles[selection.id] case final circle?) ...[
              circle.centerPointId,
              circle.radiusPointId,
              ...circle.cardinalPointIds,
            ],
          },
        SelectionKind.arc => {
            if (arcs[selection.id] case final arc?) ...[arc.centerPointId, arc.startPointId, arc.endPointId],
          },
        SelectionKind.ellipse => {
            if (ellipses[selection.id] case final ellipse?) ...[
              ellipse.centerPointId,
              ellipse.majorPointId,
              ellipse.majorPointNegId,
              ellipse.minorPointId,
              ellipse.minorPointNegId,
            ],
          },
        SelectionKind.ellipseArc => {
            if (ellipseArcs[selection.id] case final ellipseArc?) ...[
              ellipseArc.centerPointId,
              ellipseArc.majorPointId,
              ellipseArc.minorPointId,
              ellipseArc.startPointId,
              ellipseArc.endPointId,
            ],
          },
        SelectionKind.spline => {
            if (splines[selection.id] case final spline?) ...[
              ...spline.throughPointIds,
              ...spline.controlPointIds,
            ],
          },
        SelectionKind.text => {
            if (texts[selection.id] case final text?) text.anchorPointId,
          },
        SelectionKind.constraint || SelectionKind.patternInstance || SelectionKind.mirrorInstance => const {},
      };

  /// Every Point id currently covered by a real, deletable [FixedConstraintDto]
  /// - distinct from [_lockedPointIds] (which also includes live external
  /// references, not removable via Unfix). Drives [availableFixToggles]'s
  /// own "is there something real to Unfix here" check.
  Set<String> get _fixedConstraintPointIds => {
        for (final c in constraints.values)
          if (c is FixedConstraintDto) ...c.pointIds,
      };

  /// Mirrors [availableConstructionToggles]'s exact shape/reasoning: both
  /// Fix and Unfix can be true at once for a multi-entity selection mixing
  /// already-fixed and still-free geometry - offered as separate actions
  /// rather than a single ambiguous toggle, same as Make-Construction/
  /// Make-Solid.
  ({bool showFix, bool showUnfix}) get availableFixToggles {
    if (_selectionSet.isEmpty) return (showFix: false, showUnfix: false);
    final selectedPointIds = {for (final s in _selectionSet) ..._pointIdsForSelection(s)};
    if (selectedPointIds.isEmpty) return (showFix: false, showUnfix: false);
    return (
      showFix: selectedPointIds.any((id) => !_lockedPointIds.contains(id)),
      showUnfix: selectedPointIds.any(_fixedConstraintPointIds.contains),
    );
  }

  /// Fixes every entity in [selectionSet] that has at least one not-yet-
  /// locked Point of its own - skips any entity that's already fully
  /// fixed/externally-referenced (matches the backend's own `add_fixed_
  /// constraint` filtering, so this never tries to create a redundant
  /// no-op Fix). One [SketchApiClient.createFixedConstraint] call per
  /// entity, each undoable independently.
  Future<void> fixSelected() async {
    if (_busy || _sketchId == null) return;
    final targets = _selectionSet
        .where((s) => _pointIdsForSelection(s).any((id) => !_lockedPointIds.contains(id)))
        .toList();
    if (targets.isEmpty) return;
    await _runGuarded(() async {
      final created = await _createSkippingImplied([for (final target in targets) () => _api.createFixedConstraint(_sketchId!, target.id)]);
      if (!await _solveKeeping([for (final c in created) c.id])) return;
      _pushUndo(() async {
        for (final constraint in created.reversed) {
          await _api.deleteConstraint(_sketchId!, constraint.id);
        }
      });
    });
  }

  /// Unfixes every [FixedConstraintDto] covering any Point of any entity in
  /// [selectionSet] - deleting the whole constraint (all of its own Points,
  /// not just the selected ones), symmetric with how one [fixSelected] call
  /// creates it. Undo recreates the same locked Points via one [SketchApiClient.
  /// createFixedConstraint] call per Point rather than restoring the exact
  /// original (possibly multi-Point) constraint object - a different
  /// constraint id, but the same Points end up locked again, which is all
  /// undo needs to restore here.
  Future<void> unfixSelected() async {
    if (_busy || _sketchId == null) return;
    final selectedPointIds = {for (final s in _selectionSet) ..._pointIdsForSelection(s)};
    final targets = constraints.values
        .whereType<FixedConstraintDto>()
        .where((c) => c.pointIds.any(selectedPointIds.contains))
        .toList();
    if (targets.isEmpty) return;
    await _runGuarded(() async {
      // Read before the delete. Each re-made Fix carries its constraint's old number: the backend does not check a numbered create for
      // redundancy (part 4a), so a Point another re-made Fix now determines is still fixed again (the first gets the number back; the
      // others keep a new one, the number being taken). Re-made Fixes have new ids (pre-existing: an older undo entry naming the old id
      // then misses).
      final numbers = {for (final constraint in targets) constraint.id: _api.numberOf(constraint.id)};
      for (final constraint in targets) {
        await _api.deleteConstraint(_sketchId!, constraint.id);
      }
      _pushUndo(() async {
        for (final constraint in targets.reversed) {
          for (final pointId in constraint.pointIds) {
            // Without a known number the re-make is checked: a refusal then means the Point is already determined (skipped).
            await _unlessImplied(_api.createFixedConstraint(_sketchId!, pointId, number: numbers[constraint.id]));
          }
        }
      });
      await _solveAndTrackDof();
    });
  }

  /// Bug fix (on-device feedback: Tangent was the last constraint-picker
  /// button left permanently `wired: false`): the Point id shared between
  /// [arc1Id]'s and [arc2Id]'s own start/end Points - the *same* Point id,
  /// not merely coincident-but-distinct (mirrors [_isPointOnLine]'s own
  /// "explicit references over implicit geometric inference" convention,
  /// and matches backend `Sketch.add_curve_tangent_constraint`'s own
  /// validation exactly) - or null if the two Arcs don't share one. Gates,
  /// and supplies the actual argument for, the curve+curve Tangent combo.
  String? _sharedArcEndpoint(String arc1Id, String arc2Id) {
    final arc1 = arcs[arc1Id];
    final arc2 = arcs[arc2Id];
    if (arc1 == null || arc2 == null) return null;
    for (final pointId in [arc1.startPointId, arc1.endPointId]) {
      if (pointId == arc2.startPointId || pointId == arc2.endPointId) return pointId;
    }
    return null;
  }

  /// Stage 13 item 6 (extended by Stage 16 item 7): which constraint-type
  /// buttons the flyout should offer for the current [selectionSet], per the
  /// prompt's selection-set table. Coincident/Parallel/Perpendicular/
  /// EqualLength/Collinear are wired here (Stage 16 item 7 moved them out of
  /// the dimension tool's now-removed button row - see
  /// [SketchDimensionBar]); Concentric/EqualRadius both gained real backend
  /// support (`ConcentricConstraint`/`EqualRadiusConstraint`) and are wired
  /// too now - Tangent remains `wired: false` since a Circle/Arc + Line
  /// selection has no dedicated flyout row of its own yet (Slot's own
  /// tangent ties are created internally, not via this flyout).
  /// Whether [hit] is a world axis Line, which no edit may change (docs/origin-scope.md 5.3): sets [errorMessage] and returns true.
  /// Trim and extend reach an axis from other geometry (the backend treats it as infinite); the axis itself is never the one edited.
  bool _refuseOriginAxisEdit(SketchSelection hit, String what) {
    if (hit.kind != SelectionKind.line || !isWorldAxisLine(hit.id)) return false;
    errorMessage = "The ${worldAxisOf(hit.id)!.toUpperCase()} axis is part of the sketch's origin: it can't be $what";
    notifyListeners();
    return true;
  }

  List<ConstraintOption> get availableConstraintOptions {
    final options = _availableConstraintOptionsIgnoringAxes;
    // An axis Line has no length or midpoint (docs/origin-scope.md 5.1): Equal is not offered with one.
    if (!_selectionSet.any((s) => s.kind == SelectionKind.line && isWorldAxisLine(s.id))) return options;
    return [for (final option in options) if (option.type != ConstraintOptionType.equalLength) option];
  }

  List<ConstraintOption> get _availableConstraintOptionsIgnoringAxes {
    final sel = _selectionSet;

    // Nothing is offered between two pinned things (see [_rebuildDimensionGhosts]): every Point of the selection is already immovable.
    if (_everyPointPinned(sel)) return const [];

    // A selected Coincident glyph offers to merge its two Points (Orbit View can tap a glyph where two stacked Points can't be told apart).
    if (sel.length == 1 && sel.first.kind == SelectionKind.constraint) {
      return [if (_mergeOffered) const ConstraintOption(type: ConstraintOptionType.merge, label: 'Merge points', wired: true)];
    }

    if (sel.length == 1 && sel.first.kind == SelectionKind.line) {
      return const [
        ConstraintOption(type: ConstraintOptionType.vertical, label: 'Vert.', wired: true),
        ConstraintOption(type: ConstraintOptionType.horizontal, label: 'Horiz.', wired: true),
      ];
    }

    // P35 (on-device feedback: selecting a Circle/Arc offered nothing at
    // all here - not even a way to give it a size) - offered whenever
    // there's no radius/diameter DistanceConstraint on it yet (skip if one
    // already exists so this doesn't invite creating a redundant/
    // conflicting second one; the existing one is edited via its own label
    // drag/ribbon value box instead, same as every other confirmed
    // dimension already is).
    // P45 (on-device feedback: "it should also offer add radius and add
    // diameter" - a single generic Radius button couldn't express which
    // display mode the user actually wanted): offers both as their own
    // direct actions, each jumping straight into that specific ghost's
    // value entry (see [addRadiusDimensionFor]'s `diameter` param), same as
    // `Length`'s own single-purpose chip does for a Line.
    if (sel.length == 1 &&
        (sel.first.kind == SelectionKind.circle || sel.first.kind == SelectionKind.arc) &&
        !_hasRadiusDimension(sel.first)) {
      return const [
        ConstraintOption(type: ConstraintOptionType.radius, label: 'Radius', wired: true),
        ConstraintOption(type: ConstraintOptionType.diameter, label: 'Diameter', wired: true),
      ];
    }

    // On-device feedback: Equal/Collinear used to require exactly 2 lines
    // selected (the `sel.length != 2` gate below), even though both
    // generalize cleanly to 3+ lines (chained pairwise against the first
    // selected line - see [_createSelectionSetConstraint]'s own doc
    // comment). Parallel/Perpendicular stay 2-line-only: "parallel to more
    // than one other line" isn't a well-defined single action the same way.
    if (sel.length > 2 && sel.every((s) => s.kind == SelectionKind.line)) {
      return const [
        ConstraintOption(type: ConstraintOptionType.equalLength, label: 'Equal', wired: true),
        ConstraintOption(type: ConstraintOptionType.collinear, label: 'Collinear', wired: true),
      ];
    }

    // Bug fix (on-device feedback: Concentric/Equal radius only offered for
    // exactly 2 Circles selected, rejecting any Arc): both back onto
    // `_center_radius_point_ids` server-side, which already resolves either
    // a Circle or an Arc, so any mix of the two works - same generalization
    // to 3+ entities as Equal/Collinear above, chained pairwise against the
    // first selected entity (see [_createSelectionSetConstraint]'s own doc
    // comment).
    if (sel.length > 2 && sel.every((s) => s.kind == SelectionKind.circle || s.kind == SelectionKind.arc)) {
      return const [
        ConstraintOption(type: ConstraintOptionType.concentric, label: 'Concentric', wired: true),
        ConstraintOption(type: ConstraintOptionType.equalRadius, label: 'Equal radius', wired: true),
      ];
    }

    // Point Merge (docs/point-merge-and-vr-sketcher-plan.md, M2): 3 or more Points. Exactly 2 are handled with Coincident below.
    if (sel.length > 2 && sel.every((s) => s.kind == SelectionKind.point)) {
      return [if (_mergeOffered) const ConstraintOption(type: ConstraintOptionType.merge, label: 'Merge', wired: true)];
    }

    if (sel.length != 2) return const [];

    final kinds = sel.map((s) => s.kind).toSet();

    if (kinds.length == 1 && kinds.single == SelectionKind.line) {
      return const [
        ConstraintOption(type: ConstraintOptionType.parallel, label: 'Parallel', wired: true),
        ConstraintOption(
          type: ConstraintOptionType.perpendicular,
          label: 'Perp.',
          wired: true,
        ),
        ConstraintOption(type: ConstraintOptionType.equalLength, label: 'Equal', wired: true),
        ConstraintOption(type: ConstraintOptionType.collinear, label: 'Collinear', wired: true),
      ];
    }

    // Same bug fix as the 3+ branch above, for the exactly-2 case: any mix
    // of Circle/Arc (both Circles, both Arcs, or one of each), not just two
    // Circles.
    if (kinds.every((k) => k == SelectionKind.circle || k == SelectionKind.arc)) {
      final options = [
        const ConstraintOption(type: ConstraintOptionType.concentric, label: 'Concentric', wired: true),
        const ConstraintOption(type: ConstraintOptionType.equalRadius, label: 'Equal radius', wired: true),
      ];
      // Bug fix (on-device feedback: Tangent was the one remaining
      // constraint-picker button left permanently `wired: false` - see
      // this option's own git history): a curve+curve Tangent only makes
      // sense for two Arcs that already share an endpoint Point (a Circle
      // has none to share - see backend CurveTangentConstraint's own doc
      // comment for why the shared-Point condition, not any Line-style
      // perpendicular-distance trick, is what "tangent" even means for two
      // curves) - added alongside Concentric/Equal radius, not instead of
      // them, since all three are independently meaningful for the same
      // pair.
      if (sel[0].kind == SelectionKind.arc &&
          sel[1].kind == SelectionKind.arc &&
          _sharedArcEndpoint(sel[0].id, sel[1].id) != null) {
        options.add(const ConstraintOption(type: ConstraintOptionType.tangent, label: 'Tangent', wired: true));
      }
      return options;
    }

    // Bug fix (on-device feedback): widened from Circle-only to Circle/Arc,
    // and flipped from the last permanently `wired: false` placeholder to a
    // real, enabled action - the backend's TangentConstraint (see its own
    // doc comment) pins a perpendicular centre-to-line distance and has
    // never required the two to already touch, so this is offered for any
    // Line + Circle/Arc pair, connected or not - unlike the Arc+Arc case
    // above, which only exists at all for a shared endpoint.
    if (kinds.contains(SelectionKind.line) &&
        (kinds.contains(SelectionKind.circle) || kinds.contains(SelectionKind.arc))) {
      return const [ConstraintOption(type: ConstraintOptionType.tangent, label: 'Tangent', wired: true)];
    }

    if (kinds.length == 1 && kinds.single == SelectionKind.point) {
      return [
        const ConstraintOption(type: ConstraintOptionType.coincident, label: 'Coinc.', wired: true),
        if (_mergeOffered) const ConstraintOption(type: ConstraintOptionType.merge, label: 'Merge', wired: true),
      ];
    }

    // Bug fix (found while adding "point coincident to line/curve"): this
    // row used to match *any* Point+Line pair too (kinds.every((k) => k ==
    // point || k == line)), offering a "Coinc." button that called
    // [addCoincidentConstraint] - which always 404s, since a Line's id is
    // never a valid Point id server-side. A Point can be coincident with a
    // Line, just not via [CoincidentConstraint] - split into its own,
    // correctly-wired row instead.
    if (kinds.length == 2 && kinds.contains(SelectionKind.point) && kinds.contains(SelectionKind.line)) {
      return const [ConstraintOption(type: ConstraintOptionType.pointOnLine, label: 'Coinc.', wired: true)];
    }

    // Same fix, curved-entity half: a Point coincident with a Circle/Arc's
    // own circular locus - see backend PointOnCircleConstraint.
    if (kinds.length == 2 &&
        kinds.contains(SelectionKind.point) &&
        (kinds.contains(SelectionKind.circle) || kinds.contains(SelectionKind.arc))) {
      return const [ConstraintOption(type: ConstraintOptionType.pointOnCircle, label: 'Coinc.', wired: true)];
    }

    // Same fix, ellipse half: a Point coincident with an Ellipse's own
    // curve via the Trammel of Archimedes - see backend
    // PointOnEllipseConstraint.
    if (kinds.length == 2 && kinds.contains(SelectionKind.point) && kinds.contains(SelectionKind.ellipse)) {
      return const [ConstraintOption(type: ConstraintOptionType.pointOnEllipse, label: 'Coinc.', wired: true)];
    }

    return const [];
  }

  // --- Point Merge (docs/point-merge-and-vr-sketcher-plan.md, M2) ---------------------------------------------------------------------------------

  /// The Points a Merge of the current selection would act on: the selected Points in selection order, or the two Points of a single selected
  /// Coincident glyph. Null for any other selection.
  List<String>? get _mergeCandidatePointIds {
    final sel = _selectionSet;
    if (sel.length == 1 && sel.first.kind == SelectionKind.constraint) {
      final constraint = constraints[sel.first.id];
      return constraint is CoincidentConstraintDto ? [constraint.pointAId, constraint.pointBId] : null;
    }
    if (sel.length >= 2 && sel.every((s) => s.kind == SelectionKind.point)) return [for (final s in sel) s.id];
    return null;
  }

  /// Every entity's own Points, each entity's Points as one set - the client-side mirror of the backend's `_entity_defining_point_ids`.
  Iterable<Set<String>> get _entityPointSets sync* {
    for (final line in lines.values) {
      yield {line.startPointId, line.endPointId};
    }
    for (final circle in circles.values) {
      yield {circle.centerPointId, circle.radiusPointId, ...circle.cardinalPointIds};
    }
    for (final arc in arcs.values) {
      yield {arc.centerPointId, arc.startPointId, arc.endPointId};
    }
    for (final e in ellipses.values) {
      yield {e.centerPointId, e.majorPointId, e.majorPointNegId, e.minorPointId, e.minorPointNegId};
    }
    for (final e in ellipseArcs.values) {
      yield {e.centerPointId, e.majorPointId, e.minorPointId, e.startPointId, e.endPointId};
    }
    for (final polygon in polygons.values) {
      yield {polygon.centerPointId, ...polygon.vertexPointIds};
    }
    for (final slot in slots.values) {
      yield {slot.center1PointId, slot.center2PointId, slot.aPointId, slot.bPointId, slot.cPointId, slot.dPointId};
    }
    for (final rectangle in rectangles.values) {
      yield {...rectangle.cornerPointIds, if (rectangle.centerPointId != null) rectangle.centerPointId!};
    }
    for (final spline in splines.values) {
      yield {...spline.throughPointIds, ...spline.controlPointIds};
    }
    for (final text in texts.values) {
      yield {text.anchorPointId};
    }
  }

  /// The quadrant Points a Circle or Ellipse owns (v1 refuses to merge these - Coincident ties them instead).
  Set<String> get _quadrantPointIds => {
        for (final circle in circles.values) ...circle.cardinalPointIds,
        for (final e in ellipses.values) ...[e.majorPointId, e.majorPointNegId, e.minorPointId, e.minorPointNegId],
      };

  /// The cheap checks that decide whether Merge is offered for [ids]: at least two distinct Points, none the origin or a quadrant Point, and no
  /// single entity using two of them (that would collapse it). The rest (a dimension between them, a Part feature, a conflict) is the server's.
  bool _canMerge(List<String> ids) {
    final distinct = ids.toSet();
    if (distinct.length < 2 || !distinct.every(points.containsKey)) return false;
    if (distinct.any(originGeometryPointIds.contains)) return false;
    final quadrant = _quadrantPointIds;
    if (distinct.any(quadrant.contains)) return false;
    for (final entityPoints in _entityPointSets) {
      if (entityPoints.intersection(distinct).length >= 2) return false;
    }
    return true;
  }

  bool get _mergeOffered {
    final ids = _mergeCandidatePointIds;
    return ids != null && _canMerge(ids);
  }

  Map<String, (String, String)> get _lineEnds => {for (final line in lines.values) line.id: (line.startPointId, line.endPointId)};

  /// While Merge is offered, the Point it will keep (anchored, then most constraints, then selection order - see [mergeKeepOrder]); null otherwise. Both
  /// canvases ring it. Part-feature references are not known here, so in that rare case the server's choice wins.
  String? get mergeKeepPointId {
    final ids = _mergeCandidatePointIds;
    if (ids == null || !_canMerge(ids)) return null;
    return mergeKeepOrder(pointIds: ids, anchoredIds: _lockedPointIds, constraints: constraints.values, lineEnds: _lineEnds).first;
  }

  /// Merges the selected Points (or a selected Coincident glyph's two Points) into one. The server picks which stays and refuses what it cannot do (its
  /// message lands in [errorMessage], nothing changes). Undo restores the whole sketch from the snapshot the server returned, in place.
  Future<void> mergeSelectedPoints() async {
    final ids = _mergeCandidatePointIds;
    if (_busy || _sketchId == null || ids == null || !_canMerge(ids)) return;
    final sketchId = _sketchId!;
    await _runGuarded(() async {
      final result = await _api.mergePoints(sketchId, ids);
      _pushUndo(() async {
        await _api.restoreSketchState(sketchId, result.before);
        await _reloadLocalSketch();
      });
      for (final absorbed in result.absorbedIds) {
        _transientPointUndo.remove(absorbed);
        _lockedPointIds.remove(absorbed);
      }
      await _reloadLocalSketch();
      _selectionSet.clear();
      _ribbonVisible = false;
      await _solveAndTrackDof();
    });
  }

  /// Forgets every local copy of the sketch's geometry and loads it again from the server - after a change that rewrites ids under the client's feet
  /// (a Point merge or its undo): entities' Point ids change and Points disappear or come back.
  Future<void> _reloadLocalSketch() async {
    final sketchId = _sketchId;
    if (sketchId == null) return;
    points.clear();
    lines.clear();
    circles.clear();
    arcs.clear();
    ellipses.clear();
    ellipseArcs.clear();
    polygons.clear();
    slots.clear();
    rectangles.clear();
    splines.clear();
    texts.clear();
    patternInstances.clear();
    mirrorInstances.clear();
    constraints.clear();
    _structuralConstraintIds.clear();
    _lockedPointIds.clear();
    _offsetGroups = const {};
    if (_originPointId != null) points[_originPointId!] = SketchPointView(id: _originPointId!, x: 0, y: 0);
    await _loadExistingContent(sketchId);
  }

  /// Applies a wired [ConstraintOption] from the flyout - a no-op (besides
  /// being unreachable from the UI, since unwired options render
  /// non-tappable) for Tangent, the one remaining unwired type.
  Future<void> applyConstraintOption(ConstraintOptionType type) async {
    switch (type) {
      case ConstraintOptionType.vertical:
        await addVerticalConstraint();
        break;
      case ConstraintOptionType.horizontal:
        await addHorizontalConstraint();
        break;
      case ConstraintOptionType.coincident:
        await addCoincidentConstraint();
        break;
      case ConstraintOptionType.concentric:
        await addConcentricConstraint();
        break;
      case ConstraintOptionType.equalRadius:
        await addEqualRadiusConstraint();
        break;
      case ConstraintOptionType.parallel:
        await addParallelConstraint();
        break;
      case ConstraintOptionType.perpendicular:
        await addPerpendicularConstraint();
        break;
      case ConstraintOptionType.equalLength:
        await addEqualLengthConstraint();
        break;
      case ConstraintOptionType.collinear:
        await addCollinearConstraint();
        break;
      case ConstraintOptionType.radius:
        await addRadiusDimensionFor(_selectionSet.first);
        break;
      case ConstraintOptionType.diameter:
        await addRadiusDimensionFor(_selectionSet.first, diameter: true);
        break;
      case ConstraintOptionType.pointOnLine:
        await addPointOnLineConstraint();
        break;
      case ConstraintOptionType.pointOnCircle:
        await addPointOnCircleConstraint();
        break;
      case ConstraintOptionType.pointOnEllipse:
        await addPointOnEllipseConstraint();
        break;
      case ConstraintOptionType.tangent:
        await addTangentConstraint();
        break;
      case ConstraintOptionType.merge:
        await mergeSelectedPoints();
        break;
      default:
        break;
    }
  }

  /// [availableConstraintOptions]'s own "does [selection] already have a
  /// radius/diameter dimension" check - true if any [DistanceConstraintDto]
  /// resolves to it via [circleForDistanceConstraint]/[arcForDistanceConstraint].
  ///
  /// P44d bug fix (on-device feedback: "can't see the new buttons" -
  /// reproduced on a *freshly drawn* Circle too, not just an old one): the
  /// centre-point circle tool's own always-zero cardinal axis pin (see
  /// [isCardinalAxisConstraint]'s own doc comment - center->north carries
  /// two distinct DistanceConstraints sharing the exact same point pair,
  /// the real radius one and this always-zero structural one) is *not*
  /// provisional, so without this check it always satisfied the loop below
  /// on its own, making every Circle drawn via the standard tool look
  /// permanently "already dimensioned" - hiding Radius/Diameter forever,
  /// even on one just placed. [constraintOverlayItems] already had to skip
  /// this same category for the identical reason (see its own
  /// `isCardinalAxisConstraint` check); this brings [_hasRadiusDimension]
  /// in line with it.
  bool _hasRadiusDimension(SketchSelection selection) {
    for (final constraint in constraints.values) {
      if (constraint is! DistanceConstraintDto) continue;
      // A provisional constraint (see its own doc comment) is invisible to
      // the user - a freshly-placed Circle/Arc already carries one, but it
      // must not itself count as "already has a dimension" here, or the
      // Radius option would never be offered on anything just drawn.
      if (constraint.provisional) continue;
      if (isCardinalAxisConstraint(constraint)) continue;
      final ownerId = circleForDistanceConstraint(constraint)?.id ?? arcForDistanceConstraint(constraint)?.id;
      if (ownerId == selection.id) return true;
    }
    return false;
  }

  /// P35 (on-device feedback: selecting a Circle/Arc offered no way to add
  /// its radius/diameter without first switching to the Dimension tool and
  /// re-tapping it): the ribbon's own fast path - jumps straight into
  /// [SketchMode.dimension] with [selection] already picked, exactly the
  /// state a user would reach by switching tools and tapping the same
  /// entity once, so every existing ghost-building/value-entry/undo path
  /// ([SketchDimensionBar], [_rebuildDimensionGhosts], [confirmGhostValue])
  /// already works completely unmodified - this only ever fast-forwards
  /// into that same flow, never duplicates any of its logic.
  ///
  /// P45 [diameter] param (on-device feedback: the ribbon's "Radius"/
  /// "Diameter" chips should each add *that* specific dimension, not just
  /// drop the user into Dimension mode to pick one themselves): immediately
  /// activates the matching ghost's own value entry via [tapGhost], the
  /// same state a user reaches by tapping that ghost label by hand -
  /// mirrors how `Length`'s own ribbon chip for a Line jumps straight to
  /// value entry instead of stopping short of it.
  Future<void> addRadiusDimensionFor(SketchSelection selection, {bool diameter = false}) async {
    if (_busy || _sketchId == null) return;
    if (selection.kind != SelectionKind.circle && selection.kind != SelectionKind.arc) return;
    dropGrabbedEntity();
    _mode = SketchMode.dimension;
    _fabMenu = FabMenuState.closed;
    _resetTransientDrawState();
    _selectionSet.clear();
    _ribbonVisible = false;
    _dimensionSelection
      ..clear()
      ..add(selection);
    _activeGhostKey = null;
    _rebuildDimensionGhosts();
    final key = diameter ? 'diameter' : 'radius';
    if (_ghosts.any((g) => g.key == key && g.referenceKind == null)) {
      _activeGhostKey = key;
    }
    notifyListeners();
  }

  Future<void> addVerticalConstraint() async {
    if (_selectionSet.length != 1 || _busy || _sketchId == null) return;
    final current = _selectionSet.first;
    if (current.kind != SelectionKind.line) return;

    await _runGuarded(() async {
      final constraint = await _api.createVerticalConstraint(_sketchId!, current.id);
      if (!await _solveKeeping([constraint.id])) return;
      _pushUndo(() async => _api.deleteConstraint(_sketchId!, constraint.id));
      _selectionSet.clear();
      _ribbonVisible = false;
    });
  }

  Future<void> addHorizontalConstraint() async {
    if (_selectionSet.length != 1 || _busy || _sketchId == null) return;
    final current = _selectionSet.first;
    if (current.kind != SelectionKind.line) return;

    await _runGuarded(() async {
      final constraint = await _api.createHorizontalConstraint(_sketchId!, current.id);
      if (!await _solveKeeping([constraint.id])) return;
      _pushUndo(() async => _api.deleteConstraint(_sketchId!, constraint.id));
      _selectionSet.clear();
      _ribbonVisible = false;
    });
  }

  // --- Stage 13 item 5: Dimension mode --------------------------------

  final List<SketchSelection> _dimensionSelection = [];

  /// The entity/entities picked so far in [SketchMode.dimension] - shown as
  /// a running list in [SketchDimensionBar] (new work package item 6).
  /// Capped at two entries - every combination rule below is pairwise, so a
  /// third tap starts a fresh pick rather than accumulating further.
  List<SketchSelection> get dimensionSelection => List.unmodifiable(_dimensionSelection);

  /// Every kind of dimension that fits [dimensionSelection] - the options table of docs/bug-report-2026-11-18-plan.md, default first.
  /// Only one of them is previewed at a time ([ghosts]); the dimension drawer lists them all ([pendingDimensionOptions]).
  List<DimensionGhost> _ghosts = [];

  /// The one dimension being placed for [dimensionSelection]: previewed live at the cursor, its "?" label under it, until a click drops
  /// it ([dropPendingDimension]) and the value editor opens. Empty when nothing is picked or nothing fits the pick. (It used to be every
  /// kind at once; the kinds now live in [pendingDimensionOptions].)
  List<DimensionGhost> get ghosts {
    final ghost = pendingDimensionGhost;
    return ghost == null ? const [] : [ghost];
  }

  String? _activeGhostKey;

  /// The [DimensionGhost.key] the user tapped to start editing, or null if
  /// none - drives the active/dimmed ghost colouring (Stage 13 item 6) and
  /// which ghost the inline text input is attached to.
  String? get activeGhostKey => _activeGhostKey;

  // --- Part A of docs/bug-report-2026-11-18-plan.md: preview at the cursor, choose in a drawer, click to drop ------------------------

  /// The kind the user clicked in the drawer ([selectPendingDimensionKind]); null until one is, then the default ([_cursorChoosesKind]
  /// or the first option) applies.
  String? _pendingKey;

  /// True when the kind follows the cursor until the drawer picks one: two Points (or centres) - horizontal when the cursor is above or
  /// below the pair's bounding box, vertical when left or right of it, aligned otherwise (SolidWorks' rule).
  bool _cursorChoosesKind = false;

  /// The placement frozen when the dimension was dropped, with the kind it belongs to; used while the value editor is open and written
  /// with the constraint on confirm. Null for a dimension that went straight to the editor (the ribbon's Radius / Diameter / Length).
  ({String key, DimensionLabelPlacement? placement})? _frozenPlacement;

  /// The kinds the dimension drawer offers for [dimensionSelection], default first - empty when nothing fits.
  List<DimensionGhost> get pendingDimensionOptions => List.unmodifiable(_ghosts);

  /// The dimension currently previewed (or being edited), or null.
  DimensionGhost? get pendingDimensionGhost {
    if (_ghosts.isEmpty) return null;
    final active = _activeGhostKey;
    final chosen = active ?? _pendingKey;
    if (chosen != null) {
      for (final ghost in _ghosts) {
        if (ghost.key == chosen) return ghost;
      }
    }
    if (_cursorChoosesKind) {
      final byCursor = _kindKeyForCursor(_ghosts.first);
      for (final ghost in _ghosts) {
        if (ghost.key == byCursor) return ghost;
      }
    }
    return _ghosts.first;
  }

  /// The [GhostKind] of [pendingDimensionGhost]: the drawer's choice, else the default or the cursor's rule.
  GhostKind? get pendingDimensionKind => pendingDimensionGhost?.kind;

  /// The [DimensionGhost.key] of [pendingDimensionGhost] (it tells apart e.g. an ellipse's major and minor radius, which share a kind).
  String? get pendingDimensionKey => pendingDimensionGhost?.key;

  /// Whether the user has chosen the kind in the drawer (it then stays, whatever the cursor does).
  bool get pendingKindChosenInDrawer => _pendingKey != null;

  /// For two points: 'h' when the cursor is above or below [ghost]'s pair's bounding box, 'v' when left or right of it, else 'linear'.
  String _kindKeyForCursor(DimensionGhost ghost) {
    final a = points[ghost.pointAId];
    final b = points[ghost.pointBId];
    if (a == null || b == null) return 'linear';
    final inX = cursorX >= math.min(a.x, b.x) && cursorX <= math.max(a.x, b.x);
    final inY = cursorY >= math.min(a.y, b.y) && cursorY <= math.max(a.y, b.y);
    if (inX && !inY) return 'h';
    if (inY && !inX) return 'v';
    return 'linear';
  }

  /// A drawer click: previews [key]'s kind from now on, wherever the cursor goes. Closes an open value editor (the kind is changing, so
  /// the dropped placement no longer applies). False when [key] is not among [pendingDimensionOptions].
  bool selectPendingDimensionKind(String key) {
    if (!_ghosts.any((g) => g.key == key)) return false;
    _activeGhostKey = null;
    _frozenPlacement = null;
    _tappedAngleGhost = null;
    _pendingKey = key;
    notifyListeners();
    return true;
  }

  /// Where the previewed dimension's label goes if the user clicks at the cursor now - the same rules a label drag uses
  /// ([LabelDragResolver]), so a dropped dimension and a dragged one agree. Null when nothing is previewed or its geometry is degenerate.
  DimensionLabelPlacement? pendingPlacementFromCursor() {
    final ghost = pendingDimensionGhost;
    return ghost == null ? null : _placementForGhostAt(ghost, (cursorX, cursorY));
  }

  /// [ghost]'s label placement as it is drawn now: frozen while its editor is open, else following the cursor. Null draws the default.
  DimensionLabelPlacement? ghostPlacement(DimensionGhost ghost) {
    if (_activeGhostKey == ghost.key) {
      final frozen = _frozenPlacement;
      return frozen != null && frozen.key == ghost.key ? frozen.placement : null;
    }
    return _placementForGhostAt(ghost, (cursorX, cursorY));
  }

  /// The dimension [ghost] stands for, as the constraint DTO the flat canvas's own dimension painters draw (id = the ghost's key, value =
  /// the geometry's current value), so the preview is drawn exactly like the dimension it will become. Null for a ghost whose geometry is
  /// missing.
  ConstraintDto? ghostAsConstraint(DimensionGhost ghost) {
    switch (ghost.kind) {
      case GhostKind.length:
      case GhostKind.linear:
      case GhostKind.vertical:
      case GhostKind.horizontal:
      case GhostKind.radius:
      case GhostKind.diameter:
        final value = currentGhostValue(ghost);
        if (ghost.pointAId == null || ghost.pointBId == null || value == null) return null;
        return DistanceConstraintDto(
          id: ghost.key,
          pointAId: ghost.pointAId!,
          pointBId: ghost.pointBId!,
          distance: ghost.kind == GhostKind.diameter ? value / 2 : value,
          orientation: switch (ghost.kind) {
            GhostKind.vertical => 'vertical',
            GhostKind.horizontal => 'horizontal',
            _ => 'linear',
          },
        );
      case GhostKind.pointLine:
        final value = currentGhostValue(ghost);
        if (ghost.pointAId == null || ghost.lineAId == null || value == null) return null;
        return PointLineDistanceConstraintDto(id: ghost.key, pointId: ghost.pointAId!, lineId: ghost.lineAId!, distance: value);
      case GhostKind.lineDistance:
        final value = currentGhostValue(ghost);
        if (ghost.lineAId == null || ghost.lineBId == null || value == null) return null;
        return LineDistanceConstraintDto(id: ghost.key, line1Id: ghost.lineAId!, line2Id: ghost.lineBId!, distance: value);
      case GhostKind.angle:
        final value = currentGhostValue(ghost);
        if (ghost.lineAId == null || ghost.lineBId == null || value == null) return null;
        return AngleConstraintDto(
          id: ghost.key,
          line1Id: ghost.lineAId!,
          line2Id: ghost.lineBId!,
          angleDegrees: value,
          quadrant: angleGhostQuadrant(ghost),
        );
      case GhostKind.typed:
        final template = _typedGhostTemplate(ghost);
        if (template == null) return null;
        final value = measureDimension(template, _pointAt);
        if (value == null) return null;
        return dimensionWithValue(template, value);
    }
  }

  /// A part D ghost's constraint as it stands: the pointer chooses which angle it is (`dimensionFollowingPointer`) until a drop freezes
  /// that choice for the open editor.
  ConstraintDto? _typedGhostTemplate(DimensionGhost ghost) {
    final template = ghost.template;
    if (template == null) return null;
    final frozen = _frozenTypedTemplate;
    if (frozen != null && frozen.key == ghost.key && _activeGhostKey == ghost.key) return frozen.template;
    return dimensionFollowingPointer(template, _pointAt, (cursorX, cursorY));
  }

  /// [_typedGhostTemplate] as it was at the drop (key, constraint).
  ({String key, ConstraintDto template})? _frozenTypedTemplate;

  /// A Sketch Point's position, for `dimension_types.dart`.
  (double, double)? _pointAt(String id) {
    final point = points[id];
    return point == null ? null : (point.x, point.y);
  }

  /// The tip-to-tip Point pair an Ellipse axis ghost is drawn between once confirmed (an Ellipse has no single radius, so its axes read as
  /// ordinary length dimensions), or null for any other radius / diameter ghost.
  (String, String)? _ellipseAxisForGhost(DimensionGhost ghost) {
    final a = ghost.pointAId;
    final b = ghost.pointBId;
    if (a == null || b == null) return null;
    return ellipseAxisForDistanceConstraint(DistanceConstraintDto(id: ghost.key, pointAId: a, pointBId: b, distance: 0));
  }

  /// [LabelDragResolver]'s placement for [ghost] with the pointer at [p] (sketch units).
  DimensionLabelPlacement? _placementForGhostAt(DimensionGhost ghost, (double, double) p) {
    switch (ghost.kind) {
      case GhostKind.length:
      case GhostKind.linear:
      case GhostKind.vertical:
      case GhostKind.horizontal:
        final a = points[ghost.pointAId];
        final b = points[ghost.pointBId];
        if (a == null || b == null) return null;
        return LabelDragResolver.linear(
          a: (a.x, a.y),
          b: (b.x, b.y),
          orientation: switch (ghost.kind) {
            GhostKind.vertical => 'vertical',
            GhostKind.horizontal => 'horizontal',
            _ => null,
          },
          p: p,
        );
      case GhostKind.pointLine:
        final point = points[ghost.pointAId];
        final foot = _footOnLine(ghost.pointAId, ghost.lineAId);
        if (point == null || foot == null) return null;
        return LabelDragResolver.linear(a: (point.x, point.y), b: foot, p: p);
      case GhostKind.radius:
      case GhostKind.diameter:
        final axis = _ellipseAxisForGhost(ghost);
        if (axis != null) {
          final tipA = points[axis.$1];
          final tipB = points[axis.$2];
          if (tipA == null || tipB == null) return null;
          return LabelDragResolver.linear(a: (tipA.x, tipA.y), b: (tipB.x, tipB.y), p: p);
        }
        final center = points[ghost.pointAId];
        final rim = points[ghost.pointBId];
        if (center == null || rim == null) return null;
        return LabelDragResolver.radial(
          center: (center.x, center.y),
          rim: (rim.x, rim.y),
          radius: _sketchPointDistanceXY(center, rim),
          p: p,
        );
      case GhostKind.lineDistance:
        final lineA = lines[ghost.lineAId];
        final lineB = lines[ghost.lineBId];
        if (lineA == null || lineB == null) return null;
        final line1Start = points[lineA.startPointId];
        final line1End = points[lineA.endPointId];
        final line2Start = points[lineB.startPointId];
        if (line1Start == null || line1End == null || line2Start == null) return null;
        return LabelDragResolver.lineDistance(
          line1Start: (line1Start.x, line1Start.y),
          line1End: (line1End.x, line1End.y),
          line2Start: (line2Start.x, line2Start.y),
          p: p,
        );
      case GhostKind.angle:
        final lineA = lines[ghost.lineAId];
        final lineB = lines[ghost.lineBId];
        if (lineA == null || lineB == null) return null;
        final a1 = points[lineA.startPointId], a2 = points[lineA.endPointId];
        final b1 = points[lineB.startPointId], b2 = points[lineB.endPointId];
        if (a1 == null || a2 == null || b1 == null || b2 == null) return null;
        return LabelDragResolver.angle(
          line1Start: (a1.x, a1.y),
          line1End: (a2.x, a2.y),
          line2Start: (b1.x, b1.y),
          line2End: (b2.x, b2.y),
          p: p,
          valueDegrees: currentGhostValue(ghost),
          quadrant: angleGhostQuadrant(ghost),
        );
      case GhostKind.typed:
        final constraint = ghostAsConstraint(ghost);
        return constraint == null ? null : dimensionPlacementAt(constraint, _pointAt, p);
    }
  }

  /// The foot of the perpendicular from [pointId] onto [lineId]'s infinite extension.
  (double, double)? _footOnLine(String? pointId, String? lineId) {
    final point = points[pointId];
    final line = lines[lineId];
    if (point == null || line == null) return null;
    final start = points[line.startPointId];
    final end = points[line.endPointId];
    if (start == null || end == null) return null;
    final dx = end.x - start.x;
    final dy = end.y - start.y;
    final lengthSquared = dx * dx + dy * dy;
    if (lengthSquared < 1e-18) return (start.x, start.y);
    final t = ((point.x - start.x) * dx + (point.y - start.y) * dy) / lengthSquared;
    return (start.x + t * dx, start.y + t * dy);
  }

  /// A click on empty canvas while a dimension is previewed: freezes its kind, placement and (angle) sector at the cursor and opens the
  /// value editor there. False (nothing done) when nothing is previewed or an editor is already open.
  bool dropPendingDimension() {
    if (_activeGhostKey != null) return false;
    final ghost = pendingDimensionGhost;
    if (ghost == null) return false;
    if (ghost.referenceKind != null) {
      // A reference dimension measures: nothing to type, so the drop keeps it.
      unawaited(keepReferenceGhost(ghost.key));
      return true;
    }
    final placement = _placementForGhostAt(ghost, (cursorX, cursorY));
    _tappedAngleGhost = ghost.kind == GhostKind.angle ? (key: ghost.key, quadrant: _angleQuadrantUnderCursor(ghost)) : null;
    final typed = ghost.kind == GhostKind.typed ? _typedGhostTemplate(ghost) : null;
    _frozenTypedTemplate = typed == null ? null : (key: ghost.key, template: typed);
    _frozenPlacement = (key: ghost.key, placement: placement);
    _activeGhostKey = ghost.key;
    notifyListeners();
    return true;
  }

  /// Whether [cancelDimensionStep] has something to cancel (the Android back button uses it to decide whether back leaves the sketch).
  bool get canCancelDimensionStep =>
      _mode == SketchMode.dimension && (_activeGhostKey != null || _dimensionSelection.isNotEmpty || _ghosts.isNotEmpty);

  /// Esc, right-click or back while a dimension is being placed: an open value editor goes back to the live preview; else the preview is
  /// dropped and the pick starts again (step 1). False when there was nothing to cancel.
  bool cancelDimensionStep() {
    if (_mode != SketchMode.dimension) return false;
    if (_activeGhostKey != null) {
      cancelGhostEdit();
      return true;
    }
    if (_dimensionSelection.isEmpty && _ghosts.isEmpty) return false;
    _dimensionSelection.clear();
    _ghosts = [];
    _pendingKey = null;
    _frozenPlacement = null;
    _cursorChoosesKind = false;
    notifyListeners();
    return true;
  }

  /// Saves [placement] (the dimension's frozen drop position) for the just-made constraint [constraintId], as a label drag would.
  void _keepDroppedPlacement(String constraintId, DimensionGhost ghost, DimensionLabelPlacement? placement) {
    if (placement == null || placement.isEmpty) return;
    if (!constraints.containsKey(constraintId)) return;
    _labelPlacements[constraintId] = placement;
    unawaited(_saveLabelPlacement(constraintId));
  }

  /// [SketchMode.dimension]'s tap handling (revamped per the new work
  /// package): resolves the tap (including line-midpoint materialization,
  /// same as [_handleSelectTap]) and hands it to [_applyDimensionHit].
  Future<void> _handleDimensionTap(double hitRadius) async {
    if (_busy) return;
    // The value editor is open: the views handle a tap that is not on it (they cancel the edit); nothing is picked meanwhile.
    if (_activeGhostKey != null) return;
    SketchSelection? hit;
    await _runGuarded(() async {
      hit = await _resolveSelectableAt(hitRadius);
    });
    // A click that is not on an entity drops the previewed dimension where the cursor is (part A of docs/bug-report-2026-11-18-plan.md);
    // a click on another entity still changes the pick.
    if (hit == null && dropPendingDimension()) return;
    _applyDimensionHit(hit);
  }

  /// [SketchMode.trim]'s tap handling (Phase 11, extended by the on-device
  /// feedback round that added Circle/Arc/split-Line support, and later by
  /// Ellipse - v1: only trims against a Line, see `Sketch.trim_ellipse`'s
  /// own doc comment) - reuses [_entityAt] (the same nearest-entity
  /// hit-test Select mode's own tap handling uses) rather than a Line-only
  /// search, then dispatches by kind: [_handleTrimLineTap]/
  /// [_handleTrimCircleTap]/[_handleTrimArcTap]/[_handleTrimEllipseTap].
  /// Point/EllipseArc/Spline/Text/Constraint hits are silently ignored (not
  /// valid trim targets - Spline/EllipseArc have no backend intersection
  /// support at all, see `intersections.py`'s own module doc comment).
  /// Stays in trim mode after every tap, hit or miss - a miss is silently
  /// ignored, and a 400/422 from the backend surfaces via [errorMessage]
  /// exactly like any other API failure - both leave the tool "hot" for
  /// another attempt rather than exiting, mirroring a real CAD trim tool.
  /// On-device feedback round 2 ("in the offset tool, a ghost preview
  /// should be shown so the user knows which is positive and negative.
  /// the screen layout will need to change so the user can actually see
  /// the preview"): the entities awaiting a distance, once picking is done
  /// (either a Circle tap - immediate, see [_handleOffsetTap] - or
  /// [finishOffsetChain] for one or more Line/Arc picks). Replaces the
  /// original P54 design's separate `pendingOffsetTarget`(single)/
  /// `pendingOffsetChainTargets`(multi) one-shot hand-off to a modal
  /// dialog - a *live*, non-modal value editor (`sketch_screen.dart`'s new
  /// bottom fly-up bar, mirroring [SketchDimensionBar]'s own "non-modal,
  /// taps still reach the canvas" shape) needs this to stay populated for
  /// as long as it's open, not just for one hand-off frame, so the ghost
  /// preview ([offsetPreviewGhosts]) and the real [confirmOffsetPreview]
  /// call both have something to read from at any point while it's up.
  List<SketchSelection>? _offsetPreviewTargets;
  List<SketchSelection>? get offsetPreviewTargets => _offsetPreviewTargets;

  /// The distance currently typed into the offset value bar - null while
  /// empty/not yet typed (in which case [offsetPreviewGhosts] shows
  /// nothing, since there's no direction to preview yet), updated on every
  /// keystroke so the ghost preview - and which side is which - reads live
  /// as the user types, sign included.
  double? _offsetPreviewDistance;
  double? get offsetPreviewDistance => _offsetPreviewDistance;

  void updateOffsetPreviewDistance(double? distance) {
    _offsetPreviewDistance = distance;
    notifyListeners();
  }

  /// Dismisses the value bar without offsetting anything - its Cancel
  /// button, or backing out of offset mode entirely.
  void cancelOffsetPreview() {
    if (_offsetPreviewTargets == null && _offsetPreviewDistance == null) return;
    _offsetPreviewTargets = null;
    _offsetPreviewDistance = null;
    notifyListeners();
  }

  /// The value bar's Confirm action (or submitting the text field) -
  /// dispatches to the single-entity [offsetLine]/[offsetCircle]/[offsetArc]
  /// for exactly one target (no corner to join with only one entity, so
  /// there's nothing `offsetChain` would do differently, with more
  /// round-trip surface area) or [offsetChain] for two or more, mirroring
  /// the dispatch [finishOffsetChain] used to make eagerly at pick-time -
  /// now made once, here, at confirm-time instead, since a single unified
  /// [offsetPreviewTargets] no longer distinguishes the two cases up
  /// front. Clears the preview state immediately (before the API call
  /// resolves) so the ghost/bar disappear right away, same as every other
  /// commit-on-tap interaction in this controller - the real geometry
  /// replaces it once the call actually completes.
  Future<void> confirmOffsetPreview() async {
    final targets = _offsetPreviewTargets;
    final distance = _offsetPreviewDistance;
    _offsetPreviewTargets = null;
    _offsetPreviewDistance = null;
    notifyListeners();
    if (targets == null || targets.isEmpty || distance == null || distance == 0) return;
    if (targets.length == 1) {
      final target = targets.single;
      switch (target.kind) {
        case SelectionKind.line:
          await offsetLine(target.id, distance);
        case SelectionKind.circle:
          await offsetCircle(target.id, distance);
        case SelectionKind.arc:
          await offsetArc(target.id, distance);
        default:
          break;
      }
    } else {
      await offsetChain([for (final target in targets) target.id], distance);
    }
  }

  /// P54 on-device feedback ("offset should allow the selection of
  /// multiple entities and should operate intuitively... if the origin
  /// lines are connected, the offset lines should be connected"):
  /// [_handleOffsetTap]'s own accumulator for a Line/Arc pick, reusing
  /// [selectionSet] purely as storage - it's already rendered as a
  /// highlight in both the 2D canvas and the embedded 3D view with zero
  /// extra plumbing (see `sketch_screen.dart`'s `_embeddedSelectedEntities`),
  /// and [enterOffsetMode] already clears it on entry same as every other
  /// tool. Deliberately bypasses [selectEntity]/[deselect] - both are
  /// Select-mode-specific (gated on/toggling [_ribbonVisible], which offset
  /// mode never shows) - a second tap on an already-picked entity removes
  /// it instead (an intuitive "changed my mind" affordance), never
  /// replaces the whole set the way [selectEntity] does outside a ribbon.
  void _toggleOffsetChainPick(SketchSelection hit) {
    final index = _selectionSet.indexWhere((s) => s.sameAs(hit));
    if (index != -1) {
      _selectionSet.removeAt(index);
    } else {
      _selectionSet.add(hit);
    }
    notifyListeners();
  }

  /// [SketchMode.offset]'s own tap handler - mirrors [_handleTrimTap]'s
  /// shape (hit-test under the cursor, dispatch by kind), but a Point/
  /// Ellipse/Spline/Text/Constraint hit is silently ignored (not a valid
  /// offset target - `Sketch.offset_line`/`offset_circle`/`offset_arc`/
  /// `offset_chain` only exist for those three kinds). Stays in offset
  /// mode after every tap, hit or miss, same as trim mode.
  ///
  /// P54: a Circle goes straight to [offsetPreviewTargets] (the value bar
  /// opens immediately) same as before - a Circle has no chain endpoints
  /// to join (see `offset_chain`'s own doc comment), so there's nothing
  /// multi-pick would ever add for one. A Line/Arc instead accumulates
  /// into [_toggleOffsetChainPick]'s set - [finishOffsetChain] (the Tools
  /// flyup's persistent Finish button, already wired for every Tools mode)
  /// is what actually opens the value bar for the picked set.
  Future<void> _handleOffsetTap(double hitRadius) async {
    if (_busy || _sketchId == null) return;
    final hit = _entityAt(cursorX, cursorY, hitRadius);
    if (hit == null) return;
    if (_refuseOriginAxisEdit(hit, 'offset')) return;
    if (hit.kind == SelectionKind.circle) {
      _offsetPreviewTargets = [hit];
      _offsetPreviewDistance = null;
      notifyListeners();
      return;
    }
    if (hit.kind != SelectionKind.line && hit.kind != SelectionKind.arc) return;
    _toggleOffsetChainPick(hit);
  }

  /// The Tools flyup's persistent Finish button, for [SketchMode.offset]
  /// specifically (see `sketch_speed_dial.dart`'s `finishAction`). An
  /// empty pick set just exits offset mode outright (matching every other
  /// Tools mode's Finish with nothing picked); otherwise opens the value
  /// bar for whatever's been picked - see [confirmOffsetPreview]'s own
  /// doc comment for how the single-vs-chain dispatch is now made at
  /// confirm-time instead of here.
  void finishOffsetChain() {
    if (_selectionSet.isEmpty) {
      exitToSelectMode();
      return;
    }
    _offsetPreviewTargets = List.of(_selectionSet);
    _offsetPreviewDistance = null;
    _selectionSet.clear();
    notifyListeners();
  }

  /// On-device feedback ("in the offset tool, I should be able to select
  /// edges from other bodies to create sketch geometry offset from the
  /// body edges as if they were projected onto the sketch plane"):
  /// [SketchMode.offset]'s own Body-edge pick, fired via [PartViewport.
  /// onSketchEntityTap] (not [_handleOffsetTap], which only ever sees real
  /// Sketch entities via [_entityAt]). Converts the edge first (reusing
  /// [_convertBodyEdgeToLocalState] - the exact same projected, associative
  /// Line Convert Entities itself creates).
  ///
  /// Bug fix (on-device feedback: "when I select the first edge, it sends
  /// me to the text box to type the offset. then I can't add more lines or
  /// curves"): this used to hand the freshly-converted edge straight to
  /// [offsetPreviewTargets], immediately opening the value bar - correct
  /// back when Offset was single-entity only, but never updated once P54
  /// added multi-entity picking. A Body edge is exactly as valid a chain
  /// member as a Line/Arc already drawn in the Sketch, so this now
  /// accumulates into [_toggleOffsetChainPick]'s set instead, same as
  /// [_handleOffsetTap]'s own Line/Arc branch - [finishOffsetChain] (the
  /// Tools flyup's Finish button) is what actually opens the value bar,
  /// letting further Body-edge or Sketch-entity taps keep adding to the
  /// same pick set first.
  Future<void> pickBodyEdgeForOffset(String bodyId, int edgeIndex) async {
    if (_busy || _sketchId == null) return;
    if (_documentPartId == null || _documentSketchFeatureId == null) return;
    await _runGuarded(() async {
      // On-device feedback ("when I offset a curved edge it creates a
      // straight line"): a converted Body edge can now be a real Arc, not
      // just a Line - the accumulated pick set already treats both kinds
      // identically (see [_handleOffsetTap]'s own Line/Arc branch), so
      // this just passes through whichever [_convertBodyEdgeToLocalState]
      // actually resolved.
      //
      // On-device feedback ("when offsetting an edge, a line or curve is
      // created on the edge - these lines should be construction"): this
      // seed is only ever a reference for the offset distance to measure
      // from, never its own profile boundary, so it's created construction
      // - unlike [pickConvertEntityEdge]'s own real, extrude-participating
      // copy.
      final selection = await _convertBodyEdgeToLocalState(bodyId, edgeIndex, construction: true);
      // On-device feedback ("offsetting the circular edge of a cylinder
      // fails with a degenerate_edge error"): a full circular Body edge
      // can now resolve to a Circle - mirrors [_handleOffsetTap]'s own
      // Circle branch (a Circle has no chain endpoints to join, so it
      // always goes straight to [offsetPreviewTargets] as a standalone
      // target rather than into the chain-accumulation set, where
      // `offsetChain` would reject it outright - see that backend
      // method's own "Circles aren't accepted here" doc comment).
      if (selection.kind == SelectionKind.circle) {
        _offsetPreviewTargets = [selection];
        _offsetPreviewDistance = null;
        return;
      }
      _toggleOffsetChainPick(selection);
    });
  }

  /// On-device feedback ("a ghost preview should be shown so the user
  /// knows which is positive and negative"): [offsetPreviewTargets]'
  /// own live preview, tessellated the exact same way [ghostPolylines]
  /// already renders an in-progress draw-tool ghost - reuses [LineGhost]/
  /// [CircleGhost]/[ArcGhost] directly (a raw offset result *is* just a
  /// parallel Line/concentric Circle/concentric Arc, precisely what those
  /// three ghost kinds already represent) rather than inventing a fourth.
  ///
  /// v1 scope note, mirroring `Sketch.offset_chain`'s own real corner-join
  /// disclaimer: each target's *raw* (unjoined) offset is previewed
  /// independently - replicating the backend's own line/circle/arc
  /// intersection math client-side, live, on every keystroke, just for a
  /// preview, was judged not worth the duplication risk (two independent
  /// implementations of the same geometry silently drifting apart over
  /// time). The real corner-joining still happens once [confirmOffsetPreview]
  /// actually calls [offsetChain] - this preview undersells a joined
  /// chain's true result at the corners. Which side each entity goes to is the
  /// real one: a connected chain stays on one side of itself, whichever way its
  /// Lines were drawn ([offsetChainSides], bug report 2026-12-29).
  List<DrawGhost> get offsetPreviewGhosts {
    final targets = _offsetPreviewTargets;
    final distance = _offsetPreviewDistance;
    if (targets == null || targets.isEmpty || distance == null || distance == 0) return const [];
    final sides = _offsetPreviewSides(targets);
    return [
      for (final target in targets)
        if (_offsetPreviewGhostFor(target, distance * (sides[target.id] ?? 1)) case final ghost?) ghost,
    ];
  }

  Map<String, int> _offsetPreviewSides(List<SketchSelection> targets) {
    // Points held together by a Coincident constraint are one corner, as for the server.
    final sameAs = <String, String>{};
    String corner(String pointId) {
      var id = pointId;
      while (sameAs[id] != null) {
        id = sameAs[id]!;
      }
      return id;
    }

    for (final constraint in constraints.values) {
      if (constraint is! CoincidentConstraintDto) continue;
      final a = corner(constraint.pointAId);
      final b = corner(constraint.pointBId);
      if (a != b) sameAs[a] = b;
    }
    return offsetChainSides([
      for (final target in targets)
        if (target.kind == SelectionKind.line)
          if (lines[target.id] case final line?)
            (id: line.id, startCorner: corner(line.startPointId), endCorner: corner(line.endPointId), isArc: false),
      for (final target in targets)
        if (target.kind == SelectionKind.arc)
          if (arcs[target.id] case final arc?)
            (id: arc.id, startCorner: corner(arc.startPointId), endCorner: corner(arc.endPointId), isArc: true),
    ]);
  }

  DrawGhost? _offsetPreviewGhostFor(SketchSelection target, double distance) {
    switch (target.kind) {
      case SelectionKind.line:
        final line = lines[target.id];
        if (line == null) return null;
        final start = points[line.startPointId];
        final end = points[line.endPointId];
        if (start == null || end == null) return null;
        final dx = end.x - start.x;
        final dy = end.y - start.y;
        final length = math.sqrt(dx * dx + dy * dy);
        if (length == 0) return null;
        final offsetX = -dy / length * distance;
        final offsetY = dx / length * distance;
        return LineGhost(
          startX: start.x + offsetX,
          startY: start.y + offsetY,
          endX: end.x + offsetX,
          endY: end.y + offsetY,
        );
      case SelectionKind.circle:
        final circle = circles[target.id];
        if (circle == null) return null;
        final center = points[circle.centerPointId];
        final radiusPoint = points[circle.radiusPointId];
        if (center == null || radiusPoint == null) return null;
        final dx = radiusPoint.x - center.x;
        final dy = radiusPoint.y - center.y;
        final newRadius = math.sqrt(dx * dx + dy * dy) + distance;
        if (newRadius <= 0) return null;
        final angle = math.atan2(dy, dx);
        return CircleGhost(
          centerX: center.x,
          centerY: center.y,
          edgeX: center.x + newRadius * math.cos(angle),
          edgeY: center.y + newRadius * math.sin(angle),
        );
      case SelectionKind.arc:
        final arc = arcs[target.id];
        if (arc == null) return null;
        final center = points[arc.centerPointId];
        final start = points[arc.startPointId];
        final end = points[arc.endPointId];
        if (center == null || start == null || end == null) return null;
        final startDx = start.x - center.x;
        final startDy = start.y - center.y;
        final newRadius = math.sqrt(startDx * startDx + startDy * startDy) + distance;
        if (newRadius <= 0) return null;
        final startAngle = math.atan2(startDy, startDx);
        final endAngle = math.atan2(end.y - center.y, end.x - center.x);
        return ArcGhost(
          centerX: center.x,
          centerY: center.y,
          startX: center.x + newRadius * math.cos(startAngle),
          startY: center.y + newRadius * math.sin(startAngle),
          endX: center.x + newRadius * math.cos(endAngle),
          endY: center.y + newRadius * math.sin(endAngle),
        );
      default:
        return null;
    }
  }

  // --- Sketcher-roadmap Phase 7: 2D Pattern/Mirror --------------------------
  //
  // Lightweight, non-solved sketch-level Pattern/Mirror (docs/pattern-mirror-
  // scope.md Section 2.9/4): pick one or more Line/Circle/Arc entities,
  // pattern (translate, count+spacing along a fixed X/Y axis or an existing
  // Line's own direction, optionally in a second direction too - on-device
  // feedback: "allow pattern in two directions, check body pattern tool for
  // UX") or mirror (reflect across an existing Line) them within this same
  // 2D Sketch. Reuses [enterOffsetMode]/[_handleOffsetTap]/
  // [finishOffsetChain]'s exact interaction shape: FAB "Tools" entry -> tap
  // to accumulate sources -> Finish tick opens a non-modal bottom bar
  // (`sketch_pattern_bar.dart`) -> Confirm commits to the backend.
  //
  // Unlike Offset (which always materializes real, independent Points/
  // entities), a committed Pattern/Mirror instance is never written into
  // [points]/[lines]/[circles]/[arcs] at all - its own derived geometry is
  // always computed fresh, client-side, by [committedPatternMirrorExpansion]/
  // [patternMirrorGhosts] (`pattern_mirror_expansion.dart`, the client's own
  // mirror of the backend's `Sketch.expand_pattern_and_mirror_instances`),
  // the exact same "no caching, re-derive from current source geometry"
  // contract the backend itself follows. This is what keeps a pattern/
  // mirror instance's own copies non-independent - never separately
  // draggable, but (on-device feedback: "the patterned entity is not
  // selectable and therefore not deletable") selectable *as their whole
  // owning instance* in Select mode (see [_patternMirrorEntityAt]), for
  // "Edit Pattern"/"Delete Pattern" - editing/deleting the instance's own
  // parameters, never an individual copy, matching `SketchPatternInstance`'s
  // own docstring.

  /// FAB -> Tools -> Pattern: enters [SketchMode.pattern], same no-further-
  /// tool-choice shape as [enterOffsetMode] - every tap picks a Line/Circle/
  /// Arc under the cursor (see [_handlePatternTap]) into [selectionSet],
  /// surfaced via [patternPreviewTargets] once [finishPatternPick] (the
  /// picking bar's own Finish tick) ends the picking phase.
  void enterPatternMode() {
    dropGrabbedEntity();
    _mode = SketchMode.pattern;
    _fabMenu = FabMenuState.closed;
    _resetTransientDrawState();
    _selectionSet.clear();
    _ribbonVisible = false;
    _dimensionSelection.clear();
    _ghosts = [];
    _activeGhostKey = null;
    _patternPreviewTargets = null;
    _resetPatternMirrorConfiguringState();
    notifyListeners();
  }

  SketchPatternMirrorOperation _patternMirrorOperation = SketchPatternMirrorOperation.pattern;
  SketchPatternMirrorOperation get patternMirrorOperation => _patternMirrorOperation;

  /// The value bar's own Pattern/Mirror `SegmentedButton` - only meaningful
  /// while configuring (post-Finish, pre-Confirm).
  ///
  /// Bug fix (on-device feedback: "when changing from pattern to mirror and
  /// back again, the preview does not show until the spacing is edited"):
  /// this used to call `_resetPatternMirrorConfiguringState()` on every
  /// switch, wiping *both* operations' own fields (direction/count/spacing/
  /// reverse *and* the mirror line) even though Pattern's and Mirror's own
  /// fields are already disjoint and can coexist harmlessly - so toggling
  /// back to Pattern after visiting Mirror left every Pattern field blank
  /// again, and [patternMirrorGhosts] previews nothing until they're
  /// retyped. Now a pure mode switch - whatever was already configured for
  /// either operation stays configured, so toggling back and forth is
  /// lossless.
  void setPatternMirrorOperation(SketchPatternMirrorOperation operation) {
    if (_patternMirrorOperation == operation) return;
    _patternMirrorOperation = operation;
    notifyListeners();
  }

  /// The picked-but-not-yet-committed source entities, non-null exactly
  /// while the value bar is showing (post-Finish, pre-Confirm/Cancel) -
  /// mirrors [offsetPreviewTargets]'s own shape exactly.
  List<SketchSelection>? _patternPreviewTargets;
  List<SketchSelection>? get patternPreviewTargets => _patternPreviewTargets;

  String? _patternDirectionLineId;
  String? get patternDirectionLineId => _patternDirectionLineId;
  String? _patternDirectionFixedAxis;
  String? get patternDirectionFixedAxis => _patternDirectionFixedAxis;
  int _patternCount1 = 2;
  int get patternCount1 => _patternCount1;
  double? _patternSpacing1;
  double? get patternSpacing1 => _patternSpacing1;
  bool _patternReverse1 = false;
  bool get patternReverse1 => _patternReverse1;

  /// On-device feedback ("allow pattern in two directions, check body
  /// pattern tool for UX"): mirrors `PatternPanel`'s own "Direction 2
  /// enabled" toggle - the second direction's own fields are only ever read
  /// (by [canConfirmPatternMirror]/[confirmPatternMirrorPreview]/
  /// [patternMirrorGhosts]) while this is true, same "inert unless
  /// switched on" shape the backend's own `count_2 > 1` gate already uses.
  bool _patternHasSecondDirection = false;
  bool get patternHasSecondDirection => _patternHasSecondDirection;
  String? _patternDirection2LineId;
  String? get patternDirection2LineId => _patternDirection2LineId;
  String? _patternDirection2FixedAxis;
  String? get patternDirection2FixedAxis => _patternDirection2FixedAxis;
  int _patternCount2 = 2;
  int get patternCount2 => _patternCount2;
  double? _patternSpacing2;
  double? get patternSpacing2 => _patternSpacing2;
  bool _patternReverse2 = false;
  bool get patternReverse2 => _patternReverse2;

  /// Which direction slot the next viewport Line tap fills - mirrors
  /// `PatternPanel`'s own "active direction slot" `SegmentedButton`, needed
  /// for the exact same reason: Direction 1 and Direction 2 can each
  /// independently come from a Line tap, so something has to disambiguate
  /// which one a tap is currently aimed at.
  int _patternActiveDirectionSlot = 1;
  int get patternActiveDirectionSlot => _patternActiveDirectionSlot;

  void setPatternActiveDirectionSlot(int slot) {
    _patternActiveDirectionSlot = slot;
    notifyListeners();
  }

  String? _mirrorLineId;
  String? get mirrorLineId => _mirrorLineId;

  /// Non-null while [enterPatternMode]'s own guided flow is instead editing
  /// an already-committed instance (see [startEditingPatternInstance]/
  /// [startEditingMirrorInstance]) - [confirmPatternMirrorPreview] PATCHes
  /// that instance instead of creating a new one whenever this is set.
  String? _editingPatternInstanceId;
  String? get editingPatternInstanceId => _editingPatternInstanceId;
  String? _editingMirrorInstanceId;
  String? get editingMirrorInstanceId => _editingMirrorInstanceId;

  void _resetPatternMirrorConfiguringState() {
    _patternDirectionLineId = null;
    _patternDirectionFixedAxis = null;
    _patternCount1 = 2;
    _patternSpacing1 = null;
    _patternReverse1 = false;
    _patternHasSecondDirection = false;
    _patternDirection2LineId = null;
    _patternDirection2FixedAxis = null;
    _patternCount2 = 2;
    _patternSpacing2 = null;
    _patternReverse2 = false;
    _patternActiveDirectionSlot = 1;
    _mirrorLineId = null;
    _editingPatternInstanceId = null;
    _editingMirrorInstanceId = null;
  }

  void setPatternCount1(int count) {
    _patternCount1 = count;
    notifyListeners();
  }

  void setPatternSpacing1(double? spacing) {
    _patternSpacing1 = spacing;
    notifyListeners();
  }

  void togglePatternReverse1() {
    _patternReverse1 = !_patternReverse1;
    notifyListeners();
  }

  /// One of the value bar's Direction 1 X/Y buttons - mirrors `PatternPanel`'s
  /// own fixed-axis buttons, minus a sketch-line direction alternative (see
  /// [_handlePatternTap] for that - a viewport tap on a Line, not a bar
  /// button, exactly like the 3D panel's own edge-tap precedent).
  void setPatternDirectionFixedAxis(String axis) {
    _patternDirectionFixedAxis = axis;
    _patternDirectionLineId = null;
    notifyListeners();
  }

  /// The Direction 2 section's own on/off toggle. Turning it on seeds
  /// [_patternActiveDirectionSlot] to `2` (the natural next thing to fill
  /// once the section appears) without touching Direction 1's own already-
  /// entered fields; turning it off clears Direction 2's own fields (not
  /// just hiding them) so a stale, no-longer-visible direction/count/
  /// spacing/reverse can never leak into a later Confirm.
  void setPatternHasSecondDirection(bool enabled) {
    _patternHasSecondDirection = enabled;
    if (enabled) {
      _patternActiveDirectionSlot = 2;
    } else {
      _patternDirection2LineId = null;
      _patternDirection2FixedAxis = null;
      _patternCount2 = 2;
      _patternSpacing2 = null;
      _patternReverse2 = false;
      _patternActiveDirectionSlot = 1;
    }
    notifyListeners();
  }

  void setPatternCount2(int count) {
    _patternCount2 = count;
    notifyListeners();
  }

  void setPatternSpacing2(double? spacing) {
    _patternSpacing2 = spacing;
    notifyListeners();
  }

  void togglePatternReverse2() {
    _patternReverse2 = !_patternReverse2;
    notifyListeners();
  }

  /// One of the value bar's Direction 2 X/Y buttons - see
  /// [setPatternDirectionFixedAxis]'s own doc comment.
  void setPatternDirection2FixedAxis(String axis) {
    _patternDirection2FixedAxis = axis;
    _patternDirection2LineId = null;
    notifyListeners();
  }

  /// [SketchMode.pattern]'s own tap handler - dispatches on whether picking
  /// is still in progress ([patternPreviewTargets] null) or the value bar is
  /// already open (configuring): a pick-phase tap accumulates a Line/Circle/
  /// Arc/Ellipse/EllipseArc into [selectionSet] (same toggle-on-second-tap
  /// shape [_handleOffsetTap] already uses for its own chain picks); a
  /// configuring-phase tap on a Line sets the pattern direction (Direction 1
  /// or 2, per [patternActiveDirectionSlot]) or the mirror line (dispatched
  /// on [patternMirrorOperation]) - the bar stays non-modal the whole time,
  /// so this reaches the canvas exactly like every other value-bar tool
  /// here.
  void _handlePatternTap(double hitRadius) {
    if (_busy || _sketchId == null) return;
    final hit = _entityAt(cursorX, cursorY, hitRadius);
    if (hit == null) return;
    if (_patternPreviewTargets == null) {
      const pickableKinds = {
        SelectionKind.line,
        SelectionKind.circle,
        SelectionKind.arc,
        SelectionKind.ellipse,
        SelectionKind.ellipseArc,
      };
      if (!pickableKinds.contains(hit.kind)) {
        return;
      }
      final index = _selectionSet.indexWhere((s) => s.sameAs(hit));
      if (index != -1) {
        _selectionSet.removeAt(index);
      } else {
        _selectionSet.add(hit);
      }
      notifyListeners();
      return;
    }
    if (hit.kind != SelectionKind.line) return;
    if (_patternMirrorOperation == SketchPatternMirrorOperation.pattern) {
      if (_patternActiveDirectionSlot == 2) {
        _patternDirection2LineId = hit.id;
        _patternDirection2FixedAxis = null;
      } else {
        _patternDirectionLineId = hit.id;
        _patternDirectionFixedAxis = null;
      }
    } else {
      _mirrorLineId = hit.id;
    }
    notifyListeners();
  }

  /// The picking bar's own Finish tick - mirrors [finishOffsetChain] exactly
  /// (an empty pick set just exits the tool outright).
  void finishPatternPick() {
    if (_selectionSet.isEmpty) {
      exitToSelectMode();
      return;
    }
    _patternPreviewTargets = List.of(_selectionSet);
    _selectionSet.clear();
    _resetPatternMirrorConfiguringState();
    notifyListeners();
  }

  /// Dismisses the value bar without creating anything - mirrors
  /// [cancelOffsetPreview].
  void cancelPatternMirrorPreview() {
    if (_patternPreviewTargets == null) return;
    _patternPreviewTargets = null;
    _resetPatternMirrorConfiguringState();
    notifyListeners();
  }

  SketchSelection _selectionForKnownEntityId(String id) {
    if (circles.containsKey(id)) return SketchSelection(kind: SelectionKind.circle, id: id);
    if (arcs.containsKey(id)) return SketchSelection(kind: SelectionKind.arc, id: id);
    if (ellipses.containsKey(id)) return SketchSelection(kind: SelectionKind.ellipse, id: id);
    if (ellipseArcs.containsKey(id)) return SketchSelection(kind: SelectionKind.ellipseArc, id: id);
    return SketchSelection(kind: SelectionKind.line, id: id);
  }

  /// Select mode's "Edit Pattern" action (on-device feedback: "when a
  /// patterned entity is selected the context menu should offer 'edit
  /// pattern' and 'delete pattern'") - reopens the guided flow already
  /// populated with [instanceId]'s own current source/direction/count/
  /// spacing/reverse fields, skipping the picking phase entirely (the
  /// sources are already known). [confirmPatternMirrorPreview] PATCHes
  /// this same instance back on Confirm rather than creating a new one -
  /// see [_editingPatternInstanceId]'s own doc comment.
  void startEditingPatternInstance(String instanceId) {
    final instance = patternInstances[instanceId];
    if (instance == null) return;
    dropGrabbedEntity();
    _mode = SketchMode.pattern;
    _fabMenu = FabMenuState.closed;
    _resetTransientDrawState();
    _selectionSet.clear();
    _ribbonVisible = false;
    _dimensionSelection.clear();
    _ghosts = [];
    _activeGhostKey = null;
    _resetPatternMirrorConfiguringState();
    _patternMirrorOperation = SketchPatternMirrorOperation.pattern;
    _patternPreviewTargets = [for (final id in instance.sourceEntityIds) _selectionForKnownEntityId(id)];
    _patternDirectionLineId = instance.directionLineId;
    _patternDirectionFixedAxis = instance.directionFixedAxis;
    _patternCount1 = instance.count1;
    _patternSpacing1 = instance.spacing1;
    _patternReverse1 = instance.reverse1;
    _patternHasSecondDirection = instance.count2 > 1;
    _patternDirection2LineId = instance.direction2LineId;
    _patternDirection2FixedAxis = instance.direction2FixedAxis;
    _patternCount2 = instance.count2;
    _patternSpacing2 = instance.spacing2;
    _patternReverse2 = instance.reverse2;
    _editingPatternInstanceId = instanceId;
    notifyListeners();
  }

  /// [startEditingPatternInstance]'s Mirror-shaped sibling.
  void startEditingMirrorInstance(String instanceId) {
    final instance = mirrorInstances[instanceId];
    if (instance == null) return;
    dropGrabbedEntity();
    _mode = SketchMode.pattern;
    _fabMenu = FabMenuState.closed;
    _resetTransientDrawState();
    _selectionSet.clear();
    _ribbonVisible = false;
    _dimensionSelection.clear();
    _ghosts = [];
    _activeGhostKey = null;
    _resetPatternMirrorConfiguringState();
    _patternMirrorOperation = SketchPatternMirrorOperation.mirror;
    _patternPreviewTargets = [for (final id in instance.sourceEntityIds) _selectionForKnownEntityId(id)];
    _mirrorLineId = instance.mirrorLineId;
    _editingMirrorInstanceId = instanceId;
    notifyListeners();
  }

  /// Select mode's "Delete Pattern" action - deletes the whole instance (not
  /// an individual derived copy - there is none to delete independently,
  /// see `SketchPatternInstance`'s own docstring). No undo: unlike deleting
  /// a real entity (which this codebase always makes undoable), recreating
  /// a deleted instance would mint a brand-new id and isn't meaningfully
  /// "the same" pattern again - a deliberate, scoped v1 cut, not an
  /// oversight.
  Future<void> deletePatternInstanceById(String instanceId) async {
    if (_busy || _sketchId == null) return;
    await _runGuarded(() async {
      await _api.deletePatternInstance(_sketchId!, instanceId);
      patternInstances.remove(instanceId);
    });
  }

  /// [deletePatternInstanceById]'s Mirror-shaped sibling.
  Future<void> deleteMirrorInstanceById(String instanceId) async {
    if (_busy || _sketchId == null) return;
    await _runGuarded(() async {
      await _api.deleteMirrorInstance(_sketchId!, instanceId);
      mirrorInstances.remove(instanceId);
    });
  }

  /// The value bar's own Confirm-enablement check - a no-op call is simply
  /// prevented at the UI layer rather than silently ignored server-side,
  /// same convention every other panel/bar's own Confirm button uses.
  bool get canConfirmPatternMirror {
    final targets = _patternPreviewTargets;
    if (targets == null || targets.isEmpty) return false;
    if (_patternMirrorOperation == SketchPatternMirrorOperation.pattern) {
      final hasDirection1 = _patternDirectionLineId != null || _patternDirectionFixedAxis != null;
      final spacing1 = _patternSpacing1;
      if (!hasDirection1 || spacing1 == null) return false;
      if (_patternCount1 > 1 && spacing1 == 0) return false;
      final count2 = _patternHasSecondDirection ? _patternCount2 : 1;
      if (_patternCount1 * count2 < 2) return false;
      if (_patternHasSecondDirection && count2 > 1) {
        final hasDirection2 = _patternDirection2LineId != null || _patternDirection2FixedAxis != null;
        final spacing2 = _patternSpacing2;
        if (!hasDirection2 || spacing2 == null || spacing2 == 0) return false;
      }
      return true;
    }
    return _mirrorLineId != null;
  }

  SketchPatternInstanceView _patternInstanceViewFromDto(SketchPatternInstanceDto dto) => SketchPatternInstanceView(
        id: dto.id,
        sourceEntityIds: dto.sourceEntityIds,
        directionLineId: dto.direction1.lineId,
        directionFixedAxis: dto.direction1.fixedAxis,
        count1: dto.count1,
        spacing1: dto.spacing1,
        reverse1: dto.reverse1,
        direction2LineId: dto.direction2?.lineId,
        direction2FixedAxis: dto.direction2?.fixedAxis,
        count2: dto.count2,
        spacing2: dto.spacing2,
        reverse2: dto.reverse2,
      );

  /// The value bar's Confirm action - commits the currently-configured
  /// Pattern/Mirror to the backend, either creating a brand-new instance
  /// (see [SketchApiClient.createPatternInstance]/[createMirrorInstance],
  /// with a single undo step that deletes it again - same shape
  /// [offsetLine]'s own single-entity undo uses) or, while
  /// [_editingPatternInstanceId]/[_editingMirrorInstanceId] is set (see
  /// [startEditingPatternInstance]/[startEditingMirrorInstance]), PATCHing
  /// that same instance instead (no separate undo - PATCH already leaves
  /// the instance's own prior server-side state one edit away, same as
  /// every other in-place field edit in this controller). Records the
  /// result locally either way, so [patternMirrorGhosts] keeps rendering it
  /// after this session ends. Clears the preview/configuring state
  /// immediately (before the API call resolves), same as every other
  /// commit-on-tap interaction in this controller.
  Future<void> confirmPatternMirrorPreview() async {
    if (!canConfirmPatternMirror || _sketchId == null) return;
    final targets = _patternPreviewTargets!;
    final sourceIds = [for (final target in targets) target.id];
    final operation = _patternMirrorOperation;
    final editingPatternId = _editingPatternInstanceId;
    final editingMirrorId = _editingMirrorInstanceId;

    if (operation == SketchPatternMirrorOperation.pattern) {
      final direction1 = _patternDirectionLineId != null
          ? SketchPatternDirectionDto.line(_patternDirectionLineId)
          : SketchPatternDirectionDto.fixedAxis(_patternDirectionFixedAxis);
      final count1 = _patternCount1;
      final spacing1 = _patternSpacing1!;
      final reverse1 = _patternReverse1;
      final hasSecond = _patternHasSecondDirection && _patternCount2 > 1;
      final direction2 = hasSecond
          ? (_patternDirection2LineId != null
              ? SketchPatternDirectionDto.line(_patternDirection2LineId)
              : SketchPatternDirectionDto.fixedAxis(_patternDirection2FixedAxis))
          : null;
      final count2 = hasSecond ? _patternCount2 : 1;
      final spacing2 = hasSecond ? _patternSpacing2! : 0.0;
      final reverse2 = hasSecond ? _patternReverse2 : false;

      _patternPreviewTargets = null;
      _resetPatternMirrorConfiguringState();
      notifyListeners();

      await _runGuarded(() async {
        final sketchId = _sketchId!;
        if (editingPatternId != null) {
          final updated = await _api.updatePatternInstance(
            sketchId,
            editingPatternId,
            sourceEntityIds: sourceIds,
            direction1: direction1,
            count1: count1,
            spacing1: spacing1,
            reverse1: reverse1,
            direction2: direction2,
            clearDirection2: direction2 == null,
            count2: count2,
            spacing2: spacing2,
            reverse2: reverse2,
          );
          patternInstances[updated.id] = _patternInstanceViewFromDto(updated);
        } else {
          final created = await _api.createPatternInstance(
            sketchId,
            sourceIds,
            direction1,
            count1,
            spacing1,
            reverse1: reverse1,
            direction2: direction2,
            count2: count2,
            spacing2: spacing2,
            reverse2: reverse2,
          );
          patternInstances[created.id] = _patternInstanceViewFromDto(created);
          final newId = created.id;
          _pushUndo(() async {
            await _api.deletePatternInstance(sketchId, newId);
            patternInstances.remove(newId);
          });
        }
      });
    } else {
      final mirrorLineId = _mirrorLineId!;
      _patternPreviewTargets = null;
      _resetPatternMirrorConfiguringState();
      notifyListeners();

      await _runGuarded(() async {
        final sketchId = _sketchId!;
        if (editingMirrorId != null) {
          final updated = await _api.updateMirrorInstance(
            sketchId,
            editingMirrorId,
            sourceEntityIds: sourceIds,
            mirrorLineId: mirrorLineId,
          );
          mirrorInstances[updated.id] = SketchMirrorInstanceView(
            id: updated.id,
            sourceEntityIds: updated.sourceEntityIds,
            mirrorLineId: updated.mirrorLineId,
          );
        } else {
          final created = await _api.createMirrorInstance(sketchId, sourceIds, mirrorLineId);
          mirrorInstances[created.id] = SketchMirrorInstanceView(
            id: created.id,
            sourceEntityIds: created.sourceEntityIds,
            mirrorLineId: created.mirrorLineId,
          );
          final newId = created.id;
          _pushUndo(() async {
            await _api.deleteMirrorInstance(sketchId, newId);
            mirrorInstances.remove(newId);
          });
        }
      });
    }
  }

  PatternMirrorPatternInstance _toExpansionPatternInstance(SketchPatternInstanceView view) =>
      PatternMirrorPatternInstance(
        id: view.id,
        sourceEntityIds: view.sourceEntityIds,
        direction1: PatternMirrorDirection(lineId: view.directionLineId, fixedAxis: view.directionFixedAxis),
        count1: view.count1,
        spacing1: view.spacing1,
        reverse1: view.reverse1,
        direction2: view.count2 > 1
            ? PatternMirrorDirection(lineId: view.direction2LineId, fixedAxis: view.direction2FixedAxis)
            : null,
        count2: view.count2,
        spacing2: view.spacing2,
        reverse2: view.reverse2,
      );

  /// [points]/[lines]/[circles]/[arcs]' *current* state, converted to the
  /// plain shapes `pattern_mirror_expansion.dart` operates on - shared by
  /// [committedPatternMirrorExpansion] and [patternMirrorGhosts]' own live-
  /// preview branch, so both always expand against identical source data.
  (Map<String, (double, double)>, Map<String, PatternMirrorSourceEntity>) _patternMirrorSourceMaps() {
    final pointsMap = <String, (double, double)>{for (final p in points.values) p.id: (p.x, p.y)};
    final entitiesMap = <String, PatternMirrorSourceEntity>{
      for (final line in lines.values)
        line.id: PatternMirrorSourceEntity(
          id: line.id,
          kind: PatternMirrorEntityKind.line,
          construction: line.construction,
          startPointId: line.startPointId,
          endPointId: line.endPointId,
        ),
      for (final circle in circles.values)
        circle.id: PatternMirrorSourceEntity(
          id: circle.id,
          kind: PatternMirrorEntityKind.circle,
          construction: circle.construction,
          centerPointId: circle.centerPointId,
          startPointId: circle.radiusPointId,
        ),
      for (final arc in arcs.values)
        arc.id: PatternMirrorSourceEntity(
          id: arc.id,
          kind: PatternMirrorEntityKind.arc,
          construction: arc.construction,
          centerPointId: arc.centerPointId,
          startPointId: arc.startPointId,
          endPointId: arc.endPointId,
        ),
      for (final ellipse in ellipses.values)
        ellipse.id: PatternMirrorSourceEntity(
          id: ellipse.id,
          kind: PatternMirrorEntityKind.ellipse,
          construction: ellipse.construction,
          centerPointId: ellipse.centerPointId,
          startPointId: '',
          majorPointId: ellipse.majorPointId,
          minorPointId: ellipse.minorPointId,
          majorPointNegId: ellipse.majorPointNegId,
          minorPointNegId: ellipse.minorPointNegId,
        ),
      for (final ellipseArc in ellipseArcs.values)
        ellipseArc.id: PatternMirrorSourceEntity(
          id: ellipseArc.id,
          kind: PatternMirrorEntityKind.ellipseArc,
          construction: ellipseArc.construction,
          centerPointId: ellipseArc.centerPointId,
          startPointId: ellipseArc.startPointId,
          endPointId: ellipseArc.endPointId,
          majorPointId: ellipseArc.majorPointId,
          minorPointId: ellipseArc.minorPointId,
        ),
    };
    return (pointsMap, entitiesMap);
  }

  /// Every already-committed Pattern/Mirror instance's own derived
  /// (synthetic-id) geometry, expanded fresh from current source geometry
  /// on every access - full associativity by construction, exactly like the
  /// backend's own read-time `Sketch.expand_pattern_and_mirror_instances`.
  /// Consumed by [patternMirrorGhosts] (rendering), [_patternMirrorEntityAt]
  /// (Select-mode hit-testing), and `sketch_canvas.dart`'s closed-profile
  /// fill painter (on-device feedback: "the patterned entities are not
  /// considered in the green shaded area indicating the closed profile" -
  /// that fill resolves a backend Profile's own `point_ids`, which may now
  /// reference either a real or a synthetic Point id).
  PatternMirrorExpansion get committedPatternMirrorExpansion {
    if (patternInstances.isEmpty && mirrorInstances.isEmpty) return PatternMirrorExpansion.empty;
    final (pointsMap, entitiesMap) = _patternMirrorSourceMaps();
    return expandPatternAndMirrorInstances(
      points: pointsMap,
      entities: entitiesMap,
      patternInstances: [for (final view in patternInstances.values) _toExpansionPatternInstance(view)],
      mirrorInstances: [
        for (final view in mirrorInstances.values)
          PatternMirrorMirrorInstance(id: view.id, sourceEntityIds: view.sourceEntityIds, mirrorLineId: view.mirrorLineId),
      ],
    );
  }

  /// Resolves [pointId] against [expansion]'s own synthetic points first,
  /// falling back to a real Point - the reverse priority of most other
  /// resolution in this controller, but correct here: a *welded* synthetic
  /// point (see `pattern_mirror_expansion.dart`'s own doc comment) reuses
  /// its real id, and [expansion] is already scoped to exactly the points
  /// actually referenced by its own [PatternMirrorExpansion.entities], so
  /// checking it first is never wrong and avoids a second map lookup for
  /// the common (non-welded, genuinely synthetic) case.
  (double, double)? _resolvePatternMirrorPoint(PatternMirrorExpansion expansion, String pointId) {
    final synthetic = expansion.points[pointId];
    if (synthetic != null) return synthetic;
    final real = points[pointId];
    return real == null ? null : (real.x, real.y);
  }

  DrawGhost? _ghostForExpandedEntity(PatternMirrorExpansion expansion, PatternMirrorExpandedEntity entity) {
    switch (entity.kind) {
      case PatternMirrorEntityKind.line:
        final start = _resolvePatternMirrorPoint(expansion, entity.startPointId);
        final end = _resolvePatternMirrorPoint(expansion, entity.endPointId);
        if (start == null || end == null) return null;
        return LineGhost(startX: start.$1, startY: start.$2, endX: end.$1, endY: end.$2);
      case PatternMirrorEntityKind.circle:
        final center = _resolvePatternMirrorPoint(expansion, entity.centerPointId!);
        final edge = _resolvePatternMirrorPoint(expansion, entity.startPointId);
        if (center == null || edge == null) return null;
        return CircleGhost(centerX: center.$1, centerY: center.$2, edgeX: edge.$1, edgeY: edge.$2);
      case PatternMirrorEntityKind.arc:
        final center = _resolvePatternMirrorPoint(expansion, entity.centerPointId!);
        final start = _resolvePatternMirrorPoint(expansion, entity.startPointId);
        final end = _resolvePatternMirrorPoint(expansion, entity.endPointId);
        if (center == null || start == null || end == null) return null;
        return ArcGhost(centerX: center.$1, centerY: center.$2, startX: start.$1, startY: start.$2, endX: end.$1, endY: end.$2);
      case PatternMirrorEntityKind.ellipse:
        final center = _resolvePatternMirrorPoint(expansion, entity.centerPointId!);
        final major = _resolvePatternMirrorPoint(expansion, entity.majorPointId!);
        final minor = _resolvePatternMirrorPoint(expansion, entity.minorPointId!);
        if (center == null || major == null || minor == null) return null;
        final minorRadius = math.sqrt(math.pow(minor.$1 - center.$1, 2) + math.pow(minor.$2 - center.$2, 2));
        return EllipseGhost(centerX: center.$1, centerY: center.$2, majorX: major.$1, majorY: major.$2, minorRadius: minorRadius);
      case PatternMirrorEntityKind.ellipseArc:
        final center = _resolvePatternMirrorPoint(expansion, entity.centerPointId!);
        final major = _resolvePatternMirrorPoint(expansion, entity.majorPointId!);
        final minor = _resolvePatternMirrorPoint(expansion, entity.minorPointId!);
        final start = _resolvePatternMirrorPoint(expansion, entity.startPointId);
        final end = _resolvePatternMirrorPoint(expansion, entity.endPointId);
        if (center == null || major == null || minor == null || start == null || end == null) return null;
        final minorRadius = math.sqrt(math.pow(minor.$1 - center.$1, 2) + math.pow(minor.$2 - center.$2, 2));
        final startAngle = _ellipseParametricAngle(center.$1, center.$2, major.$1, major.$2, minorRadius, start.$1, start.$2);
        final endAngle = _ellipseParametricAngle(center.$1, center.$2, major.$1, major.$2, minorRadius, end.$1, end.$2);
        return EllipseArcGhost(
          centerX: center.$1,
          centerY: center.$2,
          majorX: major.$1,
          majorY: major.$2,
          minorRadius: minorRadius,
          startAngle: startAngle,
          endAngle: endAngle,
        );
    }
  }

  /// Every Pattern/Mirror instance's own derived ghost geometry - both
  /// already-committed instances ([committedPatternMirrorExpansion], always
  /// shown) and the one currently being configured (the live preview,
  /// shown only once enough fields are filled in to mean something - an
  /// incomplete configuration previews nothing, same as
  /// [offsetPreviewGhosts]'s own null-distance case). Consumed by
  /// `sketch_canvas.dart`/`sketch_screen.dart`'s embedded-3D-view ghost
  /// rendering exactly like [offsetPreviewGhosts] already is.
  List<DrawGhost> get patternMirrorGhosts {
    final committed = committedPatternMirrorExpansion;
    final ghosts = <DrawGhost>[
      for (final entity in committed.entities)
        if (_ghostForExpandedEntity(committed, entity) case final ghost?) ghost,
    ];

    final liveTargets = _patternPreviewTargets;
    if (liveTargets == null) return ghosts;
    final sourceIds = [for (final target in liveTargets) target.id];
    final (pointsMap, entitiesMap) = _patternMirrorSourceMaps();

    if (_patternMirrorOperation == SketchPatternMirrorOperation.pattern) {
      final spacing1 = _patternSpacing1;
      final hasDirection1 = _patternDirectionLineId != null || _patternDirectionFixedAxis != null;
      if (!hasDirection1 || spacing1 == null) return ghosts;
      final hasSecond = _patternHasSecondDirection && _patternCount2 > 1;
      final live = PatternMirrorPatternInstance(
        id: '__live_pattern_preview__',
        sourceEntityIds: sourceIds,
        direction1: PatternMirrorDirection(lineId: _patternDirectionLineId, fixedAxis: _patternDirectionFixedAxis),
        count1: _patternCount1,
        spacing1: spacing1,
        reverse1: _patternReverse1,
        direction2: hasSecond
            ? PatternMirrorDirection(lineId: _patternDirection2LineId, fixedAxis: _patternDirection2FixedAxis)
            : null,
        count2: hasSecond ? _patternCount2 : 1,
        spacing2: hasSecond ? (_patternSpacing2 ?? 0.0) : 0.0,
        reverse2: hasSecond ? _patternReverse2 : false,
      );
      final expansion = expandPatternAndMirrorInstances(
        points: pointsMap,
        entities: entitiesMap,
        patternInstances: [live],
        mirrorInstances: const [],
      );
      ghosts.addAll([
        for (final entity in expansion.entities)
          if (_ghostForExpandedEntity(expansion, entity) case final ghost?) ghost,
      ]);
    } else {
      final lineId = _mirrorLineId;
      if (lineId == null) return ghosts;
      final live = PatternMirrorMirrorInstance(
        id: '__live_mirror_preview__',
        sourceEntityIds: sourceIds,
        mirrorLineId: lineId,
      );
      final expansion = expandPatternAndMirrorInstances(
        points: pointsMap,
        entities: entitiesMap,
        patternInstances: const [],
        mirrorInstances: [live],
      );
      ghosts.addAll([
        for (final entity in expansion.entities)
          if (_ghostForExpandedEntity(expansion, entity) case final ghost?) ghost,
      ]);
    }
    return ghosts;
  }

  /// [patternMirrorGhosts]' own subset for exactly one committed instance
  /// ([instanceId]) - unlike that flat list, which carries no id at all
  /// (its whole point is being a plain, already-mixed bag ready to render),
  /// this is what a hover/selected-instance highlight needs: something to
  /// key a *different* paint color off. Bug fix (on-device feedback:
  /// "patterned curves/lines are still not selectable, dynamic highlight
  /// isn't working"): `sketch_canvas.dart`'s own ghost painter used to
  /// always draw every committed instance's own derived copies in the
  /// exact same plain ghost color, with zero awareness of
  /// [hoveredEntity]/[selectionSet] at all - unlike every real Line/Circle/
  /// Arc's own paint loop, which already checks both. So even once a
  /// Pattern/Mirror instance genuinely was selected (`selectionSet` held a
  /// real [SelectionKind.patternInstance]/[SelectionKind.mirrorInstance]
  /// entry), nothing on screen ever showed it - indistinguishable from "the
  /// tap did nothing at all" from the user's own point of view.
  List<DrawGhost> patternMirrorGhostsForInstance(String instanceId) {
    final committed = committedPatternMirrorExpansion;
    return [
      for (final entity in committed.entities)
        if (entity.ownerInstanceId == instanceId)
          if (_ghostForExpandedEntity(committed, entity) case final ghost?) ghost,
    ];
  }

  /// Distance from `(x, y)` to [entity]'s own current (real-geometry-
  /// resolved) shape - a Circle/Arc is approximated by distance to its own
  /// full circle (good enough for "which instance did I tap", unlike
  /// [_entityAt]'s own Arc branch, which needs the exact swept range for a
  /// *real* Arc's precise selection). Null when a referenced Point can't be
  /// resolved (shouldn't happen for anything [committedPatternMirrorExpansion]
  /// itself produced, but stays null-safe regardless).
  double? _patternMirrorEntityDistance(
    PatternMirrorExpansion expansion,
    PatternMirrorExpandedEntity entity,
    double x,
    double y,
  ) {
    if (entity.kind == PatternMirrorEntityKind.line) {
      final start = _resolvePatternMirrorPoint(expansion, entity.startPointId);
      final end = _resolvePatternMirrorPoint(expansion, entity.endPointId);
      if (start == null || end == null) return null;
      return _distanceToSegment(x, y, start.$1, start.$2, end.$1, end.$2);
    }
    if (entity.kind == PatternMirrorEntityKind.ellipse || entity.kind == PatternMirrorEntityKind.ellipseArc) {
      // Approximated by distance to the *full* ellipse boundary, same
      // simplification the Circle/Arc branch below already makes for Arc -
      // good enough for "which instance did I tap", not exact swept-range
      // precision.
      final center = _resolvePatternMirrorPoint(expansion, entity.centerPointId!);
      final major = _resolvePatternMirrorPoint(expansion, entity.majorPointId!);
      final minor = _resolvePatternMirrorPoint(expansion, entity.minorPointId!);
      if (center == null || major == null || minor == null) return null;
      final minorRadius = math.sqrt(math.pow(minor.$1 - center.$1, 2) + math.pow(minor.$2 - center.$2, 2));
      return _approxDistanceToEllipseBoundary(x, y, center.$1, center.$2, major.$1, major.$2, minorRadius);
    }
    final center = _resolvePatternMirrorPoint(expansion, entity.centerPointId!);
    final radiusRef = _resolvePatternMirrorPoint(expansion, entity.startPointId);
    if (center == null || radiusRef == null) return null;
    final r = math.sqrt(math.pow(radiusRef.$1 - center.$1, 2) + math.pow(radiusRef.$2 - center.$2, 2));
    final distanceToCenter = math.sqrt(math.pow(x - center.$1, 2) + math.pow(y - center.$2, 2));
    return (distanceToCenter - r).abs();
  }

  /// Select mode's own dedicated hit-test against every committed Pattern/
  /// Mirror instance's derived geometry (on-device feedback: "the patterned
  /// entity is not selectable and therefore not deletable") - deliberately
  /// NOT folded into [_entityAt] itself (shared by every tool mode - Draw/
  /// Offset/Trim/Convert/Dimension/Pattern's own picking phase), since a
  /// patterned/mirrored copy should only ever be tappable as "the whole
  /// owning instance" in Select mode, never as a snap/pick target for those
  /// other tools (it isn't a real, independently addressable entity). Only
  /// ever consulted as a fallback once [_entityAt] itself finds nothing
  /// (see [_resolveSelectableAt]), so real geometry always wins a tap that
  /// happens to land on both. Returns a [SketchSelection] whose own `id` is
  /// the *owning instance's* id, not the tapped synthetic sub-entity's own.
  SketchSelection? _patternMirrorEntityAt(double x, double y, double radius) {
    final expansion = committedPatternMirrorExpansion;
    if (expansion.isEmpty) return null;
    PatternMirrorExpandedEntity? best;
    double bestDistance = double.infinity;
    for (final entity in expansion.entities) {
      final distance = _patternMirrorEntityDistance(expansion, entity, x, y);
      if (distance != null && distance <= radius && distance < bestDistance) {
        bestDistance = distance;
        best = entity;
      }
    }
    if (best == null) return null;
    return SketchSelection(
      kind: best.isMirror ? SelectionKind.mirrorInstance : SelectionKind.patternInstance,
      id: best.ownerInstanceId,
    );
  }

  /// Trim/Extend's ribbon mode toggle ("Trim"/"Corner", mutually exclusive -
  /// see `sketch_trim_bar.dart`). Off (plain per-tap trim/extend, unchanged)
  /// is the default on entering the tool; on switches taps over to
  /// [_toggleTrimCornerPick]'s two-entity accumulator instead, confirmed via
  /// [confirmTrimCorner]. Always clears whatever's currently picked when
  /// switching - the two submodes pick for entirely different purposes, so
  /// carrying a stale pick across the switch would be misleading.
  bool _trimCornerMode = false;
  bool get trimCornerMode => _trimCornerMode;

  void setTrimCornerMode(bool enabled) {
    if (_trimCornerMode == enabled) return;
    _trimCornerMode = enabled;
    _selectionSet.clear();
    notifyListeners();
  }

  /// Corner submode's own tap accumulator - reuses [_selectionSet] purely as
  /// storage, same convention [_toggleOffsetChainPick] already established
  /// for a different Tools mode. A second tap on an already-picked entity
  /// removes it; picking a third entity while two are already held drops the
  /// oldest first (a rolling window of the two most recent picks), so a
  /// misclick is always recoverable with one more tap rather than needing to
  /// clear both first.
  void _toggleTrimCornerPick(SketchSelection hit) {
    final index = _selectionSet.indexWhere((s) => s.sameAs(hit));
    if (index != -1) {
      _selectionSet.removeAt(index);
    } else {
      if (_selectionSet.length >= 2) _selectionSet.removeAt(0);
      _selectionSet.add(hit);
    }
    notifyListeners();
  }

  /// One entity's own two endpoints (plus, for an Arc, its underlying
  /// circle's center/radius) - [confirmTrimCorner]'s shared geometry shape
  /// for both a Line and an Arc, so the intersection math below doesn't need
  /// to special-case which kind it's looking at beyond "does it have a
  /// center".
  ({String aId, double ax, double ay, String bId, double bx, double by, double? cx, double? cy, double? r})?
      _cornerShapeFor(SketchSelection selection) {
    switch (selection.kind) {
      case SelectionKind.line:
        final line = lines[selection.id];
        if (line == null) return null;
        final p1 = points[line.startPointId];
        final p2 = points[line.endPointId];
        if (p1 == null || p2 == null) return null;
        return (
          aId: line.startPointId,
          ax: p1.x,
          ay: p1.y,
          bId: line.endPointId,
          bx: p2.x,
          by: p2.y,
          cx: null,
          cy: null,
          r: null,
        );
      case SelectionKind.arc:
        final arc = arcs[selection.id];
        if (arc == null) return null;
        final center = points[arc.centerPointId];
        final p1 = points[arc.startPointId];
        final p2 = points[arc.endPointId];
        if (center == null || p1 == null || p2 == null) return null;
        final dx = p1.x - center.x;
        final dy = p1.y - center.y;
        return (
          aId: arc.startPointId,
          ax: p1.x,
          ay: p1.y,
          bId: arc.endPointId,
          bx: p2.x,
          by: p2.y,
          cx: center.x,
          cy: center.y,
          r: math.sqrt(dx * dx + dy * dy),
        );
      default:
        return null;
    }
  }

  /// Classic two-line determinant intersection, treating both as infinite
  /// (not just their own segment) - exactly what "extend to a corner" means
  /// for two Lines. Null for parallel/coincident lines (determinant ~0).
  ({double x, double y})? _lineLineIntersection(
    double x1,
    double y1,
    double x2,
    double y2,
    double x3,
    double y3,
    double x4,
    double y4,
  ) {
    final denom = (x1 - x2) * (y3 - y4) - (y1 - y2) * (x3 - x4);
    if (denom.abs() < 1e-9) return null;
    final t = ((x1 - x3) * (y3 - y4) - (y1 - y3) * (x3 - x4)) / denom;
    return (x: x1 + t * (x2 - x1), y: y1 + t * (y2 - y1));
  }

  /// An infinite line's intersection(s) with a circle - up to two points,
  /// via the standard quadratic-in-t parametrization. Empty if the line
  /// misses the circle entirely.
  List<({double x, double y})> _lineCircleIntersections(
    double x1,
    double y1,
    double x2,
    double y2,
    double cx,
    double cy,
    double r,
  ) {
    final dx = x2 - x1;
    final dy = y2 - y1;
    final fx = x1 - cx;
    final fy = y1 - cy;
    final a = dx * dx + dy * dy;
    if (a < 1e-12) return const [];
    final b = 2 * (fx * dx + fy * dy);
    final c = fx * fx + fy * fy - r * r;
    final disc = b * b - 4 * a * c;
    if (disc < 0) return const [];
    final sqrtDisc = math.sqrt(disc);
    final t1 = (-b - sqrtDisc) / (2 * a);
    final t2 = (-b + sqrtDisc) / (2 * a);
    return [
      (x: x1 + t1 * dx, y: y1 + t1 * dy),
      if (disc > 1e-9) (x: x1 + t2 * dx, y: y1 + t2 * dy),
    ];
  }

  /// Two circles' intersection(s) - up to two points, via the standard
  /// radical-line construction. Empty if the circles don't actually cross
  /// (too far apart, one nested inside the other, or concentric).
  List<({double x, double y})> _circleCircleIntersections(
    double c1x,
    double c1y,
    double r1,
    double c2x,
    double c2y,
    double r2,
  ) {
    final dx = c2x - c1x;
    final dy = c2y - c1y;
    final d = math.sqrt(dx * dx + dy * dy);
    if (d < 1e-9 || d > r1 + r2 || d < (r1 - r2).abs()) return const [];
    final a = (r1 * r1 - r2 * r2 + d * d) / (2 * d);
    final hSq = r1 * r1 - a * a;
    final h = hSq > 0 ? math.sqrt(hSq) : 0.0;
    final xm = c1x + a * dx / d;
    final ym = c1y + a * dy / d;
    final rx = -dy * (h / d);
    final ry = dx * (h / d);
    return [
      (x: xm + rx, y: ym + ry),
      if (h > 1e-9) (x: xm - rx, y: ym - ry),
    ];
  }

  double _cornerMoveCostSq(
    ({String aId, double ax, double ay, String bId, double bx, double by, double? cx, double? cy, double? r}) shape,
    ({double x, double y}) point,
  ) {
    final da = (shape.ax - point.x) * (shape.ax - point.x) + (shape.ay - point.y) * (shape.ay - point.y);
    final db = (shape.bx - point.x) * (shape.bx - point.x) + (shape.by - point.y) * (shape.by - point.y);
    return da < db ? da : db;
  }

  /// Dispatches to whichever of [_lineLineIntersection]/
  /// [_lineCircleIntersections]/[_circleCircleIntersections] fits the two
  /// shapes (by whether each has a center - a Line never does, an Arc
  /// always does), then picks whichever candidate solution minimizes the
  /// total distance both entities' near endpoints would have to move -
  /// the same "closest plausible corner" a real CAD tool's own extend-to-
  /// intersect resolves to, without needing to know where the user actually
  /// clicked (this whole flow's only input is which two entities got
  /// picked, not a click position on either).
  ({double x, double y})? _cornerIntersection(
    ({String aId, double ax, double ay, String bId, double bx, double by, double? cx, double? cy, double? r}) shapeA,
    ({String aId, double ax, double ay, String bId, double bx, double by, double? cx, double? cy, double? r}) shapeB,
  ) {
    final candidates = <({double x, double y})>[];
    if (shapeA.cx == null && shapeB.cx == null) {
      final p = _lineLineIntersection(shapeA.ax, shapeA.ay, shapeA.bx, shapeA.by, shapeB.ax, shapeB.ay, shapeB.bx, shapeB.by);
      if (p != null) candidates.add(p);
    } else if (shapeA.cx == null || shapeB.cx == null) {
      final line = shapeA.cx == null ? shapeA : shapeB;
      final circle = shapeA.cx == null ? shapeB : shapeA;
      candidates.addAll(
        _lineCircleIntersections(line.ax, line.ay, line.bx, line.by, circle.cx!, circle.cy!, circle.r!),
      );
    } else {
      candidates.addAll(
        _circleCircleIntersections(shapeA.cx!, shapeA.cy!, shapeA.r!, shapeB.cx!, shapeB.cy!, shapeB.r!),
      );
    }
    if (candidates.isEmpty) return null;
    candidates.sort((p1, p2) {
      final cost1 = _cornerMoveCostSq(shapeA, p1) + _cornerMoveCostSq(shapeB, p1);
      final cost2 = _cornerMoveCostSq(shapeA, p2) + _cornerMoveCostSq(shapeB, p2);
      return cost1.compareTo(cost2);
    });
    return candidates.first;
  }

  ({String pointId, double x, double y}) _nearestCornerEndpoint(
    ({String aId, double ax, double ay, String bId, double bx, double by, double? cx, double? cy, double? r}) shape,
    double ix,
    double iy,
  ) {
    final da = (shape.ax - ix) * (shape.ax - ix) + (shape.ay - iy) * (shape.ay - iy);
    final db = (shape.bx - ix) * (shape.bx - ix) + (shape.by - iy) * (shape.by - iy);
    return da <= db ? (pointId: shape.aId, x: shape.ax, y: shape.ay) : (pointId: shape.bId, x: shape.bx, y: shape.by);
  }

  /// Corner submode's ribbon Tick: extends the two picked Lines/Arcs to
  /// their mutual intersection and moves each one's own nearer endpoint
  /// Point there, forming a corner. Purely client-computed (no dedicated
  /// backend endpoint) - it's just two ordinary Point moves, the same
  /// [_api.updatePoint] call/undo shape [_handleTrimLineTap]'s own
  /// unshared-endpoint case already uses. Stays in Corner submode afterward
  /// (picks clear, ready for another corner), same "leaves the tool hot for
  /// another attempt" convention every other Trim/Extend tap already
  /// follows. A no-op (with [errorMessage] set) if the two picked entities
  /// don't actually meet anywhere (e.g. parallel lines).
  Future<void> confirmTrimCorner() async {
    if (_busy || _sketchId == null) return;
    if (_selectionSet.length != 2) return;
    final shapeA = _cornerShapeFor(_selectionSet[0]);
    final shapeB = _cornerShapeFor(_selectionSet[1]);
    if (shapeA == null || shapeB == null) return;
    final intersection = _cornerIntersection(shapeA, shapeB);
    if (intersection == null) {
      errorMessage = "These entities don't meet at a corner";
      notifyListeners();
      return;
    }
    final ix = intersection.x;
    final iy = intersection.y;
    final moveA = _nearestCornerEndpoint(shapeA, ix, iy);
    final moveB = _nearestCornerEndpoint(shapeB, ix, iy);
    await _runGuarded(() async {
      final sketchId = _sketchId!;
      final originAX = moveA.x;
      final originAY = moveA.y;
      final originBX = moveB.x;
      final originBY = moveB.y;
      await _api.updatePoint(sketchId, moveA.pointId, ix, iy);
      points[moveA.pointId] = SketchPointView(id: moveA.pointId, x: ix, y: iy);
      await _api.updatePoint(sketchId, moveB.pointId, ix, iy);
      points[moveB.pointId] = SketchPointView(id: moveB.pointId, x: ix, y: iy);
      _pushUndo(() async {
        await _api.updatePoint(sketchId, moveA.pointId, originAX, originAY);
        points[moveA.pointId] = SketchPointView(id: moveA.pointId, x: originAX, y: originAY);
        await _api.updatePoint(sketchId, moveB.pointId, originBX, originBY);
        points[moveB.pointId] = SketchPointView(id: moveB.pointId, x: originBX, y: originBY);
      });
      await _solveAndTrackDof();
    });
    _selectionSet.clear();
    notifyListeners();
  }

  Future<void> _handleTrimTap(double hitRadius) {
    // Only a tap on a group's member or source can dissolve one (a corner pick never does): no snapshot, and no wait, for any other.
    final hit = _trimCornerMode ? null : _entityAt(cursorX, cursorY, hitRadius);
    if (hit == null || !_isOffsetGroupMemberOrSource(hit.id)) return _handleTrimTapBody(hitRadius);
    final x = cursorX, y = cursorY;
    return _undoRestoresDissolvedOffsets(
      () => _handleTrimTapBody(hitRadius),
      restoreInputs: () {
        cursorX = x;
        cursorY = y;
      },
    );
  }

  bool _isOffsetGroupMemberOrSource(String entityId) =>
      _offsetGroups.values.any((g) => g.offsetEntityIds.contains(entityId) || g.sourceEntityIds.contains(entityId));

  Future<void> _handleTrimTapBody(double hitRadius) async {
    if (_busy || _sketchId == null) return;
    final hit = _entityAt(cursorX, cursorY, hitRadius);
    if (hit == null) return;
    if (_refuseOriginAxisEdit(hit, 'trimmed')) return;
    if (_trimCornerMode) {
      if (hit.kind != SelectionKind.line && hit.kind != SelectionKind.arc) return;
      _toggleTrimCornerPick(hit);
      return;
    }
    switch (hit.kind) {
      case SelectionKind.line:
        await _handleTrimLineTap(hit.id);
      case SelectionKind.circle:
        await _handleTrimCircleTap(hit.id);
      case SelectionKind.arc:
        await _handleTrimArcTap(hit.id);
      case SelectionKind.ellipse:
        await _handleTrimEllipseTap(hit.id);
      default:
        return;
    }
  }

  /// P37 (on-device feedback: "trim/extend should prioritize the part of
  /// the line clicked, it maybe the middle, eg. a line completely crossing
  /// through a circle"): tries [SketchApiClient.splitTrimLine] first
  /// (click-position-based - removes just the clicked segment when it's
  /// genuinely bracketed by two interior crossings), falling back to the
  /// original nearest-endpoint [SketchApiClient.trimLine] behaviour on a
  /// 422 (see that method's own doc comment for exactly what 422 means
  /// here) - every other failure propagates normally. This preserves 100%
  /// of the original single-endpoint trim/extend behaviour for every case
  /// split-trim doesn't apply to, additive rather than a replacement.
  Future<void> _handleTrimLineTap(String lineId) async {
    final line = lines[lineId];
    if (line == null) return;
    final start = points[line.startPointId];
    final end = points[line.endPointId];
    if (start == null || end == null) return;
    final originalConstruction = line.construction;
    final originalStartPointId = line.startPointId;
    final originalEndPointId = line.endPointId;

    await _runGuarded(() async {
      try {
        final result = await _api.splitTrimLine(_sketchId!, lineId, cursorX, cursorY);
        lines.remove(lineId);
        for (final split in [result.line1, result.line2]) {
          lines[split.id] = SketchLineView(
            id: split.id,
            startPointId: split.startPointId,
            endPointId: split.endPointId,
            construction: split.construction,
          );
        }
        // The two new boundary Points (one per split line, at each
        // crossing) aren't in `points` yet - `_solveAndTrackDof` below
        // fully refreshes `points` from the backend's own authoritative
        // solve response (see its own doc comment), so they land correctly
        // without needing to be staged here first.
        final newLine1Id = result.line1.id;
        final newLine2Id = result.line2.id;
        _pushUndo(() async {
          await _api.deleteLine(_sketchId!, newLine1Id);
          lines.remove(newLine1Id);
          await _api.deleteLine(_sketchId!, newLine2Id);
          lines.remove(newLine2Id);
          final restored = await _api.createLine(
            _sketchId!,
            originalStartPointId,
            originalEndPointId,
            construction: originalConstruction,
          );
          lines[restored.id] = SketchLineView(
            id: restored.id,
            startPointId: restored.startPointId,
            endPointId: restored.endPointId,
            construction: restored.construction,
          );
        });
        await _solveAndTrackDof();
        return;
      } on ApiException catch (e) {
        if (e.statusCode != 422) rethrow;
        // Not bracketed by two interior crossings - fall through to the
        // original single-endpoint trim/extend below, unmodified.
      }

      final toStartSq =
          (cursorX - start.x) * (cursorX - start.x) + (cursorY - start.y) * (cursorY - start.y);
      final toEndSq = (cursorX - end.x) * (cursorX - end.x) + (cursorY - end.y) * (cursorY - end.y);
      final movedPointId = toStartSq <= toEndSq ? line.startPointId : line.endPointId;
      final keptPointId = movedPointId == line.startPointId ? line.endPointId : line.startPointId;
      final movedPointOldX = movedPointId == line.startPointId ? start.x : end.x;
      final movedPointOldY = movedPointId == line.startPointId ? start.y : end.y;

      final result = await _api.trimLine(_sketchId!, lineId, movedPointId);
      lines[result.line.id] = SketchLineView(
        id: result.line.id,
        startPointId: result.line.startPointId,
        endPointId: result.line.endPointId,
        construction: result.line.construction,
      );
      points[result.movedPoint.id] = SketchPointView(
        id: result.movedPoint.id,
        x: result.movedPoint.x,
        y: result.movedPoint.y,
      );
      if (result.createdNewPoint) {
        // The shared-Point case: the trimmed Line (same id, per
        // `trim_or_extend_line`) now points at a brand-new Point instead of
        // `movedPointId`, which is left untouched (still possibly shared
        // with other geometry) - there's no API to repoint a Line's
        // endpoint id directly (`PATCH .../lines/{id}` only takes
        // `length`/`construction`), so undo deletes this Line and its new
        // Point, then recreates the Line fresh between the two *original*
        // endpoints, same fresh-id-on-recreation convention as
        // [_restoreDeletedEntities].
        final newPointId = result.movedPoint.id;
        _pushUndo(() async {
          await _api.deleteLine(_sketchId!, lineId);
          lines.remove(lineId);
          await _api.deletePoint(_sketchId!, newPointId);
          points.remove(newPointId);
          final restored = await _api.createLine(
            _sketchId!,
            movedPointId,
            keptPointId,
            construction: originalConstruction,
          );
          lines[restored.id] = SketchLineView(
            id: restored.id,
            startPointId: restored.startPointId,
            endPointId: restored.endPointId,
            construction: restored.construction,
          );
        });
      } else {
        // The unshared-endpoint case: `movedPointId` itself moved in place,
        // so undo is a plain position revert.
        _pushUndo(() async {
          await _api.updatePoint(_sketchId!, movedPointId, movedPointOldX, movedPointOldY);
          points[movedPointId] = SketchPointView(id: movedPointId, x: movedPointOldX, y: movedPointOldY);
        });
      }

      await _solveAndTrackDof();
    });
  }

  /// P36 (on-device feedback: "trim/extend should work on circles curves
  /// and splines"): [SketchApiClient.trimArc] mirrors [trimLine]'s own
  /// nearest-endpoint contract exactly, so this handler is a near-verbatim
  /// copy of the Line case above (split-trim doesn't apply to a curved
  /// entity - there's no equivalent "clicked the middle segment" case for
  /// an Arc the way there is for a straight Line).
  Future<void> _handleTrimArcTap(String arcId) async {
    final arc = arcs[arcId];
    if (arc == null) return;
    final start = points[arc.startPointId];
    final end = points[arc.endPointId];
    if (start == null || end == null) return;
    final originalConstruction = arc.construction;

    await _runGuarded(() async {
      final toStartSq =
          (cursorX - start.x) * (cursorX - start.x) + (cursorY - start.y) * (cursorY - start.y);
      final toEndSq = (cursorX - end.x) * (cursorX - end.x) + (cursorY - end.y) * (cursorY - end.y);
      final movedPointId = toStartSq <= toEndSq ? arc.startPointId : arc.endPointId;
      final keptPointId = movedPointId == arc.startPointId ? arc.endPointId : arc.startPointId;
      final movedPointOldX = movedPointId == arc.startPointId ? start.x : end.x;
      final movedPointOldY = movedPointId == arc.startPointId ? start.y : end.y;
      final centerPointId = arc.centerPointId;

      final result = await _api.trimArc(_sketchId!, arcId, movedPointId);
      arcs[result.arc.id] = SketchArcView(
        id: result.arc.id,
        centerPointId: result.arc.centerPointId,
        startPointId: result.arc.startPointId,
        endPointId: result.arc.endPointId,
        construction: result.arc.construction,
      );
      points[result.movedPoint.id] = SketchPointView(
        id: result.movedPoint.id,
        x: result.movedPoint.x,
        y: result.movedPoint.y,
      );
      if (result.createdNewPoint) {
        final newPointId = result.movedPoint.id;
        _pushUndo(() async {
          await _api.deleteArc(_sketchId!, arcId);
          arcs.remove(arcId);
          await _api.deletePoint(_sketchId!, newPointId);
          points.remove(newPointId);
          final restored = await _api.createArc(
            _sketchId!,
            centerPointId,
            movedPointId,
            keptPointId,
            construction: originalConstruction,
          );
          _noteStructural(restored.id, restored.structuralConstraintIds);
          arcs[restored.id] = SketchArcView(
            id: restored.id,
            centerPointId: restored.centerPointId,
            startPointId: restored.startPointId,
            endPointId: restored.endPointId,
            construction: restored.construction,
          );
        });
      } else {
        _pushUndo(() async {
          await _api.updatePoint(_sketchId!, movedPointId, movedPointOldX, movedPointOldY);
          points[movedPointId] = SketchPointView(id: movedPointId, x: movedPointOldX, y: movedPointOldY);
        });
      }

      await _solveAndTrackDof();
    });
  }

  /// P36: a Circle has no endpoint to move - trimming it converts it into
  /// an Arc excluding whichever segment [cursorX]/[cursorY] falls on (see
  /// the backend's `Sketch.trim_circle`). The original Circle's own
  /// `radius_point_id`/`cardinal_point_ids` are never reused by the new
  /// Arc - the backend now auto-prunes them (on-device feedback: "when...
  /// trimming[,] I end up with floating, redundant points" -
  /// `Sketch._prune_orphaned_points`), and this drops them from local
  /// state too via `result.prunedPointIds`. Undo still recreates a plain
  /// Circle at the original centre/radius Points, not the exact pruned
  /// cardinal Points/constraints (a fresh `createCircle` call makes
  /// brand-new ones) - a real, accepted imperfection, the same
  /// "additive, not exhaustive" scope this whole round of trim work has
  /// kept to elsewhere; the fix here is that a *forward* trim no longer
  /// leaves stale, already-deleted Points sitting in local state.
  Future<void> _handleTrimCircleTap(String circleId) async {
    final circle = circles[circleId];
    if (circle == null) return;
    final centerPointId = circle.centerPointId;
    final radiusPointId = circle.radiusPointId;
    final originalConstruction = circle.construction;

    await _runGuarded(() async {
      final result = await _api.trimCircle(_sketchId!, circleId, cursorX, cursorY);
      final arcDto = result.arc;
      circles.remove(circleId);
      for (final pointId in result.prunedPointIds) {
        points.remove(pointId);
      }
      _noteStructural(arcDto.id, arcDto.structuralConstraintIds);
      arcs[arcDto.id] = SketchArcView(
        id: arcDto.id,
        centerPointId: arcDto.centerPointId,
        startPointId: arcDto.startPointId,
        endPointId: arcDto.endPointId,
        construction: arcDto.construction,
      );
      final newArcId = arcDto.id;
      _pushUndo(() async {
        await _api.deleteArc(_sketchId!, newArcId);
        arcs.remove(newArcId);
        final restored = await _api.createCircle(
          _sketchId!,
          centerPointId,
          radiusPointId,
          construction: originalConstruction,
        );
        _noteStructural(restored.id, restored.structuralConstraintIds);
        circles[restored.id] = SketchCircleView(
          id: restored.id,
          centerPointId: restored.centerPointId,
          radiusPointId: restored.radiusPointId,
          construction: restored.construction,
          cardinalPointIds: restored.cardinalPointIds,
        );
      });
      await _solveAndTrackDof();
    });
  }

  /// [_handleTrimCircleTap]'s Ellipse-shaped sibling: v1 (only trims
  /// against a Line - see the backend's `Sketch.trim_ellipse` doc comment)
  /// converts [ellipseId] into an EllipseArc excluding whichever segment
  /// [cursorX]/[cursorY] falls on. The original Ellipse's own negative
  /// axis-tip Points (and its own minor-axis Point, never reused -
  /// `add_ellipse_arc` always places a fresh one) are pruned server-side
  /// and dropped from local state here too via `result.prunedPointIds`,
  /// same "no floating, redundant points" fix [_handleTrimCircleTap]
  /// already established. Undo recreates a plain Ellipse at the original
  /// centre/major Points and live minor radius, not the exact pruned
  /// Points/constraints - same accepted "additive, not exhaustive"
  /// imperfection [_handleTrimCircleTap]'s own doc comment already notes.
  Future<void> _handleTrimEllipseTap(String ellipseId) async {
    final ellipse = ellipses[ellipseId];
    if (ellipse == null) return;
    final centerPointId = ellipse.centerPointId;
    final majorPointId = ellipse.majorPointId;
    final minorRadius = ellipse.minorRadius;
    final originalConstruction = ellipse.construction;

    await _runGuarded(() async {
      final result = await _api.trimEllipse(_sketchId!, ellipseId, cursorX, cursorY);
      final ellipseArcDto = result.ellipseArc;
      ellipses.remove(ellipseId);
      // The old Ellipse's own axis Lines are deleted server-side too (see
      // `Sketch.delete_ellipse`), but that isn't reflected in
      // `prunedPointIds` (Point ids only) - same cleanup the "Delete"
      // selection action already does for a plain Ellipse delete.
      lines.remove(ellipse.majorAxisLineId);
      lines.remove(ellipse.minorAxisLineId);
      for (final pointId in result.prunedPointIds) {
        points.remove(pointId);
      }
      _noteStructural(ellipseArcDto.id, ellipseArcDto.structuralConstraintIds);
      ellipseArcs[ellipseArcDto.id] = SketchEllipseArcView(
        id: ellipseArcDto.id,
        centerPointId: ellipseArcDto.centerPointId,
        majorPointId: ellipseArcDto.majorPointId,
        minorPointId: ellipseArcDto.minorPointId,
        startPointId: ellipseArcDto.startPointId,
        endPointId: ellipseArcDto.endPointId,
        majorAxisLineId: ellipseArcDto.majorAxisLineId,
        minorAxisLineId: ellipseArcDto.minorAxisLineId,
        minorRadius: ellipseArcDto.minorRadius,
        construction: ellipseArcDto.construction,
      );
      lines[ellipseArcDto.majorAxisLineId] = SketchLineView(
        id: ellipseArcDto.majorAxisLineId,
        startPointId: ellipseArcDto.centerPointId,
        endPointId: ellipseArcDto.majorPointId,
        construction: true,
      );
      lines[ellipseArcDto.minorAxisLineId] = SketchLineView(
        id: ellipseArcDto.minorAxisLineId,
        startPointId: ellipseArcDto.centerPointId,
        endPointId: ellipseArcDto.minorPointId,
        construction: true,
      );
      final newArcId = ellipseArcDto.id;
      _pushUndo(() async {
        await _api.deleteEllipseArc(_sketchId!, newArcId);
        ellipseArcs.remove(newArcId);
        lines.remove(ellipseArcDto.majorAxisLineId);
        lines.remove(ellipseArcDto.minorAxisLineId);
        final restored = await _api.createEllipse(
          _sketchId!,
          centerPointId,
          majorPointId,
          minorRadius,
          construction: originalConstruction,
        );
        _noteStructural(restored.id, restored.structuralConstraintIds);
        ellipses[restored.id] = SketchEllipseView(
          id: restored.id,
          centerPointId: restored.centerPointId,
          majorPointId: restored.majorPointId,
          majorPointNegId: restored.majorPointNegId,
          minorPointId: restored.minorPointId,
          minorPointNegId: restored.minorPointNegId,
          majorAxisLineId: restored.majorAxisLineId,
          minorAxisLineId: restored.minorAxisLineId,
          minorRadius: restored.minorRadius,
          construction: restored.construction,
        );
        lines[restored.majorAxisLineId] = SketchLineView(
          id: restored.majorAxisLineId,
          startPointId: restored.majorPointNegId,
          endPointId: restored.majorPointId,
          construction: true,
        );
        lines[restored.minorAxisLineId] = SketchLineView(
          id: restored.minorAxisLineId,
          startPointId: restored.minorPointNegId,
          endPointId: restored.minorPointId,
          construction: true,
        );
      });
      await _solveAndTrackDof();
    });
  }

  /// Tapping an already-picked entity again removes it from the pick (so a
  /// mis-tap is easy to undo without exiting the tool); tapping a third,
  /// new entity starts a fresh pick with just that one; tapping empty
  /// canvas clears the current pick, or exits to [SketchMode.select] if
  /// nothing was picked at all (unchanged from Stage 13 item 5). Every
  /// successful pick re-derives the ghost set from scratch via
  /// [_rebuildDimensionGhosts] - there's no incremental ghost state to keep
  /// in sync.
  void _applyDimensionHit(SketchSelection? hit) {
    if (hit == null) {
      if (_dimensionSelection.isEmpty) {
        exitToSelectMode();
      } else {
        _dimensionSelection.clear();
        _ghosts = [];
        _activeGhostKey = null;
        notifyListeners();
      }
      return;
    }

    if (_dimensionSelection.any((s) => s.sameAs(hit))) {
      _dimensionSelection.removeWhere((s) => s.sameAs(hit));
    } else if (_dimensionSelection.length == 2 &&
        hit.kind == SelectionKind.point &&
        _dimensionSelection.every((s) => s.kind == SelectionKind.point)) {
      // Bug report 2026-11-18 part D: a third Point after two makes a three-point angle (the first pick is the vertex).
      _dimensionSelection.add(hit);
    } else if (_dimensionSelection.length >= 2) {
      _dimensionSelection
        ..clear()
        ..add(hit);
    } else {
      _dimensionSelection.add(hit);
    }
    _activeGhostKey = null;
    _rebuildDimensionGhosts();
    notifyListeners();
  }

  // Sketcher-roadmap Phase 4.3 v1: "bodyId:vertexIndex" -> the real Point
  // id [pickReferenceGhostVertex] already materialized for it, so re-
  // picking the same ghost vertex (e.g. after cancelling a pick, or to
  // dimension a second thing off the same corner) reuses that Point
  // rather than creating a duplicate. Session-only, like every other
  // client-side view cache in this file - reset on reload, never sent to
  // the backend (the backend's own source of truth is `Sketch.
  // external_references`, keyed by Point id in the other direction).
  final Map<String, String> _externalReferencePointIds = {};

  /// Sketcher-roadmap Phase 4.3 v1: dimension-mode's own body-vertex pick -
  /// called by [SketchCanvas] when a tap lands on one of its own
  /// `referenceGhostVertices` markers rather than any real sketch entity
  /// (see that widget's own hit-testing). Materializes the vertex as a
  /// real backend Point on first pick (reusing the same Point on every
  /// later re-pick, via [_externalReferencePointIds]), then hands it
  /// straight to [_applyDimensionHit] as an ordinary [SelectionKind.point]
  /// hit - a materialized external-reference Point is indistinguishable
  /// from any other Point from this call onward, so every existing ghost-
  /// building/confirm/undo path already works against it unmodified. A
  /// no-op if this Sketch wasn't opened from a Part (no [_documentPartId]/
  /// [_documentSketchFeatureId] to call the endpoint with) - there are no
  /// Bodies to reference at all in that case.
  Future<void> pickReferenceGhostVertex(String bodyId, int vertexIndex) async {
    if (_busy || _sketchId == null) return;
    final pointId = await ensureReferencePoint(bodyId, vertexIndex);
    if (pointId == null) return;
    _applyDimensionHit(SketchSelection(kind: SelectionKind.point, id: pointId));
  }

  /// Implicit referencing (the DIDSA-VR design table's rule, `sketch_session.gd: ensure_reference`): makes the Body vertex ([bodyId], [vertexIndex])
  /// usable in this Sketch and returns the id of the pinned Point that follows it - the backend's `convert-entities/vertex`, which is idempotent (asking
  /// again for the same vertex gives the same Point), so the user never enters Convert mode, fixes it or marks it construction first. Called by every
  /// tool that aims at a ghost vertex ([SketchCanvas._dispatchTap]); no undo entry (a reference is not something the user drew). Null for a bare,
  /// non-Part Sketch (no Bodies to reference) or when the backend refuses (the error lands in [errorMessage]).
  Future<String?> ensureReferencePoint(String bodyId, int vertexIndex) async {
    if (_sketchId == null) return null;
    final partId = _documentPartId;
    final sketchFeatureId = _documentSketchFeatureId;
    if (partId == null || sketchFeatureId == null) return null;

    final cacheKey = '$bodyId:$vertexIndex';
    final existingId = _externalReferencePointIds[cacheKey];
    if (existingId != null && points.containsKey(existingId)) return existingId;

    String? pointId;
    await _runGuarded(() async {
      final point = await _api.convertBodyVertex(partId, sketchFeatureId, bodyId, vertexIndex, reference: true);
      points[point.id] = SketchPointView(id: point.id, x: point.x, y: point.y);
      if (point.isLocked) _lockedPointIds.add(point.id);
      if (point.isReference) _referenceIds.add(point.id);
      _externalReferencePointIds[cacheKey] = point.id;
      pointId = point.id;
    });
    return pointId;
  }

  /// [ensureReferencePoint] for another sketch's Point or curve: [entityId] of the sketch Feature [sourceSketchFeatureId] (2D or 3D, earlier in
  /// the tree) as a pinned CONSTRUCTION reference in this sketch that follows it, through `convert-entities/sketch`; asking again gives the same
  /// copy. No undo entry and no Convert mode. A line's midpoint is not taken. Null, with [errorMessage] saying why, when there is nothing to use:
  /// never an id of the other sketch.
  Future<SketchSelection?> ensureReferenceSketchEntity(String sourceSketchFeatureId, String entityId) async {
    if (_sketchId == null) return null;
    final partId = _documentPartId;
    final sketchFeatureId = _documentSketchFeatureId;
    if (partId == null || sketchFeatureId == null) return null;
    final refusal = entityId.startsWith(kSketchMidpointIdPrefix)
        ? otherSketchMidpointMessage
        : canConvertFromSketch(sourceSketchFeatureId)
            ? null
            : convertSourceAfterSketchMessage;
    if (refusal != null) {
      errorMessage = refusal;
      notifyListeners();
      return null;
    }

    SketchSelection? selection;
    await _runGuarded(() async {
      final ConvertSketchResultDto result;
      try {
        result = await _api.convertSketchEntities(partId, sketchFeatureId, sourceSketchFeatureId,
            entityIds: [entityId], construction: true, reference: true);
      } on ApiException catch (e) {
        throw _convertSourceError(e);
      }
      if (result.items.isEmpty) {
        // The server's own words: a 3D line square to this sketch can still be taken by its ends.
        errorMessage = result.skipped.firstOrNull?.message;
        return;
      }
      selection = await _drawConvertItems(result.items, _ConvertMade());
      await _solveAndTrackDof();
    });
    return selection;
  }

  static const String otherSketchMidpointMessage = 'The middle of a line of another sketch cannot be used. Take the line or one of its ends.';

  /// A server without `convert.sketch_3d` answers 404 `source_sketch_missing` for a 3D sketch that is there to be seen.
  static const String convertSourceUnknownMessage = 'The server could not take from that sketch. For a 3D sketch, update the server.';

  ApiException _convertSourceError(ApiException e) =>
      e.detailType == 'source_sketch_missing' ? ApiException(convertSourceUnknownMessage, statusCode: e.statusCode) : e;

  /// [pickReferenceGhostVertex] for a reference that has been made ([ensureReferenceSketchEntity]): Dimension mode takes it as any tap.
  void pickDimensionReference(SketchSelection selection) => _applyDimensionHit(selection);

  /// [ensureReferencePoint]'s edge-shaped sibling: the pinned CONSTRUCTION line (or arc / circle, for a coplanar circular edge) between the edge's two
  /// pinned reference Points, reused if the Sketch already has one (see [_convertBodyEdgeToLocalState]'s duplicate check). Same no-undo, no-Convert-mode
  /// contract.
  Future<SketchSelection?> ensureReferenceEdge(String bodyId, int edgeIndex) async {
    if (_sketchId == null) return null;
    if (_documentPartId == null || _documentSketchFeatureId == null) return null;

    final cacheKey = '$bodyId:$edgeIndex';
    final cached = _externalReferenceEdgeSelections[cacheKey];
    if (cached != null && _selectionStillExists(cached)) return cached;

    SketchSelection? selection;
    await _runGuarded(() async {
      selection = await _convertBodyEdgeToLocalState(bodyId, edgeIndex, construction: true, undoable: false);
      _externalReferenceEdgeSelections[cacheKey] = selection!;
    });
    return selection;
  }

  /// DIDSA-VR plan, phase 2.2: [ensureReferencePoint]'s face-shaped sibling - a FACE of the part as something to dimension to (the backend's
  /// `convert-entities/face`): a flat face square to the sketch plane becomes a pinned line ([SelectionKind.line]), a round face whose axis is square to it
  /// (a blind hole's wall, whose rim is not in the sketch plane) a live centre ([SelectionKind.point]). Idempotent, flagged as a reference helper, no undo
  /// entry. Null when the Sketch is not on a Part or the backend refuses (a face that is neither shape: the reason lands in [errorMessage]).
  Future<SketchSelection?> ensureReferenceFace(String bodyId, int faceIndex) async {
    final partId = _documentPartId;
    final sketchFeatureId = _documentSketchFeatureId;
    final sketchId = _sketchId;
    if (sketchId == null || partId == null || sketchFeatureId == null) return null;
    SketchSelection? selection;
    await _runGuarded(() async {
      final result = await _api.convertBodyFace(partId, sketchFeatureId, bodyId, faceIndex, reference: true);
      for (final p in [result.startPoint, result.endPoint, result.centerPoint]) {
        if (p == null) continue;
        points.putIfAbsent(p.id, () => SketchPointView(id: p.id, x: p.x, y: p.y));
        if (p.isLocked) _lockedPointIds.add(p.id);
        if (p.isReference) _referenceIds.add(p.id);
      }
      final line = result.line;
      if (result.kind == 'centre' && result.centerPoint != null) {
        selection = SketchSelection(kind: SelectionKind.point, id: result.centerPoint!.id);
      } else if (line != null) {
        lines.putIfAbsent(
          line.id,
          () => SketchLineView(id: line.id, startPointId: line.startPointId, endPointId: line.endPointId, construction: line.construction),
        );
        if (line.isReference) _referenceIds.add(line.id);
        selection = SketchSelection(kind: SelectionKind.line, id: line.id);
      }
      await _solveAndTrackDof();
    });
    return selection;
  }

  bool _selectionStillExists(SketchSelection selection) => switch (selection.kind) {
        SelectionKind.line => lines.containsKey(selection.id),
        SelectionKind.arc => arcs.containsKey(selection.id),
        SelectionKind.circle => circles.containsKey(selection.id),
        _ => false,
      };

  // Sketcher-roadmap Phase 4.3 v2: "bodyId:edgeIndex" -> the real Line id
  // [pickReferenceGhostEdge] already materialized for it - same reuse-on-
  // re-pick reasoning as [_externalReferencePointIds].
  final Map<String, SketchSelection> _externalReferenceEdgeSelections = {};

  /// Sketcher-roadmap Phase 4.3 v2: dimension-mode's own body-edge pick -
  /// [pickReferenceGhostVertex]'s sibling, called by [SketchCanvas] when a
  /// tap lands on the dashed ghost outline itself rather than one of its
  /// vertex markers. Materializes the whole edge as a real, pinned Line
  /// (via two external-reference Points - see the backend's
  /// `create_external_edge_reference` doc comment) on first pick, reusing
  /// the same Line on every later re-pick via
  /// [_externalReferenceEdgeSelections], then hands it straight to
  /// [_applyDimensionHit] as an ordinary [SelectionKind.line] hit - once
  /// materialized, a picked ghost edge is indistinguishable from any other
  /// Line, so every existing ghost-building/confirm/undo path (length,
  /// parallel/perpendicular, LineDistance, ...) already works against it
  /// unmodified. Same no-op guard as [pickReferenceGhostVertex] for a bare,
  /// non-Part Sketch.
  Future<void> pickReferenceGhostEdge(String bodyId, int edgeIndex) async {
    if (_busy || _sketchId == null) return;
    final selection = await ensureReferenceEdge(bodyId, edgeIndex);
    if (selection == null) return;
    _applyDimensionHit(selection);
  }

  // --- Reference health (reference-identity overhaul, docs/reference-identity-design.md) --------------------------------------------------

  /// Point id -> the backend's verdict on that external reference, for every reference that is NOT healthy (lost, or potentially moved). Refreshed by
  /// [refreshReferenceStatuses] when the Sketch opens and after anything that can change it (making / re-attaching / confirming a reference).
  Map<String, ExternalReferenceStatusDto> _referenceStatuses = const {};

  /// Points whose Body vertex can no longer be found (consumed by an upstream feature, or matched ambiguously) - never silently rebound; see
  /// [beginReattach].
  Set<String> get lostReferencePointIds => {for (final s in _referenceStatuses.values) if (s.isLost) s.pointId};

  /// Points that were re-bound on weaker evidence ("potentially moved") - the Sketch still solves, but the user should look: [confirmReference] keeps
  /// it, [beginReattach] picks a different vertex.
  Set<String> get movedReferencePointIds => {for (final s in _referenceStatuses.values) if (s.isPotentiallyMoved) s.pointId};

  bool get hasFlaggedReferences => _referenceStatuses.isNotEmpty;

  ExternalReferenceStatusDto? referenceStatusOf(String pointId) => _referenceStatuses[pointId];

  /// The flagged reference Points the current selection touches (a selected Point, or either end of a selected Line / Arc), lost ones first - what the
  /// ribbon's Re-attach / Keep chips act on.
  List<String> get flaggedReferencePointsInSelection {
    final ids = <String>{};
    for (final selection in _selectionSet) {
      ids.addAll(_pointIdsForSelection(selection).where(_referenceStatuses.containsKey));
    }
    final lost = ids.where((id) => _referenceStatuses[id]!.isLost);
    final moved = ids.where((id) => !_referenceStatuses[id]!.isLost);
    return [...lost, ...moved];
  }

  /// A one-line, human description of why [pointId]'s reference is flagged, from the backend's machine-readable reason.
  String describeReferenceProblem(String pointId) {
    final status = _referenceStatuses[pointId];
    if (status == null) return '';
    final reason = status.reason;
    if (status.isPotentiallyMoved) {
      return switch (reason) {
        'nearest_of_identical_vertices' => 'Re-attached to the nearest of several identical corners - check it is the right one.',
        'unique_fingerprint_far' => 'Re-attached to the only matching corner, but it is far from where it was - check it.',
        'fingerprint_changed_in_place' => 'The corner it was attached to was reshaped - check it.',
        _ => 'This reference may have moved - check it.',
      };
    }
    if (reason.startsWith('consumed_by_')) return 'The corner it was attached to was removed by an earlier feature.';
    return switch (reason) {
      'ambiguous' => 'Several identical corners now match - pick the right one.',
      'body_missing' => 'The body it was attached to is gone.',
      'sketch_plane_unresolved' => "This sketch's plane could not be resolved.",
      'not_coplanar' => 'The circular edge it was attached to no longer lies in this sketch\'s plane.',
      _ => 'The corner it was attached to can no longer be found.',
    };
  }

  /// The Body vertex indices an ambiguous lost reference could be (highlighted while re-attaching), as `(bodyId, vertexIndex)`.
  Set<(String, int)> get reattachCandidates {
    final status = _reattachPointId == null ? null : _referenceStatuses[_reattachPointId];
    if (status == null) return const {};
    return {for (final index in status.candidates) (status.bodyId, index)};
  }

  String? _reattachPointId;

  /// The reference Point the user is currently picking a replacement corner for, or null.
  String? get reattachPointId => _reattachPointId;
  bool get isReattaching => _reattachPointId != null;

  /// Re-reads every external reference's health from the backend (no-op for a bare, non-Part Sketch). A failure keeps the previous answer: a flag
  /// that cannot be refreshed should not vanish.
  Future<void> refreshReferenceStatuses() async {
    final partId = _documentPartId;
    final sketchFeatureId = _documentSketchFeatureId;
    if (partId == null || sketchFeatureId == null) return;
    try {
      final statuses = await _api.listExternalReferences(partId, sketchFeatureId);
      _referenceStatuses = {
        for (final status in statuses)
          if (status.isLost || status.isPotentiallyMoved) status.pointId: status,
      };
      if (_reattachPointId != null && !_referenceStatuses.containsKey(_reattachPointId)) _reattachPointId = null;
      notifyListeners();
    } on ApiException {
      // Keep what we had.
    }
  }

  /// Starts "pick the replacement corner" for [pointId] (a flagged reference): the next tap on a ghost vertex re-attaches it ([reattachTo]).
  void beginReattach(String pointId) {
    if (!_referenceStatuses.containsKey(pointId)) return;
    _reattachPointId = pointId;
    notifyListeners();
  }

  void cancelReattach() {
    if (_reattachPointId == null) return;
    _reattachPointId = null;
    notifyListeners();
  }

  /// Whether the replacement being picked is a circular EDGE (the flagged reference is a circle's centre) rather than a vertex - tells the canvas / Orbit View
  /// which Body geometry a tap may pick while re-attaching.
  bool get reattachWantsEdge => _reattachPointId != null && (_referenceStatuses[_reattachPointId]?.isCircleCentre ?? false);

  /// Completes [beginReattach]: points the picked Point at the Body vertex ([bodyId], [vertexIndex]) - or, when the flagged reference is a circle's centre
  /// ([reattachWantsEdge]), at the centre of the circular Body edge with that index. The Point keeps its id, so every line, dimension
  /// and constraint built on it stays; only what it follows changes. Not undoable (the previous vertex is gone or untrusted).
  Future<void> reattachTo(String bodyId, int vertexIndex) async {
    final pointId = _reattachPointId;
    final partId = _documentPartId;
    final sketchFeatureId = _documentSketchFeatureId;
    if (pointId == null || partId == null || sketchFeatureId == null || _busy || _sketchId == null) return;
    var done = false;
    await _runGuarded(() async {
      final point = _referenceStatuses[pointId]?.isCircleCentre ?? false
          ? await _api.reattachExternalReference(partId, sketchFeatureId, pointId, bodyId, edgeIndex: vertexIndex)
          : await _api.reattachExternalReference(partId, sketchFeatureId, pointId, bodyId, vertexIndex: vertexIndex);
      points[point.id] = SketchPointView(id: point.id, x: point.x, y: point.y);
      _lockedPointIds.add(point.id);
      _externalReferencePointIds.removeWhere((_, id) => id == pointId);
      if (!(_referenceStatuses[pointId]?.isCircleCentre ?? false)) _externalReferencePointIds['$bodyId:$vertexIndex'] = pointId;
      _externalReferenceEdgeSelections.clear(); // an edge's cached line may now join different corners
      await _solveAndTrackDof();
      done = true;
    });
    if (done) _reattachPointId = null;
    await refreshReferenceStatuses();
  }

  /// "Yes, that is the right corner" for a potentially-moved reference: the backend re-captures its signature so it stops being flagged.
  Future<void> confirmReference(String pointId) async {
    final partId = _documentPartId;
    final sketchFeatureId = _documentSketchFeatureId;
    if (partId == null || sketchFeatureId == null || _busy || _sketchId == null) return;
    await _runGuarded(() async {
      await _api.confirmExternalReference(partId, sketchFeatureId, pointId);
    });
    await refreshReferenceStatuses();
  }

  /// Convert Entities' own staged-pick set - a tap now only stages a Body
  /// vertex/edge (see [stageConvertVertex]/[stageConvertEdge]/
  /// [stageConvertFaceEdges]) rather than converting it immediately; the
  /// ribbon Tick ([confirmConvertSelection]) is what actually materializes
  /// everything staged. Storage is a plain `(bodyId, index)` pair, not a
  /// [SketchSelection] - unlike every other staged-pick set in this
  /// controller (e.g. [_toggleOffsetChainPick]'s), these aren't real Sketch
  /// entities yet, so they have no entity id of their own to store.
  final List<(String, int)> _pendingConvertVertices = [];
  final List<(String, int)> _pendingConvertEdges = [];
  List<(String, int)> get pendingConvertVertices => List.unmodifiable(_pendingConvertVertices);
  List<(String, int)> get pendingConvertEdges => List.unmodifiable(_pendingConvertEdges);

  /// Bug report 2026-11-18 part C3: the Feature ids of whole sketches staged from the feature tree ([stageConvertSketch]) and the
  /// `(source sketch Feature id, entity id)` picks staged from another sketch's drawn geometry ([stageConvertSketchEntity]). Like the body
  /// picks they are only staged until the Tick ([confirmConvertSelection]).
  final List<String> _pendingConvertSketches = [];
  final List<(String, String)> _pendingConvertSketchEntities = [];
  List<String> get pendingConvertSketches => List.unmodifiable(_pendingConvertSketches);
  List<(String, String)> get pendingConvertSketchEntities => List.unmodifiable(_pendingConvertSketchEntities);

  /// How many picks are staged, of every kind.
  int get pendingConvertCount =>
      _pendingConvertVertices.length + _pendingConvertEdges.length + _pendingConvertSketches.length + _pendingConvertSketchEntities.length;
  bool get hasPendingConvertSelection => pendingConvertCount > 0;

  /// The Feature ids of the sketches that come EARLIER than this one in the feature tree: the only ones the backend lets Convert Entities
  /// take from (a later one is a 422, `source_after_sketch`, since a rebuild could loop). Set by [SketchScreen] from the Part's feature list;
  /// null means it is not known (a sketch opened without a Part around it): nothing is refused here and the backend decides.
  Set<String>? convertSourceSketchFeatureIds;

  /// Why [stageConvertSketch] / [stageConvertSketchEntity] refuse a sketch that is not earlier in the tree (shown as [errorMessage]).
  static const String convertSourceAfterSketchMessage = 'Only a sketch earlier in the feature tree can be converted into this one.';

  /// Whether [featureId] (a sketch Feature id) may be a Convert Entities source for this sketch.
  bool canConvertFromSketch(String featureId) {
    if (featureId.isEmpty || featureId == _documentSketchFeatureId) return false;
    final allowed = convertSourceSketchFeatureIds;
    return allowed == null || allowed.contains(featureId);
  }

  /// [SketchCanvas]/[SketchScreen]'s own tap handler for a Body vertex hit
  /// in [SketchMode.convert] - stages it (a second tap on the same vertex
  /// un-stages it, same "changed my mind" affordance [_toggleOffsetChainPick]
  /// already uses) rather than converting it right away; see
  /// [confirmConvertSelection] for the actual conversion.
  void stageConvertVertex(String bodyId, int vertexIndex) {
    final index = _pendingConvertVertices.indexWhere((e) => e.$1 == bodyId && e.$2 == vertexIndex);
    if (index != -1) {
      _pendingConvertVertices.removeAt(index);
    } else {
      _pendingConvertVertices.add((bodyId, vertexIndex));
    }
    notifyListeners();
  }

  /// [stageConvertVertex]'s edge-shaped sibling.
  void stageConvertEdge(String bodyId, int edgeIndex) {
    final index = _pendingConvertEdges.indexWhere((e) => e.$1 == bodyId && e.$2 == edgeIndex);
    if (index != -1) {
      _pendingConvertEdges.removeAt(index);
    } else {
      _pendingConvertEdges.add((bodyId, edgeIndex));
    }
    notifyListeners();
  }

  /// A Face tap's own "bring in every boundary edge" shortcut - stages
  /// whichever of [edgeIndices] aren't already staged (never un-stages, since
  /// a Face tap is additive by nature, not a single toggleable pick the way
  /// a lone vertex/edge tap is).
  void stageConvertFaceEdges(String bodyId, List<int> edgeIndices) {
    var changed = false;
    for (final edgeIndex in edgeIndices) {
      if (!_pendingConvertEdges.any((e) => e.$1 == bodyId && e.$2 == edgeIndex)) {
        _pendingConvertEdges.add((bodyId, edgeIndex));
        changed = true;
      }
    }
    if (changed) notifyListeners();
  }

  /// Bug report 2026-11-18 part C3: a sketch row picked in the sketcher's feature tree - stages that WHOLE sketch (a second pick un-stages it, like
  /// the body picks). Refused (false, with [errorMessage]) for a sketch that is not earlier in the tree. Entity picks already staged from that
  /// sketch are dropped: the whole sketch covers them.
  bool stageConvertSketch(String sketchFeatureId) {
    if (!canConvertFromSketch(sketchFeatureId)) {
      errorMessage = convertSourceAfterSketchMessage;
      notifyListeners();
      return false;
    }
    errorMessage = null;
    if (!_pendingConvertSketches.remove(sketchFeatureId)) {
      _pendingConvertSketches.add(sketchFeatureId);
      _pendingConvertSketchEntities.removeWhere((e) => e.$1 == sketchFeatureId);
    }
    notifyListeners();
    return true;
  }

  /// Bug report 2026-11-18 part C3: one entity (or loose Point) of ANOTHER sketch picked in the viewport - [entityId] is the id the backend knows it
  /// by, a pattern / mirror instance's copy by its expanded id (`<instance>#<n>#<entity>`), which the drawn geometry carries. A second pick
  /// un-stages it. Refused (false, with [errorMessage]) for a sketch that is not earlier in the tree; ignored while the whole sketch is staged.
  bool stageConvertSketchEntity(String sketchFeatureId, String entityId) {
    if (!canConvertFromSketch(sketchFeatureId)) {
      errorMessage = convertSourceAfterSketchMessage;
      notifyListeners();
      return false;
    }
    errorMessage = null;
    if (_pendingConvertSketches.contains(sketchFeatureId)) return true;
    final index = _pendingConvertSketchEntities.indexWhere((e) => e.$1 == sketchFeatureId && e.$2 == entityId);
    if (index != -1) {
      _pendingConvertSketchEntities.removeAt(index);
    } else {
      _pendingConvertSketchEntities.add((sketchFeatureId, entityId));
    }
    notifyListeners();
    return true;
  }

  /// Discards every staged-but-unconverted pick without touching the
  /// backend - Convert mode's own Exit affordance (`sketch_convert_bar.dart`).
  void discardPendingConvertSelection() {
    if (!hasPendingConvertSelection) return;
    _pendingConvertVertices.clear();
    _pendingConvertEdges.clear();
    _pendingConvertSketches.clear();
    _pendingConvertSketchEntities.clear();
    notifyListeners();
  }

  /// Convert Entities' ribbon Tick: actually materializes every currently
  /// staged pick as real Sketch geometry - Body vertices and edges via
  /// [pickConvertEntityVertex]/[pickConvertEntityEdge], then each source sketch via [pickConvertSketchEntities]
  /// (bug report 2026-11-18 part C3) - then clears the staged set and stays in Convert mode for further picks. Sequential (same as
  /// [_convertFaceEdges]'s own reasoning), not `Future.wait` - two staged picks sharing a Body vertex only reuse the same Point correctly
  /// (`Sketch.add_or_reuse_external_vertex_reference`) if the first has already completed before the second's request goes out.
  ///
  /// ONE undo step for the whole Tick, however many entities it made: it deletes every entity the call made (newest first), then the Points that
  /// were new. What the backend skipped (Text, ...) is reported in [errorMessage] when nothing failed.
  Future<void> confirmConvertSelection() async {
    final vertices = List<(String, int)>.of(_pendingConvertVertices);
    final edges = List<(String, int)>.of(_pendingConvertEdges);
    final sketches = List<String>.of(_pendingConvertSketches);
    final sketchEntities = List<(String, String)>.of(_pendingConvertSketchEntities);
    _pendingConvertVertices.clear();
    _pendingConvertEdges.clear();
    _pendingConvertSketches.clear();
    _pendingConvertSketchEntities.clear();
    notifyListeners();
    final made = _ConvertMade();
    final skipped = <ConvertSketchSkippedDto>[];
    _convertBatch = made;
    _convertSkipped = skipped;
    try {
      for (final (bodyId, vertexIndex) in vertices) {
        await pickConvertEntityVertex(bodyId, vertexIndex);
      }
      for (final (bodyId, edgeIndex) in edges) {
        await pickConvertEntityEdge(bodyId, edgeIndex);
      }
      // Whole sketches, then the picked entities of each other source sketch, one call per source.
      final bySource = <String, List<String>?>{for (final id in sketches) id: null};
      for (final (sourceId, entityId) in sketchEntities) {
        (bySource[sourceId] ??= <String>[]).add(entityId);
      }
      for (final entry in bySource.entries) {
        await pickConvertSketchEntities(entry.key, entityIds: entry.value);
      }
    } finally {
      _convertBatch = null;
      _convertSkipped = null;
      if (!made.isEmpty) _pushUndo(() => _undoConvertMade(made));
      if (skipped.isNotEmpty && errorMessage == null) {
        errorMessage = convertSkippedMessage(skipped);
        notifyListeners();
      }
    }
  }

  /// One Tick's collector: while [confirmConvertSelection] runs, every convert call adds what it made here instead of pushing its own undo step.
  _ConvertMade? _convertBatch;
  List<ConvertSketchSkippedDto>? _convertSkipped;

  /// Records what a convert call made: into the Tick's batch, else as its own single undo step.
  void _recordConvertUndo(_ConvertMade made) {
    if (made.isEmpty) return;
    final batch = _convertBatch;
    if (batch != null) {
      batch.absorb(made);
    } else {
      _pushUndo(() => _undoConvertMade(made));
    }
  }

  /// The short message for the source entities `convert-entities/sketch` skipped: Text says so, an id that is gone and a shape with no size are
  /// counted.
  static String convertSkippedMessage(List<ConvertSketchSkippedDto> skipped) {
    final text = skipped.where((s) => s.reason == 'text').length;
    final gone = skipped.where((s) => s.reason == 'not_found').length;
    final flat = skipped.where((s) => s.reason == 'degenerate').length;
    // A 3D sketch's line square to this sketch: it can still be taken as a point.
    final square = skipped.where((s) => s.reason == 'square_line').length;
    final parts = [
      if (text > 0) text == 1 ? 'Text is not converted (its outlines are a font\'s, not sketch geometry)' : '$text Text items are not converted (their outlines are a font\'s, not sketch geometry)',
      if (gone > 0) gone == 1 ? '1 item is no longer in the source sketch' : '$gone items are no longer in the source sketch',
      if (flat > 0) flat == 1 ? '1 item has no length or radius' : '$flat items have no length or radius',
      if (square > 0)
        square == 1
            ? '1 line is square to this sketch (take one of its ends as a point; an outline it was part of stays open there)'
            : '$square lines are square to this sketch (take their ends as points; an outline they were part of stays open there)',
      if (skipped.length > text + gone + flat + square) '${skipped.length - text - gone - flat - square} more skipped',
    ];
    return 'Not converted: ${parts.join('; ')}.';
  }

  /// Undoes one [_ConvertMade]: deletes every entity the call made (newest first), then the Points that were new, skipping any the backend
  /// pruned along with their entity (or that are already gone).
  Future<void> _undoConvertMade(_ConvertMade made) async {
    final sketchId = _sketchId;
    if (sketchId == null) return;
    final pruned = <String>{};
    for (final (kind, id) in made.entities.reversed) {
      try {
        final removed = switch (kind) {
          _ConvertKind.line => await _api.deleteLine(sketchId, id),
          _ConvertKind.arc => await _api.deleteArc(sketchId, id),
          _ConvertKind.circle => await _api.deleteCircle(sketchId, id),
          _ConvertKind.ellipse => await _api.deleteEllipse(sketchId, id),
          _ConvertKind.ellipseArc => await _api.deleteEllipseArc(sketchId, id),
          _ConvertKind.spline => await _api.deleteSpline(sketchId, id),
        };
        pruned.addAll(removed);
      } on ApiException {
        // Already gone (deleted by hand since): nothing to undo for it.
      }
      switch (kind) {
        case _ConvertKind.line:
          lines.remove(id);
        case _ConvertKind.arc:
          arcs.remove(id);
        case _ConvertKind.circle:
          circles.remove(id);
        case _ConvertKind.ellipse:
          final e = ellipses.remove(id);
          if (e != null) {
            lines.remove(e.majorAxisLineId);
            lines.remove(e.minorAxisLineId);
          }
        case _ConvertKind.ellipseArc:
          final e = ellipseArcs.remove(id);
          if (e != null) {
            lines.remove(e.majorAxisLineId);
            lines.remove(e.minorAxisLineId);
          }
        case _ConvertKind.spline:
          splines.remove(id);
      }
      _structuralConstraintIds.remove(id);
      _referenceIds.remove(id);
    }
    for (final id in pruned) {
      points.remove(id);
    }
    for (final id in made.newPointIds) {
      if (pruned.contains(id) || !points.containsKey(id)) continue;
      try {
        await _api.deletePoint(sketchId, id);
      } on ApiException {
        // Something still stands on it (a shape the user drew from it since), or it is gone: leave it.
        continue;
      }
      points.remove(id);
    }
  }

  /// Sketcher-roadmap Phase 9 v2 (Convert Entities): [confirmConvertSelection]'s
  /// own per-vertex commit - materializes the vertex as a real, *associative*
  /// Point via the backend's `convert_body_vertex` endpoint - same
  /// live-linked/pinned mechanism [pickReferenceGhostVertex] already uses
  /// (`external_references`, re-resolved on every solve, surfaced as the
  /// feature tree's "lost reference" indicator if the Body changes
  /// underneath it), but non-construction: real geometry meant to
  /// participate in a profile/Extrude, not a dimensioning-only reference.
  /// On-device feedback ("converted edges... are not constrained to
  /// parent edge" / follow-up: "all the converted lines are completely
  /// mobile... locked at that projection point"): like any external-
  /// reference Point, this one is pinned server-side and now reports
  /// `PointResponse.is_locked=True` too, refreshed into [_lockedPointIds]
  /// below so [dragTargetPointIdAt] excludes it from drag targeting -
  /// dragging one no longer even visually "works".
  ///
  /// One undo entry per commit, mirroring every other single-commit draw
  /// action - a no-op (not pushed) if the backend reused an existing,
  /// already-tracking-this-exact-vertex Point (`Sketch.
  /// add_or_reuse_external_vertex_reference`, identity-matched, not
  /// position-matched) rather than creating a new one, so undo never
  /// deletes something that predates this tap. Same no-op guard as
  /// [pickReferenceGhostVertex] for a bare, non-Part Sketch.
  Future<void> pickConvertEntityVertex(String bodyId, int vertexIndex) async {
    if (_busy || _sketchId == null) return;
    final partId = _documentPartId;
    final sketchFeatureId = _documentSketchFeatureId;
    if (partId == null || sketchFeatureId == null) return;

    await _runGuarded(() async {
      final point = await _api.convertBodyVertex(partId, sketchFeatureId, bodyId, vertexIndex);
      if (points.containsKey(point.id)) return;
      points[point.id] = SketchPointView(id: point.id, x: point.x, y: point.y);
      _recordConvertUndo(_ConvertMade()..newPointIds.add(point.id));
      await _solveAndTrackDof();
    });
  }

  /// [pickConvertEntityVertex]'s edge-shaped sibling - materializes a Body
  /// edge as a real, non-construction Line with associative endpoint
  /// Points via the backend's `convert_body_edge` endpoint (scope note
  /// unchanged from v1: a curved edge converts as its own straight chord,
  /// not its true curve - see that endpoint's own doc comment). One undo
  /// entry per tap that undoes everything this call actually created (the
  /// Line, and only whichever of its two endpoint Points weren't already
  /// reused from something already in the Sketch - see `Sketch.
  /// add_or_reuse_external_vertex_reference`), lines-before-points so a
  /// Point never gets asked to delete out from under a Line still
  /// referencing it, same ordering [deleteSelected]'s own undo already
  /// uses.
  Future<void> pickConvertEntityEdge(String bodyId, int edgeIndex) async {
    if (_busy || _sketchId == null) return;
    if (_documentPartId == null || _documentSketchFeatureId == null) return;
    await _runGuarded(() async {
      await _convertBodyEdgeToLocalState(bodyId, edgeIndex);
    });
  }

  /// The actual "materialize a Body edge into local state, push its own
  /// undo entry" core of [pickConvertEntityEdge] - factored out (P52, on-
  /// device feedback) so [pickBodyEdgeForOffset] can reuse the exact same
  /// convert step before immediately offering the result up for
  /// offsetting, rather than duplicating this logic. Must be called from
  /// inside an already-open [_runGuarded] block, after already confirming
  /// [_documentPartId]/[_documentSketchFeatureId] are non-null (does no
  /// guarding of its own - every caller already checks this first, same
  /// no-op-for-a-bare-non-Part-Sketch contract every other Convert
  /// Entities/Offset method here uses). Returns the converted Line's real
  /// id - always a real id, whether freshly created or an already-existing
  /// re-pick (see `Sketch.add_or_reuse_external_vertex_reference`).
  /// On-device feedback ("when I offset a curved edge it creates a
  /// straight line"): now returns a [SketchSelection] (kind-aware)
  /// instead of a bare Line id - `convert_body_edge` can hand back a Line
  /// (the original chord fallback), a real Arc (a coplanar circular Body
  /// edge - see the backend's own doc comment), or a real Circle (a
  /// coplanar *full* circular Body edge, e.g. a cylinder's rim - on-device
  /// feedback: "offsetting the circular edge of a cylinder fails with a
  /// degenerate_edge error"), never more than one of the three, so callers
  /// that used to assume "always a Line" (like [pickBodyEdgeForOffset])
  /// now dispatch on [SketchSelection.kind].
  ///
  /// On-device feedback ("when offsetting an edge, a line or curve is
  /// created on the edge - these lines should be construction"):
  /// [construction] defaults to `false` (Convert Entities' own real,
  /// extrude-participating copy, unchanged) - [pickBodyEdgeForOffset]
  /// passes `true` instead, since that seed only ever measures the offset
  /// distance from, and was never meant to be its own profile boundary.
  Future<SketchSelection> _convertBodyEdgeToLocalState(
    String bodyId,
    int edgeIndex, {
    bool construction = false,
    bool undoable = true,
  }) async {
    final partId = _documentPartId!;
    final sketchFeatureId = _documentSketchFeatureId!;
    // An implicit reference ([ensureReferenceEdge]) asks the backend to flag what it makes as a reference helper (drawn quietly, not selectable).
    final result = await _api.convertBodyEdge(partId, sketchFeatureId, bodyId, edgeIndex, construction: construction, reference: !undoable);
    // Implicit references (see [ensureReferenceEdge]): an edge is two pinned points plus ONE construction line, reused if present. The backend's
    // convert-entities/edge reuses the endpoint Points but always makes a new Line, so a second pick of the same edge (e.g. after reopening the sketch,
    // when the per-session cache is empty) hands back a duplicate: keep the line already joining those two Points and drop the new one.
    final line = result.line;
    if (!undoable && line != null && result.more.isEmpty && !lines.containsKey(line.id)) {
      for (final existing in lines.values) {
        final sameEnds = (existing.startPointId == line.startPointId && existing.endPointId == line.endPointId) ||
            (existing.startPointId == line.endPointId && existing.endPointId == line.startPointId);
        if (sameEnds) {
          for (final p in [result.startPoint, result.endPoint]) {
            if (p.isReference) _referenceIds.add(p.id);
            points.putIfAbsent(p.id, () => SketchPointView(id: p.id, x: p.x, y: p.y));
          }
          await _api.deleteLine(_sketchId!, line.id);
          return SketchSelection(kind: SelectionKind.line, id: existing.id);
        }
      }
    }
    final made = _ConvertMade();
    final selection = await _drawConvertItems([result], made);
    // An implicit reference ([ensureReferenceEdge]) is not something the user drew, so it leaves no undo entry.
    if (undoable) _recordConvertUndo(made);
    // Every Point of a converted edge is an external reference (or pinned with them); solving now (rather than waiting for some later, unrelated
    // mutation to do it) gets them into [_lockedPointIds] immediately, so they can't be dragged even before anything else touches this Sketch.
    await _solveAndTrackDof();
    return selection;
  }

  /// Bug report 2026-11-18 part C3: converts the entities of ANOTHER sketch (the Feature [sourceSketchFeatureId], earlier in the tree) into this one
  /// through `convert-entities/sketch`: [entityIds] picks some (entity or loose Point ids of the source, a pattern / mirror copy by its expanded
  /// id), null takes the whole sketch. Every answer is drawn into the local picture ([_drawConvertItems]); what the backend skipped (Text, ...) is
  /// reported in [errorMessage]. One undo step deletes everything this call made (inside [confirmConvertSelection], everything the Tick made).
  /// A no-op for a bare, non-Part sketch or a source that is not earlier in the tree.
  Future<void> pickConvertSketchEntities(String sourceSketchFeatureId, {List<String>? entityIds}) async {
    if (_busy || _sketchId == null) return;
    final partId = _documentPartId;
    final sketchFeatureId = _documentSketchFeatureId;
    if (partId == null || sketchFeatureId == null) return;
    if (!canConvertFromSketch(sourceSketchFeatureId)) {
      errorMessage = convertSourceAfterSketchMessage;
      notifyListeners();
      return;
    }
    await _runGuarded(() async {
      final ConvertSketchResultDto result;
      try {
        result = await _api.convertSketchEntities(partId, sketchFeatureId, sourceSketchFeatureId, entityIds: entityIds);
      } on ApiException catch (e) {
        throw _convertSourceError(e);
      }
      // Nothing comes back when all that was picked is left out (a 3D line square to this sketch).
      final made = _ConvertMade();
      if (result.items.isNotEmpty) await _drawConvertItems(result.items, made);
      _recordConvertUndo(made);
      final batchSkipped = _convertSkipped;
      if (batchSkipped != null) {
        batchSkipped.addAll(result.skipped);
      } else if (result.skipped.isNotEmpty) {
        errorMessage = convertSkippedMessage(result.skipped);
      }
      await _solveAndTrackDof();
    });
  }

  /// Draws what a convert answer made into the local picture - EVERY shape (line, arc, circle, ellipse, elliptical arc, spline, a lone point) and
  /// each item's `more` - and records it in [made] (entities in order, and the Points that were new). Reference-flagged items are marked as
  /// [_referenceIds] always has. Points and axis Lines the answer does not carry (an ellipse's axes, a spline's points, a circle's cardinals) are
  /// read from the backend in one call each. Items already in the local picture (a re-pick) are left alone and not recorded. Returns the selection
  /// for the first item's entity. Must run inside an open [_runGuarded] block, after [_documentPartId] / [_documentSketchFeatureId] are known.
  Future<SketchSelection> _drawConvertItems(List<ConvertEdgeResultDto> answer, _ConvertMade made) async {
    final items = <ConvertEdgeResultDto>[];
    void flatten(ConvertEdgeResultDto item) {
      items.add(item);
      item.more.forEach(flatten);
    }
    answer.forEach(flatten);

    final sketchId = _sketchId!;
    final wantedPointIds = <String>{};
    final wantedLineIds = <String>{};
    void addPoint(PointDto p) {
      if (p.isReference) _referenceIds.add(p.id);
      if (points.containsKey(p.id)) return;
      points[p.id] = SketchPointView(id: p.id, x: p.x, y: p.y);
      made.newPointIds.add(p.id);
    }

    SketchSelection? first;
    for (final item in items) {
      for (final p in [item.startPoint, item.endPoint, if (item.centerPoint case final c?) c, if (item.point case final p?) p]) {
        addPoint(p);
      }
      SketchSelection? selection;
      final line = item.line;
      final arc = item.arc;
      final circle = item.circle;
      final ellipse = item.ellipse;
      final ellipseArc = item.ellipseArc;
      final spline = item.spline;
      if (line != null) {
        selection = SketchSelection(kind: SelectionKind.line, id: line.id);
        if (line.isReference) _referenceIds.add(line.id);
        if (!lines.containsKey(line.id)) {
          lines[line.id] = SketchLineView(id: line.id, startPointId: line.startPointId, endPointId: line.endPointId, construction: line.construction);
          made.entities.add((_ConvertKind.line, line.id));
        }
      } else if (arc != null) {
        selection = SketchSelection(kind: SelectionKind.arc, id: arc.id);
        if (arc.isReference) _referenceIds.add(arc.id);
        if (!arcs.containsKey(arc.id)) {
          _noteStructural(arc.id, arc.structuralConstraintIds);
          arcs[arc.id] = SketchArcView(
            id: arc.id,
            centerPointId: arc.centerPointId,
            startPointId: arc.startPointId,
            endPointId: arc.endPointId,
            construction: arc.construction,
          );
          made.entities.add((_ConvertKind.arc, arc.id));
          wantedPointIds.addAll([arc.centerPointId, arc.startPointId, arc.endPointId]);
        }
      } else if (circle != null) {
        selection = SketchSelection(kind: SelectionKind.circle, id: circle.id);
        if (circle.isReference) _referenceIds.add(circle.id);
        if (!circles.containsKey(circle.id)) {
          _noteStructural(circle.id, circle.structuralConstraintIds);
          circles[circle.id] = SketchCircleView(
            id: circle.id,
            centerPointId: circle.centerPointId,
            radiusPointId: circle.radiusPointId,
            construction: circle.construction,
            cardinalPointIds: circle.cardinalPointIds,
          );
          made.entities.add((_ConvertKind.circle, circle.id));
          wantedPointIds.addAll([circle.centerPointId, circle.radiusPointId, ...circle.cardinalPointIds]);
        }
      } else if (ellipse != null) {
        selection = SketchSelection(kind: SelectionKind.ellipse, id: ellipse.id);
        if (ellipse.isReference) _referenceIds.add(ellipse.id);
        if (!ellipses.containsKey(ellipse.id)) {
          _noteStructural(ellipse.id, ellipse.structuralConstraintIds);
          ellipses[ellipse.id] = SketchEllipseView(
            id: ellipse.id,
            centerPointId: ellipse.centerPointId,
            majorPointId: ellipse.majorPointId,
            majorPointNegId: ellipse.majorPointNegId,
            minorPointId: ellipse.minorPointId,
            minorPointNegId: ellipse.minorPointNegId,
            majorAxisLineId: ellipse.majorAxisLineId,
            minorAxisLineId: ellipse.minorAxisLineId,
            minorRadius: ellipse.minorRadius,
            construction: ellipse.construction,
          );
          made.entities.add((_ConvertKind.ellipse, ellipse.id));
          wantedPointIds.addAll([ellipse.centerPointId, ellipse.majorPointId, ellipse.majorPointNegId, ellipse.minorPointId, ellipse.minorPointNegId]);
          wantedLineIds.addAll([ellipse.majorAxisLineId, ellipse.minorAxisLineId]);
        }
      } else if (ellipseArc != null) {
        selection = SketchSelection(kind: SelectionKind.ellipseArc, id: ellipseArc.id);
        if (ellipseArc.isReference) _referenceIds.add(ellipseArc.id);
        if (!ellipseArcs.containsKey(ellipseArc.id)) {
          _noteStructural(ellipseArc.id, ellipseArc.structuralConstraintIds);
          ellipseArcs[ellipseArc.id] = SketchEllipseArcView(
            id: ellipseArc.id,
            centerPointId: ellipseArc.centerPointId,
            majorPointId: ellipseArc.majorPointId,
            minorPointId: ellipseArc.minorPointId,
            startPointId: ellipseArc.startPointId,
            endPointId: ellipseArc.endPointId,
            majorAxisLineId: ellipseArc.majorAxisLineId,
            minorAxisLineId: ellipseArc.minorAxisLineId,
            minorRadius: ellipseArc.minorRadius,
            construction: ellipseArc.construction,
          );
          made.entities.add((_ConvertKind.ellipseArc, ellipseArc.id));
          wantedPointIds.addAll([ellipseArc.centerPointId, ellipseArc.majorPointId, ellipseArc.minorPointId, ellipseArc.startPointId, ellipseArc.endPointId]);
          wantedLineIds.addAll([ellipseArc.majorAxisLineId, ellipseArc.minorAxisLineId]);
        }
      } else if (spline != null) {
        selection = SketchSelection(kind: SelectionKind.spline, id: spline.id);
        if (spline.isReference) _referenceIds.add(spline.id);
        if (!splines.containsKey(spline.id)) {
          splines[spline.id] = SketchSplineView(
            id: spline.id,
            throughPointIds: spline.throughPointIds,
            controlPointIds: spline.controlPointIds,
            construction: spline.construction,
          );
          made.entities.add((_ConvertKind.spline, spline.id));
          wantedPointIds.addAll([...spline.throughPointIds, ...spline.controlPointIds]);
        }
      } else {
        // A lone Point (an edge along the sketch normal, a source's loose Point): no shape, only the Point.
        selection = SketchSelection(kind: SelectionKind.point, id: (item.point ?? item.startPoint).id);
      }
      first ??= selection;
    }

    // The Points (and axis Lines) of the new shapes the answer did not carry: one read of each list, only what is missing locally.
    final missingPoints = wantedPointIds.where((id) => !points.containsKey(id)).toSet();
    if (missingPoints.isNotEmpty) {
      for (final p in await _api.listPoints(sketchId)) {
        if (!missingPoints.contains(p.id)) continue;
        points[p.id] = SketchPointView(id: p.id, x: p.x, y: p.y);
        made.newPointIds.add(p.id);
        if (p.isLocked) _lockedPointIds.add(p.id);
        if (p.isReference) _referenceIds.add(p.id);
      }
    }
    final missingLines = wantedLineIds.where((id) => !lines.containsKey(id)).toSet();
    if (missingLines.isNotEmpty) {
      for (final line in await _api.listLines(sketchId)) {
        if (!missingLines.contains(line.id)) continue;
        lines[line.id] = SketchLineView(id: line.id, startPointId: line.startPointId, endPointId: line.endPointId, construction: line.construction);
        if (line.isReference) _referenceIds.add(line.id);
      }
    }
    return first ?? SketchSelection(kind: SelectionKind.point, id: answer.first.startPoint.id);
  }

  /// Sketcher-roadmap Phase 9 v1 (Offset Entities): ribbon "Offset" action
  /// for a single selected Line - creates a new, real Line parallel to
  /// [lineId] at [distance] (see the backend's `Sketch.offset_line` for
  /// the sign convention: positive offsets to the left of the direction
  /// from the Line's start Point to its end Point, negative to the
  /// right). One undo entry, same "delete only what this call actually
  /// created" shape as [pickConvertEntityEdge]'s own undo (lines before
  /// points, and only points the backend didn't reuse via
  /// `add_or_reuse_point`).
  ///
  /// W1: [linked] (default [offsetLinked], the remembered switch) keeps the new Line tied to its source by one editable distance; the group the
  /// backend made is kept and its label drawn. Undo deletes the new geometry, which dissolves the group with it.
  Future<void> offsetLine(String lineId, double distance, {bool? linked}) async {
    if (_busy || _sketchId == null) return;
    await _runGuarded(() async {
      final result = await _api.offsetLine(_sketchId!, lineId, distance, linked: linked ?? offsetLinked);
      final newPointIds = <String>[];
      for (final p in [result.startPoint, result.endPoint]) {
        if (points.containsKey(p.id)) continue;
        points[p.id] = SketchPointView(id: p.id, x: p.x, y: p.y);
        newPointIds.add(p.id);
      }
      lines[result.line.id] = SketchLineView(
        id: result.line.id,
        startPointId: result.line.startPointId,
        endPointId: result.line.endPointId,
        construction: result.line.construction,
      );
      final sketchId = _sketchId!;
      final newLineId = result.line.id;
      _pushUndo(() async {
        await _api.deleteLine(sketchId, newLineId);
        lines.remove(newLineId);
        for (final pointId in newPointIds) {
          await _api.deletePoint(sketchId, pointId);
          points.remove(pointId);
        }
      });
      await _afterLinkedOffset(result.offsetGroup);
    });
  }

  /// W1: keeps the group a linked offset made and solves, so the DOF count (the group is one dimension) and the label are current at once.
  Future<void> _afterLinkedOffset(OffsetGroupDto? group) async {
    if (group == null) return;
    _noteOffsetGroup(group);
    await _solveAndTrackDof();
  }

  /// Offset Entities' Circle-shaped sibling to [offsetLine] - creates a
  /// new, concentric Circle (same center Point - see `Sketch.
  /// offset_circle`'s own doc comment for why that's unambiguous) at
  /// `radius + distance`. The center Point is always reused unchanged, so
  /// undo only ever needs to consider the new radius Point.
  Future<void> offsetCircle(String circleId, double distance, {bool? linked}) async {
    if (_busy || _sketchId == null) return;
    await _runGuarded(() async {
      final result = await _api.offsetCircle(_sketchId!, circleId, distance, linked: linked ?? offsetLinked);
      final radiusPoint = result.radiusPoint;
      final isNewPoint = !points.containsKey(radiusPoint.id);
      if (isNewPoint) {
        points[radiusPoint.id] = SketchPointView(id: radiusPoint.id, x: radiusPoint.x, y: radiusPoint.y);
      }
      circles[result.circle.id] = SketchCircleView(
        id: result.circle.id,
        centerPointId: result.circle.centerPointId,
        radiusPointId: result.circle.radiusPointId,
        construction: result.circle.construction,
        cardinalPointIds: result.circle.cardinalPointIds,
      );
      final sketchId = _sketchId!;
      final newCircleId = result.circle.id;
      _pushUndo(() async {
        await _api.deleteCircle(sketchId, newCircleId);
        circles.remove(newCircleId);
        if (isNewPoint) {
          await _api.deletePoint(sketchId, radiusPoint.id);
          points.remove(radiusPoint.id);
        }
      });
      await _afterLinkedOffset(result.offsetGroup);
    });
  }

  /// Offset Entities' Arc-shaped sibling to [offsetCircle] - creates a
  /// new, concentric Arc (same center Point, same sweep) at
  /// `radius + distance` - see `Sketch.offset_arc`.
  Future<void> offsetArc(String arcId, double distance, {bool? linked}) async {
    if (_busy || _sketchId == null) return;
    await _runGuarded(() async {
      final result = await _api.offsetArc(_sketchId!, arcId, distance, linked: linked ?? offsetLinked);
      final newPointIds = <String>[];
      for (final p in [result.startPoint, result.endPoint]) {
        if (points.containsKey(p.id)) continue;
        points[p.id] = SketchPointView(id: p.id, x: p.x, y: p.y);
        newPointIds.add(p.id);
      }
      arcs[result.arc.id] = SketchArcView(
        id: result.arc.id,
        centerPointId: result.arc.centerPointId,
        startPointId: result.arc.startPointId,
        endPointId: result.arc.endPointId,
        construction: result.arc.construction,
      );
      final sketchId = _sketchId!;
      final newArcId = result.arc.id;
      _pushUndo(() async {
        await _api.deleteArc(sketchId, newArcId);
        arcs.remove(newArcId);
        for (final pointId in newPointIds) {
          await _api.deletePoint(sketchId, pointId);
          points.remove(pointId);
        }
      });
      await _afterLinkedOffset(result.offsetGroup);
    });
  }

  /// Offset Entities v2 (on-device feedback: "offset should allow the
  /// selection of multiple entities... if the origin lines are connected,
  /// the offset lines should be connected effectively trimming or
  /// extending the new lines to their intersect") - [offsetLine]/
  /// [offsetArc]'s multi-entity sibling, driven by [confirmOffsetPreview]'s
  /// own dispatch off [offsetPreviewTargets]. See the backend's `Sketch.
  /// offset_chain` for the corner-join algorithm itself; this method is
  /// purely "apply whatever it returned to local state, with one combined
  /// undo step for the whole set" - same shape as every other offset/
  /// convert method here, just fanned out over a list of mixed Line/Arc
  /// results instead of exactly one.
  Future<void> offsetChain(List<String> entityIds, double distance, {bool? linked}) async {
    if (_busy || _sketchId == null || entityIds.isEmpty) return;
    await _runGuarded(() async {
      final result = await _api.offsetChain(_sketchId!, entityIds, distance, linked: linked ?? offsetLinked);
      final newPointIds = <String>[];
      for (final p in result.points) {
        if (points.containsKey(p.id)) continue;
        points[p.id] = SketchPointView(id: p.id, x: p.x, y: p.y);
        newPointIds.add(p.id);
      }
      final newLineIds = <String>[];
      for (final l in result.lines) {
        lines[l.id] = SketchLineView(
          id: l.id,
          startPointId: l.startPointId,
          endPointId: l.endPointId,
          construction: l.construction,
        );
        newLineIds.add(l.id);
      }
      final newArcIds = <String>[];
      for (final a in result.arcs) {
        _noteStructural(a.id, a.structuralConstraintIds);
        arcs[a.id] = SketchArcView(
          id: a.id,
          centerPointId: a.centerPointId,
          startPointId: a.startPointId,
          endPointId: a.endPointId,
          construction: a.construction,
        );
        newArcIds.add(a.id);
      }
      final sketchId = _sketchId!;
      _pushUndo(() async {
        for (final lineId in newLineIds) {
          await _api.deleteLine(sketchId, lineId);
          lines.remove(lineId);
        }
        for (final arcId in newArcIds) {
          await _api.deleteArc(sketchId, arcId);
          arcs.remove(arcId);
        }
        for (final pointId in newPointIds) {
          await _api.deletePoint(sketchId, pointId);
          points.remove(pointId);
        }
      });
      await _afterLinkedOffset(result.offsetGroup);
    });
  }

  /// Every Line [pointId] is "on" - its own endpoint, or sitting exactly at
  /// its current midpoint (a materialized-midpoint Point - see
  /// [_materializeMidpoint] - always lands exactly on the midpoint it was
  /// created from, so an exact-coincidence check is enough, no snap
  /// tolerance needed). Used by [_parallelLinePairForPoints] below to
  /// recover "the user tapped two points that are really about two Lines"
  /// intent from a pair of already-resolved Point picks.
  List<String> _linesForDimensionPoint(String pointId) {
    final point = points[pointId];
    if (point == null) return const [];
    final result = <String>[];
    for (final line in lines.values) {
      if (line.startPointId == pointId || line.endPointId == pointId) {
        result.add(line.id);
        continue;
      }
      final start = points[line.startPointId];
      final end = points[line.endPointId];
      if (start == null || end == null) continue;
      final dx = point.x - (start.x + end.x) / 2;
      final dy = point.y - (start.y + end.y) / 2;
      if (dx * dx + dy * dy <= 1e-9) result.add(line.id);
    }
    return result;
  }

  /// On-device feedback ("adding a dimension between the two parallel lines
  /// in a Slot... offered a dimension between the midpoint of one line and
  /// the end point of another"): [_resolveSelectableAt] resolves each tap
  /// independently - a tap near a Line's middle materializes its midpoint
  /// into a real Point, a tap nearer a Line's own end resolves to that
  /// endpoint Point directly - so two taps meant as "the distance between
  /// these two Lines" can both come back as plain [SelectionKind.point]
  /// picks, losing that intent and falling through to an ordinary point-to-
  /// point distance instead of the correct parallel-Line one. If both
  /// picked Points are each "on" some Line (via [_linesForDimensionPoint])
  /// and there's a pair of *different, parallel* Lines between the two
  /// candidate sets, this recovers the real intent - [_rebuildDimensionGhosts]
  /// routes to [_buildLinePairGhosts] with that pair instead of
  /// [_buildPointDistanceGhosts]. Returns null (no change in behaviour) if
  /// no such pair exists - an ordinary two-Point pick with no Line
  /// involvement at all, or two Points on the same Line, still gets a plain
  /// point distance.
  (String, String)? _parallelLinePairForPoints(String pointAId, String pointBId) {
    final linesA = _linesForDimensionPoint(pointAId);
    if (linesA.isEmpty) return null;
    final linesB = _linesForDimensionPoint(pointBId);
    if (linesB.isEmpty) return null;
    for (final lineAId in linesA) {
      final lineA = lines[lineAId];
      if (lineA == null) continue;
      for (final lineBId in linesB) {
        if (lineBId == lineAId) continue;
        final lineB = lines[lineBId];
        if (lineB == null) continue;
        if (_linesAreParallel(lineA, lineB)) return (lineAId, lineBId);
      }
    }
    return null;
  }

  /// Dispatches [_dimensionSelection]'s current shape onto a ghost set, per
  /// the new work package's combination table: one Line -> length; one
  /// Circle or Arc -> radius+diameter; two Points, or a Point+Line
  /// (substituting the Line's nearer endpoint - the backend has no
  /// point-to-line distance constraint, see [_buildPointLineGhosts]) ->
  /// vertical/horizontal/linear distance; two Lines -> a line-pair distance
  /// ghost if they're (near-)parallel, otherwise an angle ghost (see
  /// [_buildLinePairGhosts]). Any other shape (a bare Point/Circle/Arc
  /// alone, or anything with more than two entities) shows no ghosts.
  void _rebuildDimensionGhosts() {
    _rebuildDrivingDimensionGhosts();
    // Between pinned things (a body corner or edge reference, the origin, a Fix) a driving dimension could only over-constrain the sketch, so the
    // same previews are offered as reference dimensions instead (scope decision 4, the DIDSA-VR design table's rule): one per kind the catalogue's
    // `pinned` block lists for this pick ([referenceDimensionKinds]), the first preview of each kind kept.
    if (_dimensionSelection.isNotEmpty && _everyPointPinned(_dimensionSelection)) _ghosts = _referenceGhostsOf(_ghosts);
  }

  /// The reference (driven) dimension kind a preview of [key] measures, or null when it has none.
  static String? _referenceKindOfGhostKey(String key) => switch (key) {
        'length' || 'linear' || 'perpendicular' || 'lineDistance' => 'distance',
        'h' => 'horizontal',
        'v' => 'vertical',
        'horizontalAngle' => 'horizontal_angle',
        'angle' => 'angle',
        'radius' => 'radius',
        'diameter' => 'diameter',
        'arcLength' => 'arc_length',
        'pointAngle' => 'point_angle',
        'minDistance' || 'tangentDistance' => 'min_distance',
        'maxDistance' || 'farDistance' => 'max_distance',
        _ => null,
      };

  List<DimensionGhost> _referenceGhostsOf(List<DimensionGhost> ghosts) {
    final allowed = referenceDimensionKinds;
    final seen = <String>{};
    return [
      for (final g in ghosts)
        if (_referenceKindOfGhostKey(g.key) case final kind? when allowed.contains(kind) && seen.add(kind)) g.asReference(kind),
    ];
  }

  /// Whether the drawer's options are all reference dimensions (the pick is pinned); the bar then leaves out its own reference chips, which would repeat them.
  bool get dimensionOptionsAreReferences => _ghosts.isNotEmpty && _ghosts.every((g) => g.referenceKind != null);

  /// Keeps the reference preview [key] as a reference dimension (see [addReferenceDimension]). False when [key] is not a reference preview or the backend refused.
  Future<bool> keepReferenceGhost(String key) async {
    final ghost = _ghosts.where((g) => g.key == key).firstOrNull;
    final kind = ghost?.referenceKind;
    if (kind == null) return false;
    return addReferenceDimension(kind);
  }

  void _rebuildDrivingDimensionGhosts() {
    final sel = _dimensionSelection;
    // A new pick restarts the choice: the drawer's kind, a placement frozen by an earlier drop, and the cursor rule all start again.
    _pendingKey = null;
    _frozenPlacement = null;
    _cursorChoosesKind = false;

    if (sel.length == 1) {
      switch (sel.first.kind) {
        case SelectionKind.line:
          _buildLineLengthGhost(sel.first.id);
          return;
        case SelectionKind.circle:
          final circle = circles[sel.first.id];
          if (circle == null) {
            _ghosts = [];
          } else {
            // A circle is dimensioned by its diameter first, as in SolidWorks; the radius is one click away in the drawer.
            _ghosts = _radiusGhosts(circle.centerPointId, circle.radiusPointId, diameterFirst: true);
          }
          return;
        case SelectionKind.arc:
          final arc = arcs[sel.first.id];
          if (arc == null) {
            _ghosts = [];
          } else {
            _buildRadiusGhosts(arc.centerPointId, arc.startPointId);
            // Bug report 2026-11-18 part D: the arc's length, after its radius and diameter.
            _ghosts = [
              ..._ghosts,
              DimensionGhost(
                key: 'arcLength',
                kind: GhostKind.typed,
                label: 'Arc length',
                template: ArcLengthConstraintDto(
                  id: 'arcLength',
                  arcId: arc.id,
                  centerPointId: arc.centerPointId,
                  startPointId: arc.startPointId,
                  endPointId: arc.endPointId,
                  length: 0,
                ),
              ),
            ];
          }
          return;
        case SelectionKind.ellipse:
          // Feedback round: both axes are now real, independently
          // dimensionable DistanceConstraints (see the Ellipse class's
          // docstring) - selecting the whole Ellipse offers both axes'
          // radius+diameter ghosts at once, distinguished by keyPrefix so
          // they don't collide in the same _ghosts list.
          final ellipse = ellipses[sel.first.id];
          if (ellipse == null) {
            _ghosts = [];
          } else {
            _ghosts = [
              ..._radiusGhosts(ellipse.centerPointId, ellipse.majorPointId, keyPrefix: 'major'),
              ..._radiusGhosts(ellipse.centerPointId, ellipse.minorPointId, keyPrefix: 'minor'),
            ];
          }
          return;
        case SelectionKind.ellipseArc:
          // Same reasoning as the Ellipse case above.
          final ellipseArc = ellipseArcs[sel.first.id];
          if (ellipseArc == null) {
            _ghosts = [];
          } else {
            _ghosts = [
              ..._radiusGhosts(ellipseArc.centerPointId, ellipseArc.majorPointId, keyPrefix: 'major'),
              ..._radiusGhosts(ellipseArc.centerPointId, ellipseArc.minorPointId, keyPrefix: 'minor'),
            ];
          }
          return;
        case SelectionKind.spline:
          // A Spline has no single dimension of its own to build a ghost
          // for - its shape comes entirely from its through-point/
          // control-handle Points' own positions (each independently
          // dimensionable as an ordinary Point) and its
          // SplineTangentConstraints, which aren't user-editable numeric
          // values.
        case SelectionKind.text:
          // Likewise, a Text entity's content/size/rotation are plain
          // direct edits (see setTextFields, wired to the ribbon's own
          // "Edit Text" action), not a DistanceConstraint-backed dimension -
          // nothing to build a ghost for here.
        case SelectionKind.point:
        case SelectionKind.constraint:
        case SelectionKind.patternInstance:
        case SelectionKind.mirrorInstance:
          _ghosts = [];
          return;
      }
    }

    if (sel.length == 2) {
      final a = sel[0];
      final b = sel[1];
      final kinds = {a.kind, b.kind};

      if (kinds.length == 1 && kinds.single == SelectionKind.point) {
        final linePair = _parallelLinePairForPoints(a.id, b.id);
        if (linePair != null) {
          _buildLinePairGhosts(linePair.$1, linePair.$2);
          return;
        }
        _buildPointDistanceGhosts(a.id, b.id);
        return;
      }
      if (kinds.length == 1 && kinds.single == SelectionKind.line) {
        _buildLinePairGhosts(a.id, b.id);
        return;
      }
      if (kinds.contains(SelectionKind.point) && kinds.contains(SelectionKind.line)) {
        final pointSel = a.kind == SelectionKind.point ? a : b;
        final lineSel = a.kind == SelectionKind.line ? a : b;
        _buildPointLineGhosts(pointSel.id, lineSel.id);
        return;
      }
      // A Circle or Arc against a Point, a Line or another Circle/Arc: the Circle's or Arc's centre stands in for it (a point-pair
      // dimension on the centre Point, or a point-to-line one), the way the table in docs/bug-report-2026-11-18-plan.md lists them.
      final aCentre = _curveCentrePointId(a);
      final bCentre = _curveCentrePointId(b);
      if (aCentre != null || bCentre != null) {
        final aAnchor = aCentre ?? (a.kind == SelectionKind.point ? a.id : null);
        final bAnchor = bCentre ?? (b.kind == SelectionKind.point ? b.id : null);
        if (aAnchor != null && bAnchor != null) {
          if (aAnchor == bAnchor) {
            _ghosts = [];
          } else {
            _buildPointDistanceGhosts(aAnchor, bAnchor);
            _ghosts = [..._ghosts, ..._curveDistanceGhosts(a, b)];
          }
          return;
        }
        final centreId = aAnchor ?? bAnchor;
        final lineSel = a.kind == SelectionKind.line ? a : (b.kind == SelectionKind.line ? b : null);
        if (centreId != null && lineSel != null) {
          _buildPointPerpendicularGhosts(centreId, lineSel.id, centreOfCurve: true);
          final curve = aCentre != null ? a : b;
          _ghosts = [..._ghosts, ..._lineCurveDistanceGhosts(lineSel.id, curve)];
          return;
        }
      }
      _ghosts = [];
      return;
    }

    if (sel.length == 3 && sel.every((s) => s.kind == SelectionKind.point)) {
      // Bug report 2026-11-18 part D: the angle at the first-picked Point; the pointer picks the sector.
      _ghosts = [
        DimensionGhost(
          key: 'pointAngle',
          kind: GhostKind.typed,
          label: 'Angle',
          template: PointAngleConstraintDto(
            id: 'pointAngle',
            vertexPointId: sel[0].id,
            point1Id: sel[1].id,
            point2Id: sel[2].id,
            angleDegrees: 0,
          ),
        ),
      ];
      return;
    }

    _ghosts = [];
  }

  /// Bug report 2026-11-18 part D: the minimum and maximum distances for a Point and a Circle or Arc picked together (after the centre
  /// distances); none for a Point of the curve itself.
  List<DimensionGhost> _curveDistanceGhosts(SketchSelection a, SketchSelection b) {
    (String, String, Set<String>) curveOf(SketchSelection curve) => switch (curve.kind) {
          SelectionKind.circle => (
              circles[curve.id]!.centerPointId,
              circles[curve.id]!.radiusPointId,
              {circles[curve.id]!.centerPointId, circles[curve.id]!.radiusPointId},
            ),
          _ => (
              arcs[curve.id]!.centerPointId,
              arcs[curve.id]!.startPointId,
              {arcs[curve.id]!.centerPointId, arcs[curve.id]!.startPointId, arcs[curve.id]!.endPointId},
            ),
        };
    if (_curveCentrePointId(a) != null && _curveCentrePointId(b) != null) {
      // Two circles / arcs: the gap (only while they do not overlap) and the overall size, along the centre line.
      final (c1, r1, _) = curveOf(a);
      final (c2, r2, _) = curveOf(b);
      final p1 = points[c1], q1 = points[r1], p2 = points[c2], q2 = points[r2];
      if (p1 == null || q1 == null || p2 == null || q2 == null) return const [];
      double dist(SketchPointView u, SketchPointView v) => math.sqrt(math.pow(u.x - v.x, 2) + math.pow(u.y - v.y, 2));
      final apart = dist(p1, p2);
      if (apart < 1e-9) return const [];
      DimensionGhost ghost(String side, String label) => DimensionGhost(
            key: '${side}Distance',
            kind: GhostKind.typed,
            label: label,
            template: CircleCircleDistanceConstraintDto(
              id: '${side}Distance',
              entity1Id: a.id,
              center1PointId: c1,
              radius1PointId: r1,
              entity2Id: b.id,
              center2PointId: c2,
              radius2PointId: r2,
              distance: 0,
              side: side,
            ),
          );
      return [
        if (apart > dist(p1, q1) + dist(p2, q2)) ghost('min', 'Minimum distance'),
        ghost('max', 'Maximum distance'),
      ];
    }
    final point = a.kind == SelectionKind.point ? a : (b.kind == SelectionKind.point ? b : null);
    final curve = _curveCentrePointId(a) != null ? a : (_curveCentrePointId(b) != null ? b : null);
    if (point == null || curve == null) return const [];
    final (String centre, String rim, Set<String> own) = curveOf(curve);
    if (own.contains(point.id)) return const [];
    DimensionGhost ghost(String side, String label) => DimensionGhost(
          key: '${side}Distance',
          kind: GhostKind.typed,
          label: label,
          template: PointCircleDistanceConstraintDto(
            id: '${side}Distance',
            pointId: point.id,
            circleOrArcId: curve.id,
            centerPointId: centre,
            radiusPointId: rim,
            distance: 0,
            side: side,
          ),
        );
    return [ghost('min', 'Minimum distance'), ghost('max', 'Maximum distance')];
  }

  /// Bug report 2026-11-18 part D: a Line and a Circle / Arc picked together - the tangent-side distance (only while the line does not
  /// cut the circle) and the far-side distance, after the perpendicular distance from the centre.
  List<DimensionGhost> _lineCurveDistanceGhosts(String lineId, SketchSelection curve) {
    final line = lines[lineId];
    if (line == null) return const [];
    final (String centre, String rim) = switch (curve.kind) {
      SelectionKind.circle => (circles[curve.id]!.centerPointId, circles[curve.id]!.radiusPointId),
      _ => (arcs[curve.id]!.centerPointId, arcs[curve.id]!.startPointId),
    };
    if (centre == line.startPointId || centre == line.endPointId) return const [];
    DimensionGhost ghost(String side, String key, String label) => DimensionGhost(
          key: key,
          kind: GhostKind.typed,
          label: label,
          template: LineCircleDistanceConstraintDto(
            id: key,
            lineId: lineId,
            lineStartId: line.startPointId,
            lineEndId: line.endPointId,
            circleOrArcId: curve.id,
            centerPointId: centre,
            radiusPointId: rim,
            distance: 0,
            side: side,
          ),
        );
    final tangent = ghost('min', 'tangentDistance', 'Tangent distance');
    final tangentGap = measureDimension(tangent.template!, _pointAt);
    return [
      if (tangentGap != null && tangentGap > 0) tangent,
      ghost('max', 'farDistance', 'Far-side distance'),
    ];
  }

  /// The centre Point of a Circle or Arc selection, else null.
  String? _curveCentrePointId(SketchSelection selection) => switch (selection.kind) {
        SelectionKind.circle => circles[selection.id]?.centerPointId,
        SelectionKind.arc => arcs[selection.id]?.centerPointId,
        _ => null,
      };

  /// One Line: its length (the default), or just its horizontal or vertical extent - the latter two are the same `DistanceConstraint` with
  /// an orientation, between the Line's two end Points.
  void _buildLineLengthGhost(String lineId) {
    final line = lines[lineId];
    _ghosts = line == null
        ? []
        : [
            DimensionGhost(
              key: 'length',
              kind: GhostKind.length,
              pointAId: line.startPointId,
              pointBId: line.endPointId,
            ),
            DimensionGhost(
              key: 'h',
              kind: GhostKind.horizontal,
              pointAId: line.startPointId,
              pointBId: line.endPointId,
              label: 'Horizontal length',
            ),
            DimensionGhost(
              key: 'v',
              kind: GhostKind.vertical,
              pointAId: line.startPointId,
              pointBId: line.endPointId,
              label: 'Vertical length',
            ),
            // Bug report 2026-11-18 part D. The pointer picks the end and the side (see `dimensionFollowingPointer`).
            DimensionGhost(
              key: 'horizontalAngle',
              kind: GhostKind.typed,
              label: 'Angle to horizontal',
              template: HorizontalAngleConstraintDto(
                id: 'horizontalAngle',
                lineId: lineId,
                lineStartId: line.startPointId,
                lineEndId: line.endPointId,
                angleDegrees: 0,
              ),
            ),
          ];
  }

  /// Two Points: the direct point-to-point ("linear", shown as Aligned) distance plus its vertical/horizontal components - new work
  /// package item 6's "distance (vertical, horizontal and linear)". Which one the preview shows follows the cursor until the drawer
  /// picks one ([_cursorChoosesKind]).
  void _buildPointDistanceGhosts(String pointAId, String pointBId) {
    _cursorChoosesKind = true;
    _ghosts = [
      DimensionGhost(key: 'linear', kind: GhostKind.linear, pointAId: pointAId, pointBId: pointBId),
      DimensionGhost(key: 'h', kind: GhostKind.horizontal, pointAId: pointAId, pointBId: pointBId),
      DimensionGhost(key: 'v', kind: GhostKind.vertical, pointAId: pointAId, pointBId: pointBId),
    ];
  }

  /// A Point + a Line: the perpendicular distance to the Line's infinite extension (the default, as in SolidWorks), or the horizontal,
  /// vertical or aligned distance to the Line's nearer end Point.
  void _buildPointLineGhosts(String pointId, String lineId) {
    final line = lines[lineId];
    final point = points[pointId];
    if (line == null || point == null) {
      _ghosts = [];
      return;
    }
    final start = points[line.startPointId];
    final end = points[line.endPointId];
    if (start == null || end == null) {
      _ghosts = [];
      return;
    }
    // A Point that is itself one of the Line's ends has no distance to it.
    if (pointId == line.startPointId || pointId == line.endPointId) {
      _ghosts = [];
      return;
    }
    final distToStart = math.pow(point.x - start.x, 2) + math.pow(point.y - start.y, 2);
    final distToEnd = math.pow(point.x - end.x, 2) + math.pow(point.y - end.y, 2);
    final nearestEndpointId = distToStart <= distToEnd ? line.startPointId : line.endPointId;
    _ghosts = [
      DimensionGhost(key: 'perpendicular', kind: GhostKind.pointLine, pointAId: pointId, lineAId: lineId),
      DimensionGhost(key: 'h', kind: GhostKind.horizontal, pointAId: pointId, pointBId: nearestEndpointId),
      DimensionGhost(key: 'v', kind: GhostKind.vertical, pointAId: pointId, pointBId: nearestEndpointId),
      DimensionGhost(key: 'linear', kind: GhostKind.linear, pointAId: pointId, pointBId: nearestEndpointId),
    ];
  }

  /// A Circle's or Arc's centre against a Line: only the perpendicular distance from the centre (the tangent and far-side distances need
  /// the backend's new constraint types).
  void _buildPointPerpendicularGhosts(String pointId, String lineId, {bool centreOfCurve = false}) {
    final line = lines[lineId];
    if (line == null || pointId == line.startPointId || pointId == line.endPointId) {
      _ghosts = [];
      return;
    }
    _ghosts = [
      DimensionGhost(
        key: 'perpendicular',
        kind: GhostKind.pointLine,
        pointAId: pointId,
        lineAId: lineId,
        label: centreOfCurve ? 'Perpendicular from centre' : null,
      ),
    ];
  }

  /// How close to parallel (in radians, via the cross product of the two
  /// direction vectors) two Lines must be to offer a distance ghost instead
  /// of an angle ghost - about 1.1 degrees of slack for taps that aren't
  /// pixel-perfectly aligned.
  static const double _parallelToleranceRadians = 0.02;

  bool _linesAreParallel(SketchLineView lineA, SketchLineView lineB) {
    final a1 = points[lineA.startPointId];
    final a2 = points[lineA.endPointId];
    final b1 = points[lineB.startPointId];
    final b2 = points[lineB.endPointId];
    if (a1 == null || a2 == null || b1 == null || b2 == null) return false;
    final ax = a2.x - a1.x;
    final ay = a2.y - a1.y;
    final bx = b2.x - b1.x;
    final by = b2.y - b1.y;
    final lenA = math.sqrt(ax * ax + ay * ay);
    final lenB = math.sqrt(bx * bx + by * by);
    if (lenA == 0 || lenB == 0) return false;
    final cross = (ax * by - ay * bx) / (lenA * lenB);
    return cross.abs() <= math.sin(_parallelToleranceRadians);
  }

  /// Two Lines: a distance ghost (between their current midpoints - see
  /// [confirmGhostValue]'s `lineDistance` branch) if they're parallel,
  /// otherwise an angle ghost - new work package item 6's "two parallel
  /// lines or points distance, two non-parallel lines, angle".
  void _buildLinePairGhosts(String lineAId, String lineBId) {
    final lineA = lines[lineAId];
    final lineB = lines[lineBId];
    if (lineA == null || lineB == null) {
      _ghosts = [];
      return;
    }
    _stickyAngleQuadrant = null;
    _ghosts = _linesAreParallel(lineA, lineB)
        ? [DimensionGhost(key: 'lineDistance', kind: GhostKind.lineDistance, lineAId: lineAId, lineBId: lineBId)]
        : [DimensionGhost(key: 'angle', kind: GhostKind.angle, lineAId: lineAId, lineBId: lineBId)];
  }

  /// Radius+diameter ghosts for a Circle (center/radiusPointId) or an Arc
  /// (center/startPointId - either of an Arc's two radius-defining Points
  /// works equally, see [isRadiusDistanceConstraint]'s own doc comment) -
  /// [centerPointId]/[edgePointId] generalize both shapes' "center Point,
  /// Point on the circle" pair to one shared builder. [keyPrefix] keeps
  /// each pair's ghost keys unique when more than one radius ghost pair
  /// coexists in the same selection (an Ellipse's major and minor axes -
  /// see [_rebuildDimensionGhosts]'s `SelectionKind.ellipse` case).
  List<DimensionGhost> _radiusGhosts(
    String centerPointId,
    String edgePointId, {
    String keyPrefix = '',
    bool diameterFirst = false,
  }) {
    final axisName = keyPrefix.isEmpty ? '' : '${keyPrefix[0].toUpperCase()}${keyPrefix.substring(1)} ';
    final radius = DimensionGhost(
      key: '${keyPrefix}radius',
      kind: GhostKind.radius,
      pointAId: centerPointId,
      pointBId: edgePointId,
      label: keyPrefix.isEmpty ? null : '${axisName}radius',
    );
    final diameter = DimensionGhost(
      key: '${keyPrefix}diameter',
      kind: GhostKind.diameter,
      pointAId: centerPointId,
      pointBId: edgePointId,
      label: keyPrefix.isEmpty ? null : '${axisName}diameter',
    );
    return diameterFirst ? [diameter, radius] : [radius, diameter];
  }

  void _buildRadiusGhosts(String centerPointId, String edgePointId) {
    _ghosts = _radiusGhosts(centerPointId, edgePointId);
  }

  /// The angle (degrees, 0-180) between two Lines' direction vectors - the
  /// `angle` ghost's preview value, and the value sent to
  /// [SketchApiClient.createAngleConstraint]/[SketchApiClient.updateConstraintValue].
  double? _angleBetweenLinesDegrees(SketchLineView lineA, SketchLineView lineB) {
    final a1 = points[lineA.startPointId];
    final a2 = points[lineA.endPointId];
    final b1 = points[lineB.startPointId];
    final b2 = points[lineB.endPointId];
    if (a1 == null || a2 == null || b1 == null || b2 == null) return null;
    final ax = a2.x - a1.x;
    final ay = a2.y - a1.y;
    final bx = b2.x - b1.x;
    final by = b2.y - b1.y;
    final lenA = math.sqrt(ax * ax + ay * ay);
    final lenB = math.sqrt(bx * bx + by * by);
    if (lenA == 0 || lenB == 0) return null;
    final cosAngle = ((ax * bx + ay * by) / (lenA * lenB)).clamp(-1.0, 1.0);
    return math.acos(cosAngle) * 180 / math.pi;
  }

  /// The angle ghost's sector (bug report 2026-11-17 item 4): which of the four angles around the vertex the cursor is in - the angle
  /// itself, its supplement on either side, or the opposite one - as an [angleRays] quadrant, the way SolidWorks / Onshape offer an angle
  /// by where the pointer is. The ghost arc is drawn in that sector and the quadrant is saved with the constraint. Null while the cursor is
  /// on (within a tap of) either line, as it is right after the second line was picked: no side chosen yet, so the ghost shows the
  /// outward rays and the constraint keeps the backend's nearest rule. Once the ghost's value editor is open the sector is the one it had
  /// when it was tapped, so moving the pointer to the text field does not change it.
  int? angleGhostQuadrant(DimensionGhost ghost) {
    if (ghost.kind != GhostKind.angle) return null;
    final frozen = _tappedAngleGhost;
    if (frozen != null && frozen.key == ghost.key && _activeGhostKey == ghost.key) return frozen.quadrant;
    return _angleQuadrantUnderCursor(ghost);
  }

  /// [angleGhostQuadrant] as it was when its ghost was tapped (key, quadrant).
  ({String key, int? quadrant})? _tappedAngleGhost;

  int? _angleQuadrantUnderCursor(DimensionGhost ghost) {
    final lineA = lines[ghost.lineAId];
    final lineB = lines[ghost.lineBId];
    if (lineA == null || lineB == null) return null;
    final a1 = points[lineA.startPointId];
    final a2 = points[lineA.endPointId];
    final b1 = points[lineB.startPointId];
    final b2 = points[lineB.endPointId];
    if (a1 == null || a2 == null || b1 == null || b2 == null) return null;
    final outward = angleOutwardRays(line1Start: (a1.x, a1.y), line1End: (a2.x, a2.y), line2Start: (b1.x, b1.y), line2End: (b2.x, b2.y));
    if (outward == null) return null;
    final pixelsPerUnit = _reportedPixelsPerUnit;
    final band = pixelsPerUnit != null && pixelsPerUnit > 0 ? hitRadiusForPixelsPerUnit(pixelsPerUnit) : snapRadius;
    double offLine((double, double) ray) =>
        ((cursorX - outward.vertex.$1) * ray.$2 - (cursorY - outward.vertex.$2) * ray.$1).abs();
    final sticky = _stickyAngleQuadrant;
    final stickyHere = sticky != null && sticky.lineAId == ghost.lineAId && sticky.lineBId == ghost.lineBId ? sticky.quadrant : null;
    // Bug report 2026-11-18: the ghost's "?" sits on its arc only 32 px from the vertex, so for most angles it is inside this band of
    // one line or the other. Going back to "no side chosen" there sent the flag back to its default sector as the pointer reached it,
    // so it could never be tapped. Once a sector has been chosen it stays chosen while the pointer is on a line (or the vertex); only
    // another sector's open area changes it.
    if (offLine(outward.ray1) < band || offLine(outward.ray2) < band) return stickyHere;
    final quadrant = angleQuadrantAt(
      vertex: outward.vertex,
      outwardRay1: outward.ray1,
      outwardRay2: outward.ray2,
      p: (cursorX, cursorY),
    );
    if (quadrant != null) {
      _stickyAngleQuadrant = (lineAId: ghost.lineAId, lineBId: ghost.lineBId, quadrant: quadrant);
    }
    return quadrant ?? stickyHere;
  }

  /// The last sector [_angleQuadrantUnderCursor] found for an angle ghost's two lines, kept while the pointer crosses a line.
  ({String? lineAId, String? lineBId, int quadrant})? _stickyAngleQuadrant;

  AngleConstraintDto? _findAngleConstraint(String line1Id, String line2Id) {
    for (final constraint in constraints.values) {
      if (constraint is AngleConstraintDto &&
          ((constraint.line1Id == line1Id && constraint.line2Id == line2Id) ||
              (constraint.line1Id == line2Id && constraint.line2Id == line1Id))) {
        return constraint;
      }
    }
    return null;
  }

  /// The current solved value a ghost would prefill its inline text input
  /// with - the ghost's own ? label (Stage 13 item 5/6's visual spec) is
  /// unaffected by this; it's still always "?" until a value is confirmed.
  double? currentGhostValue(DimensionGhost ghost) {
    if (ghost.kind == GhostKind.typed) {
      final template = _typedGhostTemplate(ghost);
      return template == null ? null : measureDimension(template, _pointAt);
    }
    if (ghost.kind == GhostKind.lineDistance) {
      final lineA = lines[ghost.lineAId];
      final lineB = lines[ghost.lineBId];
      if (lineA == null || lineB == null) return null;
      final startA = points[lineA.startPointId];
      final endA = points[lineA.endPointId];
      final startB = points[lineB.startPointId];
      if (startA == null || endA == null || startB == null) return null;
      // Bug fix (on-device feedback: a vertical dimension between two
      // parallel Lines showed a bogus midpoint-to-midpoint value, e.g.
      // 63.72 instead of the real 50 vertical gap - re-derived here as the
      // perpendicular distance from Line B's start Point to the infinite
      // line through Line A, matching exactly what `confirmGhostValue`'s
      // own `lineDistance` branch actually creates (a `LineDistanceConstraint`,
      // backend's SLVS_C_PT_LINE_DISTANCE anchored the same way - see
      // `_signed_point_line_distance`'s own doc comment in
      // app.sketch.solver/app.sketch.models) - not the raw distance between
      // the two Lines' midpoints, which only matches the perpendicular gap
      // when both midpoints happen to line up exactly perpendicular to the
      // Lines' shared direction. For two Lines that are actually parallel
      // (the only case this ghost is ever offered for - see
      // `_buildLinePairGhosts`), the perpendicular distance is the same
      // everywhere along their length, so this is exactly the "vertical"/
      // "horizontal" gap the user expects when the parallel pair happens to
      // be axis-aligned.
      final dx = endA.x - startA.x;
      final dy = endA.y - startA.y;
      final length = math.sqrt(dx * dx + dy * dy);
      if (length < 1e-12) {
        return math.sqrt(math.pow(startB.x - startA.x, 2) + math.pow(startB.y - startA.y, 2));
      }
      final cross = (startB.x - startA.x) * dy - (startB.y - startA.y) * dx;
      return (cross / length).abs();
    }
    if (ghost.kind == GhostKind.pointLine) {
      final point = points[ghost.pointAId];
      final foot = _footOnLine(ghost.pointAId, ghost.lineAId);
      if (point == null || foot == null) return null;
      return math.sqrt(math.pow(point.x - foot.$1, 2) + math.pow(point.y - foot.$2, 2));
    }
    if (ghost.kind == GhostKind.angle) {
      final lineA = lines[ghost.lineAId];
      final lineB = lines[ghost.lineBId];
      if (lineA == null || lineB == null) return null;
      final quadrant = angleGhostQuadrant(ghost);
      if (quadrant != null) {
        // The angle of the sector the cursor picked, as it is now.
        final a1 = points[lineA.startPointId], a2 = points[lineA.endPointId];
        final b1 = points[lineB.startPointId], b2 = points[lineB.endPointId];
        if (a1 != null && a2 != null && b1 != null && b2 != null) {
          final rays = angleRays(
            line1Start: (a1.x, a1.y),
            line1End: (a2.x, a2.y),
            line2Start: (b1.x, b1.y),
            line2End: (b2.x, b2.y),
            quadrant: quadrant,
          );
          if (rays != null) return angleBetweenRaysDegrees(rays.ray1, rays.ray2);
        }
      }
      return _angleBetweenLinesDegrees(lineA, lineB);
    }

    final a = points[ghost.pointAId];
    final b = points[ghost.pointBId];
    if (a == null || b == null) return null;
    switch (ghost.kind) {
      case GhostKind.length:
      case GhostKind.linear:
      case GhostKind.radius:
        return math.sqrt(math.pow(b.x - a.x, 2) + math.pow(b.y - a.y, 2));
      case GhostKind.diameter:
        return 2 * math.sqrt(math.pow(b.x - a.x, 2) + math.pow(b.y - a.y, 2));
      case GhostKind.vertical:
        return (b.y - a.y).abs();
      case GhostKind.horizontal:
        return (b.x - a.x).abs();
      case GhostKind.lineDistance:
      case GhostKind.angle:
      case GhostKind.pointLine:
      case GhostKind.typed:
        return null; // handled above.
    }
  }

  /// Marks [key] as the actively-edited ghost - tapping a ghost label opens
  /// its inline text input (Stage 13 item 5) and dims the other ghost, if
  /// any (item 6's visual spec).
  ///
  /// Opens the editor with no dropped placement (the dimension keeps its default place, which the ribbon's Length / Radius / Diameter
  /// chips rely on); a click on empty canvas uses [dropPendingDimension] instead.
  void tapGhost(String key) {
    if (!_ghosts.any((g) => g.key == key)) return;
    final ghost = _ghosts.firstWhere((g) => g.key == key);
    if (ghost.referenceKind != null) {
      unawaited(keepReferenceGhost(key));
      return;
    }
    _tappedAngleGhost = ghost.kind == GhostKind.angle ? (key: key, quadrant: _angleQuadrantUnderCursor(ghost)) : null;
    final typed = ghost.kind == GhostKind.typed ? _typedGhostTemplate(ghost) : null;
    _frozenTypedTemplate = typed == null ? null : (key: key, template: typed);
    _pendingKey = key;
    _frozenPlacement = null;
    _activeGhostKey = key;
    notifyListeners();
  }

  /// Tap-away/keyboard-cancel from the inline text input - back to the live
  /// preview at the cursor (the dropped placement is forgotten).
  void cancelGhostEdit() {
    _activeGhostKey = null;
    _frozenPlacement = null;
    notifyListeners();
  }

  /// Finds an existing `DistanceConstraint` between [pointAId]/[pointBId]
  /// (either order). [orientation], when given, additionally requires an
  /// exact orientation match - bug-fix round: [confirmGhostValue] used to
  /// call this ignoring orientation entirely, so re-tapping e.g. a
  /// "horizontal" ghost for a point pair that already had a "linear"
  /// DistanceConstraint from an earlier placement would silently just PATCH
  /// that existing linear constraint's *value* (orientation is never part
  /// of what a PATCH changes - see `update_constraint_value`), never
  /// actually creating/switching to the horizontal one the user picked -
  /// the dimension stayed linear ("diagonal") no matter what was tapped.
  DistanceConstraintDto? _findDistanceConstraint(String pointAId, String pointBId, {String? orientation}) {
    for (final constraint in constraints.values) {
      if (constraint is DistanceConstraintDto &&
          ((constraint.pointAId == pointAId && constraint.pointBId == pointBId) ||
              (constraint.pointAId == pointBId && constraint.pointBId == pointAId)) &&
          (orientation == null || constraint.orientation == orientation)) {
        return constraint;
      }
    }
    return null;
  }

  LineDistanceConstraintDto? _findLineDistanceConstraint(String lineAId, String lineBId) {
    for (final constraint in constraints.values) {
      if (constraint is LineDistanceConstraintDto &&
          ((constraint.line1Id == lineAId && constraint.line2Id == lineBId) ||
              (constraint.line1Id == lineBId && constraint.line2Id == lineAId))) {
        return constraint;
      }
    }
    return null;
  }

  /// The `PointLineDistanceConstraint` (if any) between [pointId] and [lineId].
  PointLineDistanceConstraintDto? _findPointLineDistanceConstraint(String pointId, String lineId) {
    for (final constraint in constraints.values) {
      if (constraint is PointLineDistanceConstraintDto && constraint.pointId == pointId && constraint.lineId == lineId) {
        return constraint;
      }
    }
    return null;
  }

  /// [_findLineDistanceConstraint]'s mirror image - the ParallelConstraint
  /// (if any) between the same two Lines, used by [computeDeleteCascade] to
  /// find the ParallelConstraint a LineDistanceConstraint being deleted
  /// implies (see that branch's own doc comment for why one always exists
  /// on first creation).
  ParallelConstraintDto? _findParallelConstraint(String lineAId, String lineBId) {
    for (final constraint in constraints.values) {
      if (constraint is ParallelConstraintDto &&
          ((constraint.line1Id == lineAId && constraint.line2Id == lineBId) ||
              (constraint.line1Id == lineBId && constraint.line2Id == lineAId))) {
        return constraint;
      }
    }
    return null;
  }

  /// Confirms [key]'s ghost with [value] (Stage 13 item 5): creates a new
  /// `DistanceConstraint` between the ghost's two Points if none exists yet,
  /// or PATCHes the existing one's value otherwise. A diameter ghost is
  /// always stored as a radius `DistanceConstraint` - [value] is halved
  /// before it's sent. Solves and refreshes on success, then dismisses
  /// every ghost and clears the dimension pick, same as the unchosen ghost
  /// in a V/H or radius/diameter pair (Stage 13 item 5: "The unchosen ghost
  /// dismisses on confirm").
  Future<void> confirmGhostValue(String key, double value) async {
    if (_busy || _sketchId == null) return;
    // Part 4a: a dimension the sketch already implies is refused by the backend. The ghost is cancelled (no ghost, no open value editor), the
    // picked entities stay picked, and [_runGuarded] shows "Already defined by other dimensions or relations".
    Future<void> runGuarded(Future<void> Function() body) => _runGuarded(() async {
          try {
            await body();
          } on ApiException catch (e) {
            if (e.isRedundantConstraint) _cancelRefusedGhost();
            rethrow;
          }
        });
    DimensionGhost? ghost;
    for (final candidate in _ghosts) {
      if (candidate.key == key) {
        ghost = candidate;
        break;
      }
    }
    if (ghost == null) return;
    if (ghost.referenceKind != null) {
      await addReferenceDimension(ghost.referenceKind!); // a reference dimension has no value: it measures
      return;
    }
    final target = ghost;
    // Where the user dropped it (null when it went straight to the editor): saved with the constraint, as a label drag would.
    final frozen = _frozenPlacement;
    final droppedPlacement = frozen != null && frozen.key == key ? frozen.placement : null;

    if (target.kind == GhostKind.typed) {
      final template = _typedGhostTemplate(target);
      if (template == null) return;
      final quadrant = dimensionQuadrant(template);
      await runGuarded(() async {
        ConstraintDto? existing;
        for (final constraint in constraints.values) {
          if (sameDimensionTarget(constraint, template)) {
            existing = constraint;
            break;
          }
        }
        final String constraintId;
        var solved = false;
        if (existing != null) {
          final existingId = existing.id;
          constraintId = existingId;
          final oldValue = storedDimensionValue(existing);
          final oldQuadrant = dimensionQuadrant(existing);
          await _api.updateConstraintValue(_sketchId!, existingId, value, quadrant: quadrant);
          if (oldValue != null) {
            _pushUndo(() async => _api.updateConstraintValue(_sketchId!, existingId, oldValue, quadrant: oldQuadrant));
          }
        } else {
          final constraint = await _api.createDimension(_sketchId!, dimensionCreateJson(template, value));
          constraintId = constraint.id;
          if (!await _solveKeeping([constraint.id], what: 'dimension')) return;
          solved = true;
          _pushUndo(() async => _api.deleteConstraint(_sketchId!, constraint.id));
        }
        if (!solved) await _solveAndTrackDof();
        _keepDroppedPlacement(constraintId, target, droppedPlacement);
        _ghosts = [];
        _dimensionSelection.clear();
        _activeGhostKey = null;
        _frozenPlacement = null;
      });
      return;
    }

    if (target.kind == GhostKind.pointLine) {
      await runGuarded(() async {
        final existing = _findPointLineDistanceConstraint(target.pointAId!, target.lineAId!);
        final String constraintId;
        var solved = false;
        if (existing != null) {
          constraintId = existing.id;
          final oldValue = existing.distance;
          await _api.updateConstraintValue(_sketchId!, existing.id, resolveDimensionSign(value, oldValue));
          _pushUndo(() async => _api.updateConstraintValue(_sketchId!, existing.id, oldValue));
        } else {
          final constraint = await _api.createPointLineDistanceConstraint(_sketchId!, target.pointAId!, target.lineAId!, value);
          constraintId = constraint.id;
          if (!await _solveKeeping([constraint.id], what: 'dimension')) return;
          solved = true;
          _pushUndo(() async => _api.deleteConstraint(_sketchId!, constraint.id));
        }
        if (!solved) await _solveAndTrackDof();
        _keepDroppedPlacement(constraintId, target, droppedPlacement);
        _ghosts = [];
        _dimensionSelection.clear();
        _activeGhostKey = null;
        _frozenPlacement = null;
      });
      return;
    }

    if (target.kind == GhostKind.angle) {
      final pickedQuadrant = angleGhostQuadrant(target);
      await runGuarded(() async {
        final existing = _findAngleConstraint(target.lineAId!, target.lineBId!);
        final String constraintId;
        var solved = false;
        if (existing != null) {
          constraintId = existing.id;
          final oldValue = existing.angleDegrees;
          final oldQuadrant = existing.quadrant;
          // The quadrant is relative to the constraint's own line order, which may be the other way round from the ghost's: swapping
          // the two lines swaps the two flip bits.
          final quadrant = pickedQuadrant == null || existing.line1Id == target.lineAId
              ? pickedQuadrant
              : ((pickedQuadrant & 1) << 1) | ((pickedQuadrant & 2) >> 1);
          await _api.updateConstraintValue(_sketchId!, existing.id, resolveDimensionSign(value, oldValue), quadrant: quadrant);
          _pushUndo(() async => _api.updateConstraintValue(_sketchId!, existing.id, oldValue, quadrant: oldQuadrant));
        } else {
          final constraint = await _api.createAngleConstraint(
            _sketchId!,
            target.lineAId!,
            target.lineBId!,
            value,
            quadrant: pickedQuadrant,
          );
          constraintId = constraint.id;
          if (!await _solveKeeping([constraint.id], what: 'dimension')) return;
          solved = true;
          _pushUndo(() async => _api.deleteConstraint(_sketchId!, constraint.id));
        }
        if (!solved) await _solveAndTrackDof();
        // The placement is laid out for the ghost's line order; an existing constraint with the lines the other way round keeps its own.
        final sameOrder = existing == null || existing.line1Id == target.lineAId;
        if (sameOrder) _keepDroppedPlacement(constraintId, target, droppedPlacement);
        _ghosts = [];
        _dimensionSelection.clear();
        _activeGhostKey = null;
        _frozenPlacement = null;
      });
      return;
    }

    if (target.kind == GhostKind.lineDistance) {
      // Stage 16 item 9: a `LineDistanceConstraint` (backend's
      // SLVS_C_PT_LINE_DISTANCE-equivalent) pins the two Lines directly -
      // no materialized midpoint Points are created, so dragging this
      // dimension moves the Lines themselves, same as every other
      // line-to-line constraint (Parallel, Perpendicular, ...).
      await runGuarded(() async {
        final existing = _findLineDistanceConstraint(target.lineAId!, target.lineBId!);
        final String constraintId;
        var solved = false;
        if (existing != null) {
          constraintId = existing.id;
          final oldValue = existing.distance;
          await _api.updateConstraintValue(_sketchId!, existing.id, resolveDimensionSign(value, oldValue));
          _pushUndo(() async => _api.updateConstraintValue(_sketchId!, existing.id, oldValue));
        } else {
          final constraint = await _api.createLineDistanceConstraint(
            _sketchId!,
            target.lineAId!,
            target.lineBId!,
            value,
          );
          constraintId = constraint.id;
          if (!await _solveKeeping([constraint.id], what: 'dimension')) return;
          solved = true;
          _pushUndo(() async => _api.deleteConstraint(_sketchId!, constraint.id));

          // On-device feedback ("the user should get the feeling that the
          // dimension is line to line, not point to point, and their
          // parallelism should be included in this dimension but not
          // explicitly shown to the user" / follow-up: "adding this
          // dimension to a rectangle's own already-H/V-locked opposite
          // sides makes it over constrained"): `LineDistanceConstraint`
          // alone (py-slvs `addPointLineDistance`) only pins one line's own
          // perpendicular distance to the other - it doesn't constrain
          // rotation, so the two lines could otherwise rotate out of
          // parallel while staying numerically valid, and genuinely locking
          // them parallel needs a real `ParallelConstraint` alongside it.
          // But the two Lines might already be forced parallel some other
          // way (opposite sides of a rectangle, both Horizontal/Vertical; a
          // Slot's own Tangent+EqualRadius chain; an explicit user-added
          // Parallel/Collinear; ...) - blindly adding a second, now-
          // redundant Parallel on top of an already-fully-determined pair
          // produces exactly the kind of stacked redundancy py-slvs's own
          // rank-deficiency handling can't always certify (a rectangle's
          // own diagonal-tying AtMidpoint constraint in particular blocks
          // both of solve_sketch's own redundancy-rescue overrides - see
          // that function's own doc comments). Rather than trying to
          // enumerate every possible already-parallel pattern, this tries
          // adding the Parallel constraint and asks the solver directly: if
          // the resulting solve doesn't converge, the Lines were already
          // locked parallel some other way and the addition was redundant -
          // drop it and fall back to the distance alone, still fully
          // correct since the parallelism is still enforced by whatever
          // already enforced it. When it IS kept, its own separate
          // [_pushUndo] entry mirrors this codebase's established pattern
          // for a single user action that creates more than one backend
          // object (e.g. materializing a midpoint Point then a constraint
          // on it, elsewhere in this file) - two backend objects, two
          // separate undo-stack pushes, popped one undo-press at a time.
          //
          // Part 4c of docs/bug-report-2026-12-03-sketch-dof-plan.md: the backend now refuses a Parallel the sketch already implies (part 4a), so
          // it is made only when it is not refused; a refused one is dropped without a word. The rectangle of report 1 (both lines Horizontal)
          // used to keep a redundant Parallel here, which converged (so the take-back below never saw it) and left the count one short.
          final parallel = await _unlessImplied(_api.createParallelConstraint(_sketchId!, target.lineAId!, target.lineBId!));
          if (parallel != null) {
            await _solveAndTrackDof();
            if (_lastSolveConverged) {
              _pushUndo(() async => _api.deleteConstraint(_sketchId!, parallel.id));
            } else {
              await _api.deleteConstraint(_sketchId!, parallel.id);
              solved = false;
            }
          }
        }
        if (!solved) await _solveAndTrackDof();
        _keepDroppedPlacement(constraintId, target, droppedPlacement);
        _ghosts = [];
        _dimensionSelection.clear();
        _activeGhostKey = null;
        _frozenPlacement = null;
      });
      return;
    }

    final pointAId = target.pointAId!;
    final pointBId = target.pointBId!;
    final distanceValue = target.kind == GhostKind.diameter ? value / 2 : value;
    // Prompt B item B3: a horizontal/vertical dimension must keep its H/V
    // nature after solve, not degrade into a plain linear distance - see
    // SketchApiClient.createDistanceConstraint's doc comment.
    final orientation = switch (target.kind) {
      GhostKind.horizontal => 'horizontal',
      GhostKind.vertical => 'vertical',
      _ => 'linear',
    };

    await runGuarded(() async {
      final existing = _findDistanceConstraint(pointAId, pointBId, orientation: orientation);
      // See [autoFitRequestToken]'s own doc comment - must be read before
      // any mutation below, since confirming this value is what would make
      // it no longer "first" (a mismatched-orientation replace below
      // deletes and recreates a constraint, but never a *length* one, so
      // it can't itself change this read's answer).
      final isFirstDimension = _isFirstDimension(existing?.id ?? '');
      final String constraintId;
      var solved = false;
      if (existing != null) {
        constraintId = existing.id;
        final oldValue = existing.distance;
        await _api.updateConstraintValue(_sketchId!, existing.id, distanceValue);
        _pushUndo(() async => _api.updateConstraintValue(_sketchId!, existing.id, oldValue));
      } else {
        // Bug-fix round: a DistanceConstraint between these two points
        // *does* already exist, just with a different orientation (e.g. the
        // user first placed a linear dimension here, and is now placing a
        // horizontal one instead) - replace it outright rather than
        // creating a second, conflicting DistanceConstraint alongside it
        // (having both a linear and a horizontal constraint on the same
        // pair simultaneously over-constrains them).
        //
        // On-device feedback ("adding a horizontal dimension between two
        // points that already had a vertical dimension made the first one
        // disappear"): this used to replace *any* differently-oriented
        // constraint on the pair, not just a generic 'linear' one - but
        // vertical and horizontal are complementary, not conflicting (one
        // pins the Y separation, the other the X separation; together they
        // fully constrain the pair's relative position, same as two
        // ordinary dimensions on perpendicular axes always would) - only a
        // 'linear' constraint (which pins the same overall distance a more
        // specific orientation would) is genuinely superseded here.
        final mismatched = _findDistanceConstraint(pointAId, pointBId);
        // Read before the delete below. Putting the linear one back carries its number: it keeps its name and, as a re-make of what was
        // there, is not checked for redundancy (part 4a). Without a known number it is checked, and a refusal then means the sketch already
        // implies it: nothing to put back.
        final mismatchedNumber = mismatched == null ? null : _api.numberOf(mismatched.id);
        Future<void> recreateMismatched() async {
          await _unlessImplied(_api.createDistanceConstraint(
            _sketchId!,
            mismatched!.pointAId,
            mismatched.pointBId,
            mismatched.distance,
            number: mismatchedNumber,
            orientation: mismatched.orientation,
            provisional: mismatched.provisional,
          ));
        }

        final replaces = mismatched != null && mismatched.orientation == 'linear';
        if (replaces) await _api.deleteConstraint(_sketchId!, mismatched.id);
        final ConstraintDto constraint;
        try {
          constraint = await _api.createDistanceConstraint(
            _sketchId!,
            pointAId,
            pointBId,
            distanceValue,
            orientation: orientation,
          );
        } on ApiException {
          // A refused dimension (part 4a), or any other failure, puts back the linear one it would have replaced. The solve reads the
          // constraints again, so the local copy has the re-made one (a new id) and not the deleted one. A failure while putting it back
          // is not shown: the create's own error is what the user needs (a refusal cancels the ghost in confirmGhostValue).
          if (replaces) {
            try {
              await recreateMismatched();
              await _solveAndTrackDof();
            } catch (_) {}
          }
          rethrow;
        }
        constraintId = constraint.id;
        // A refused dimension takes the linear one it would have replaced back with it.
        if (!await _solveKeeping([constraint.id], what: 'dimension', restore: replaces ? recreateMismatched : null)) return;
        solved = true;
        if (replaces) _pushUndo(recreateMismatched);
        _pushUndo(() async => _api.deleteConstraint(_sketchId!, constraint.id));
      }
      if (target.kind == GhostKind.radius || target.kind == GhostKind.diameter) {
        // Saved with the dimension (F4, decision 10): a reload keeps the diameter the user asked for.
        _chooseShow(constraintId, target.kind == GhostKind.diameter ? 'diameter' : 'radius');
      }
      // On-device feedback (bug fix): used to only solve in the new-
      // constraint branch above (the angle/lineDistance branches earlier in
      // this method already solve unconditionally) - re-confirming an
      // *existing* dimension left dof/isFullyConstrained stale exactly the
      // way [setLineLength]/[updateSelectedConstraintValue]'s matching
      // fixes describe.
      if (!solved) await _solveAndTrackDof();
      if (isFirstDimension) autoFitRequestToken++;
      _keepDroppedPlacement(constraintId, target, droppedPlacement);
      _ghosts = [];
      _dimensionSelection.clear();
      _activeGhostKey = null;
      _frozenPlacement = null;
    });
  }

  /// [confirmGhostValue]'s cancel for a refused dimension: the ghost and its value editor go; [dimensionSelection] (what was picked) stays.
  void _cancelRefusedGhost() {
    _ghosts = [];
    _activeGhostKey = null;
    _pendingKey = null;
    _frozenPlacement = null;
    _frozenTypedTemplate = null;
    _tappedAngleGhost = null;
  }

  /// Stage 15 item 5 (repointed by Stage 16 item 7): whether [type] is both
  /// offered for the current [selectionSet] shape *and* actually wired to
  /// the backend, per [availableConstraintOptions]' selection-set table -
  /// delegating to that getter (rather than re-deriving the same shape
  /// logic here) keeps the two impossible to disagree, e.g. two selected
  /// Lines can never satisfy Coincident's "Point and/or Line" row just
  /// because Lines also happen to match that row's kind check, since
  /// [availableConstraintOptions] already returns its Parallel/
  /// Perpendicular/EqualLength/Collinear row first for that exact shape and
  /// never reaches the Coincident row at all.
  bool canApplyConstraint(ConstraintOptionType type) {
    return availableConstraintOptions.any((option) => option.type == type && option.wired);
  }

  /// Shared by the five methods below: clears [selectionSet] and closes the
  /// flyout on success, same as [addVerticalConstraint]/[addHorizontalConstraint]
  /// - solver errors surface via the existing [_runGuarded]/[errorMessage]
  /// path, nothing new there.
  ///
  /// On-device feedback: Equal/Collinear now also reach here with more than
  /// 2 Lines selected (see [availableConstraintOptions]'s `sel.length > 2`
  /// branch) - for N &gt; 2, chains N-1 pairwise constraints against the
  /// first selected Line rather than the single [create] call a 2-selection
  /// makes, which is how "all these lines are equal/collinear" is expressed
  /// with only the existing binary constraint types (no N-ary backend type
  /// needed). All of them undo together as one step.
  Future<void> _createSelectionSetConstraint(
    Future<ConstraintDto> Function(String sketchId, String idA, String idB) create,
  ) async {
    if (_selectionSet.length < 2 || _busy || _sketchId == null) return;
    final referenceId = _selectionSet[0].id;
    final targetIds = _selectionSet.skip(1).map((s) => s.id).toList();
    await _runGuarded(() async {
      final created = await _createSkippingImplied([for (final targetId in targetIds) () => create(_sketchId!, referenceId, targetId)]);
      if (!await _solveKeeping([for (final c in created) c.id])) return;
      _pushUndo(() async {
        for (final constraint in created.reversed) {
          await _api.deleteConstraint(_sketchId!, constraint.id);
        }
      });
      _selectionSet.clear();
      _ribbonVisible = false;
    });
  }

  Future<void> addCoincidentConstraint() async {
    if (!canApplyConstraint(ConstraintOptionType.coincident)) return;
    await _createSelectionSetConstraint(_api.createCoincidentConstraint);
  }

  /// Ties two selected Circles' centres together - see
  /// [SketchApiClient.createConcentricConstraint].
  Future<void> addConcentricConstraint() async {
    if (!canApplyConstraint(ConstraintOptionType.concentric)) return;
    await _createSelectionSetConstraint(_api.createConcentricConstraint);
  }

  /// Ties two selected Circles' radii together - see
  /// [SketchApiClient.createEqualRadiusConstraint].
  Future<void> addEqualRadiusConstraint() async {
    if (!canApplyConstraint(ConstraintOptionType.equalRadius)) return;
    await _createSelectionSetConstraint(_api.createEqualRadiusConstraint);
  }

  /// Like [_createSelectionSetConstraint], but for a constraint type whose
  /// two arguments have fixed, non-interchangeable roles - a Point plus a
  /// Line/Circle/Arc - rather than being symmetric. The pair must be
  /// resolved by *kind*, not by click order (the user may select either
  /// one first), unlike every `_createSelectionSetConstraint` caller above,
  /// where "first selected" being treated as `point_a`/`line1` is
  /// arbitrary but harmless either way.
  Future<void> _createPointAndEntityConstraint(
    bool Function(SelectionKind) isEntityKind,
    Future<ConstraintDto> Function(String sketchId, String pointId, String entityId) create,
  ) async {
    if (_selectionSet.length != 2 || _busy || _sketchId == null) return;
    final pointSel = _selectionSet.where((s) => s.kind == SelectionKind.point);
    final entitySel = _selectionSet.where((s) => isEntityKind(s.kind));
    if (pointSel.length != 1 || entitySel.length != 1) return;
    final pointId = pointSel.first.id;
    final entityId = entitySel.first.id;
    await _runGuarded(() async {
      final constraint = await create(_sketchId!, pointId, entityId);
      if (!await _solveKeeping([constraint.id])) return;
      _pushUndo(() async => _api.deleteConstraint(_sketchId!, constraint.id));
      _selectionSet.clear();
      _ribbonVisible = false;
    });
  }

  /// The "Line" half of "point coincident to line/curve" - see
  /// [SketchApiClient.createPointOnLineConstraint].
  Future<void> addPointOnLineConstraint() async {
    if (!canApplyConstraint(ConstraintOptionType.pointOnLine)) return;
    await _createPointAndEntityConstraint(
      (kind) => kind == SelectionKind.line,
      _api.createPointOnLineConstraint,
    );
  }

  /// The curved-entity half of "point coincident to line/curve" (Circle/Arc
  /// only) - see [SketchApiClient.createPointOnCircleConstraint].
  Future<void> addPointOnCircleConstraint() async {
    if (!canApplyConstraint(ConstraintOptionType.pointOnCircle)) return;
    await _createPointAndEntityConstraint(
      (kind) => kind == SelectionKind.circle || kind == SelectionKind.arc,
      _api.createPointOnCircleConstraint,
    );
  }

  /// The ellipse half of "point coincident to line/curve" - see
  /// [SketchApiClient.createPointOnEllipseConstraint].
  Future<void> addPointOnEllipseConstraint() async {
    if (!canApplyConstraint(ConstraintOptionType.pointOnEllipse)) return;
    await _createPointAndEntityConstraint(
      (kind) => kind == SelectionKind.ellipse,
      _api.createPointOnEllipseConstraint,
    );
  }

  /// The "Line + Circle/Arc" half of Tangent - order-agnostic (the user may
  /// select either one first), same shape [_createPointAndEntityConstraint]
  /// already uses for an analogous kind-not-click-order pairing, just with
  /// [SketchApiClient.createTangentConstraint]'s own fixed circleOrArcId-
  /// then-lineId argument order.
  Future<void> _createLineTangentConstraint() async {
    if (_selectionSet.length != 2 || _busy || _sketchId == null) return;
    final lineSel = _selectionSet.where((s) => s.kind == SelectionKind.line);
    final curveSel =
        _selectionSet.where((s) => s.kind == SelectionKind.circle || s.kind == SelectionKind.arc);
    if (lineSel.length != 1 || curveSel.length != 1) return;
    final lineId = lineSel.first.id;
    final curveId = curveSel.first.id;
    await _runGuarded(() async {
      final constraint = await _api.createTangentConstraint(_sketchId!, curveId, lineId);
      if (!await _solveKeeping([constraint.id])) return;
      _pushUndo(() async => _api.deleteConstraint(_sketchId!, constraint.id));
      _selectionSet.clear();
      _ribbonVisible = false;
    });
  }

  /// The "two Arcs sharing an endpoint" half of Tangent - see
  /// [_sharedArcEndpoint]/[SketchApiClient.createCurveTangentConstraint].
  Future<void> _createCurveTangentConstraint() async {
    if (_selectionSet.length != 2 || _busy || _sketchId == null) return;
    final a = _selectionSet[0];
    final b = _selectionSet[1];
    if (a.kind != SelectionKind.arc || b.kind != SelectionKind.arc) return;
    final shared = _sharedArcEndpoint(a.id, b.id);
    if (shared == null) return;
    await _runGuarded(() async {
      final constraint = await _api.createCurveTangentConstraint(_sketchId!, a.id, b.id, shared);
      if (!await _solveKeeping([constraint.id])) return;
      _pushUndo(() async => _api.deleteConstraint(_sketchId!, constraint.id));
      _selectionSet.clear();
      _ribbonVisible = false;
    });
  }

  /// Dispatches Tangent's own two backend shapes based on the current
  /// selection - see [availableConstraintOptions]'s own doc comments for
  /// exactly which two selection combinations this button is ever offered
  /// for (a Line + Circle/Arc pair, or two Arcs sharing an endpoint).
  Future<void> addTangentConstraint() async {
    if (!canApplyConstraint(ConstraintOptionType.tangent)) return;
    if (_selectionSet.length == 2 &&
        _selectionSet[0].kind == SelectionKind.arc &&
        _selectionSet[1].kind == SelectionKind.arc) {
      await _createCurveTangentConstraint();
      return;
    }
    await _createLineTangentConstraint();
  }

  Future<void> addParallelConstraint() async {
    if (!canApplyConstraint(ConstraintOptionType.parallel)) return;
    await _createSelectionSetConstraint(_api.createParallelConstraint);
  }

  Future<void> addPerpendicularConstraint() async {
    if (!canApplyConstraint(ConstraintOptionType.perpendicular)) return;
    await _createSelectionSetConstraint(_api.createPerpendicularConstraint);
  }

  Future<void> addEqualLengthConstraint() async {
    if (!canApplyConstraint(ConstraintOptionType.equalLength)) return;
    await _createSelectionSetConstraint(_api.createEqualLengthConstraint);
  }

  Future<void> addCollinearConstraint() async {
    if (!canApplyConstraint(ConstraintOptionType.collinear)) return;
    await _createSelectionSetConstraint(_api.createCollinearConstraint);
  }

  Future<void> ensureSketch() async {
    if (_sketchId != null) return;
    await _runGuarded(() async {
      final sketch = await _api.createSketch(plane: 'XY');
      _adoptSketchDto(sketch);
    });
  }

  /// Initializes this controller from an already-created Sketch (e.g. one
  /// wrapped by a SketchFeature via the document API) instead of creating a
  /// brand-new one. Unlike [ensureSketch], the adopted Sketch may already
  /// have real content from a previous editing session, so this also loads
  /// every existing Point/Line/Circle - re-entering a Sketch must reflect
  /// what the backend actually has, not start from an empty canvas.
  ///
  /// Sketcher-roadmap Phase 4.3 v1: [partId]/[sketchFeatureId] (both null
  /// unless this Sketch was opened from [PartScreen] - see
  /// `SketchScreen.documentPartId`/`sketchFeatureId`'s own doc comment) are
  /// only ever needed for [pickReferenceGhostVertex]'s materialize-a-Body-
  /// vertex call, which only makes sense for a Sketch that actually belongs
  /// to a Part with Bodies to reference in the first place.
  Future<void> adoptSketch(String sketchId, {String? partId, String? sketchFeatureId}) async {
    if (_sketchId != null) return;
    _documentPartId = partId;
    _documentSketchFeatureId = sketchFeatureId;
    await _runGuarded(() async {
      final sketch = await _api.getSketch(sketchId);
      _adoptSketchDto(sketch);
      await _loadExistingContent(sketchId);
    });
    await refreshReferenceStatuses();
  }

  /// W1: the sketch's linked offsets; none from a backend older than the route (it answers 404 or 405), so a sketch still opens there.
  Future<List<OffsetGroupDto>> _listOffsetGroupsOrNone(String sketchId) async {
    try {
      return await _api.listOffsetGroups(sketchId);
    } on ApiException catch (e) {
      if (e.statusCode == 404 || e.statusCode == 405) return const [];
      rethrow;
    }
  }

  Future<void> _loadExistingContent(String sketchId) async {
    _referenceIds.clear();
    _referenceDimensions = await _api.listReferenceDimensions(sketchId);
    _setOffsetGroups(await _listOffsetGroupsOrNone(sketchId));
    for (final point in await _api.listPoints(sketchId)) {
      points[point.id] = SketchPointView(id: point.id, x: point.x, y: point.y);
      if (point.isLocked) _lockedPointIds.add(point.id);
      if (point.isReference) _referenceIds.add(point.id);
    }
    for (final line in await _api.listLines(sketchId)) {
      if (line.isReference) _referenceIds.add(line.id);
      lines[line.id] = SketchLineView(
        id: line.id,
        startPointId: line.startPointId,
        endPointId: line.endPointId,
        construction: line.construction,
      );
    }
    for (final circle in await _api.listCircles(sketchId)) {
      if (circle.isReference) _referenceIds.add(circle.id);
      _noteStructural(circle.id, circle.structuralConstraintIds);
      circles[circle.id] = SketchCircleView(
        id: circle.id,
        centerPointId: circle.centerPointId,
        radiusPointId: circle.radiusPointId,
        construction: circle.construction,
        cardinalPointIds: circle.cardinalPointIds,
      );
    }
    for (final arc in await _api.listArcs(sketchId)) {
      if (arc.isReference) _referenceIds.add(arc.id);
      _noteStructural(arc.id, arc.structuralConstraintIds);
      arcs[arc.id] = SketchArcView(
        id: arc.id,
        centerPointId: arc.centerPointId,
        startPointId: arc.startPointId,
        endPointId: arc.endPointId,
        construction: arc.construction,
      );
    }
    for (final ellipse in await _api.listEllipses(sketchId)) {
      if (ellipse.isReference) _referenceIds.add(ellipse.id);
      _noteStructural(ellipse.id, ellipse.structuralConstraintIds);
      ellipses[ellipse.id] = SketchEllipseView(
        id: ellipse.id,
        centerPointId: ellipse.centerPointId,
        majorPointId: ellipse.majorPointId,
        majorPointNegId: ellipse.majorPointNegId,
        minorPointId: ellipse.minorPointId,
        minorPointNegId: ellipse.minorPointNegId,
        majorAxisLineId: ellipse.majorAxisLineId,
        minorAxisLineId: ellipse.minorAxisLineId,
        minorRadius: ellipse.minorRadius,
        construction: ellipse.construction,
      );
    }
    for (final ellipseArc in await _api.listEllipseArcs(sketchId)) {
      if (ellipseArc.isReference) _referenceIds.add(ellipseArc.id);
      _noteStructural(ellipseArc.id, ellipseArc.structuralConstraintIds);
      ellipseArcs[ellipseArc.id] = SketchEllipseArcView(
        id: ellipseArc.id,
        centerPointId: ellipseArc.centerPointId,
        majorPointId: ellipseArc.majorPointId,
        minorPointId: ellipseArc.minorPointId,
        startPointId: ellipseArc.startPointId,
        endPointId: ellipseArc.endPointId,
        majorAxisLineId: ellipseArc.majorAxisLineId,
        minorAxisLineId: ellipseArc.minorAxisLineId,
        minorRadius: ellipseArc.minorRadius,
        construction: ellipseArc.construction,
      );
    }
    for (final polygon in await _api.listPolygons(sketchId)) {
      polygons[polygon.id] = SketchPolygonView(
        id: polygon.id,
        centerPointId: polygon.centerPointId,
        vertexPointIds: polygon.vertexPointIds,
        lineIds: polygon.lineIds,
        radialLineIds: polygon.radialLineIds,
        sides: polygon.sides,
        construction: polygon.construction,
        circumscribedCircleId: polygon.circumscribedCircleId,
        inscribedCircleId: polygon.inscribedCircleId,
        structuralConstraintIds: polygon.structuralConstraintIds.toSet(),
      );
    }
    for (final slot in await _api.listSlots(sketchId)) {
      _noteStructural(slot.id, slot.structuralConstraintIds);
      slots[slot.id] = SketchSlotView(
        id: slot.id,
        center1PointId: slot.center1PointId,
        center2PointId: slot.center2PointId,
        centerlineId: slot.centerlineId,
        arc1Id: slot.arc1Id,
        arc2Id: slot.arc2Id,
        line1Id: slot.line1Id,
        line2Id: slot.line2Id,
        aPointId: slot.aPointId,
        bPointId: slot.bPointId,
        cPointId: slot.cPointId,
        dPointId: slot.dPointId,
        construction: slot.construction,
        chord1Id: slot.chord1Id,
        chord2Id: slot.chord2Id,
      );
    }
    for (final rectangle in await _api.listRectangles(sketchId)) {
      _noteStructural(rectangle.id, rectangle.structuralConstraintIds);
      rectangles[rectangle.id] = SketchRectangleView(
        id: rectangle.id,
        cornerPointIds: rectangle.cornerPointIds,
        lineIds: rectangle.lineIds,
        axisAligned: rectangle.axisAligned,
        centerPointId: rectangle.centerPointId,
        diagonalLineId: rectangle.diagonalLineId,
        diagonal2LineId: rectangle.diagonal2LineId,
        construction: rectangle.construction,
      );
    }
    for (final spline in await _api.listSplines(sketchId)) {
      if (spline.isReference) _referenceIds.add(spline.id);
      splines[spline.id] = SketchSplineView(
        id: spline.id,
        throughPointIds: spline.throughPointIds,
        controlPointIds: spline.controlPointIds,
        construction: spline.construction,
      );
    }
    for (final text in await _api.listTexts(sketchId)) {
      texts[text.id] = SketchTextView.fromDto(text);
    }
    final fetchedConstraints = await _api.listConstraints(sketchId);
    for (final constraint in fetchedConstraints) {
      constraints[constraint.id] = constraint;
    }
    _absorbLabelPlacements(fetchedConstraints);
    _absorbShows(fetchedConstraints);
    // Sketcher-roadmap Phase 7 (2D Pattern/Mirror): fetched alongside every
    // other entity collection above, so a re-entered Sketch continues to
    // show a previously-created instance's own derived ghosts (see
    // [patternMirrorGhosts]) instead of only ever appearing for the
    // session that created it.
    for (final instance in await _api.listPatternInstances(sketchId)) {
      patternInstances[instance.id] = _patternInstanceViewFromDto(instance);
    }
    for (final instance in await _api.listMirrorInstances(sketchId)) {
      mirrorInstances[instance.id] = SketchMirrorInstanceView(
        id: instance.id,
        sourceEntityIds: instance.sourceEntityIds,
        mirrorLineId: instance.mirrorLineId,
      );
    }
    // Fetched after every other collection above (so a Text's own anchor
    // Point is already in [points] to compute anchor-relative offsets
    // against - see [_refreshTextPreview]) and concurrently, since these
    // are independent network calls with nothing left to sequence against
    // each other.
    await Future.wait([for (final id in texts.keys) _refreshTextPreview(id)]);
  }

  /// [preview] as offsets from [anchor], where the server placed it.
  SketchTextOutline _textOutlineFrom(TextPreviewDto preview, SketchPointView anchor) => SketchTextOutline(
        contours: [for (final contour in preview.contours) SketchTextContourOffsets(outer: contour.outer, holes: contour.holes)],
        box: preview.box,
      ).map((p) => (p.$1 - anchor.x, p.$2 - anchor.y));

  /// Caches [dto], a Text just written, with its outline as the server now lays it out.
  Future<void> _putText(TextDto dto) async {
    // Until that arrives the bar's preview of these very fields, or else the old letters, stay drawn.
    final shown = _textDraftId == dto.id && dto.fields == _textDraftOutlineFields ? _textDraftOutline : texts[dto.id]?.outline;
    texts[dto.id] = SketchTextView.fromDto(dto, outline: shown);
    await _refreshTextPreview(dto.id);
  }

  /// Fetches [textId]'s outline and box from the server. A no-op if the Text or its anchor Point isn't (yet) known locally - a
  /// stale/in-flight call racing a local delete.
  Future<void> _refreshTextPreview(String textId) async {
    if (_sketchId == null) return;
    final anchor = points[texts[textId]?.anchorPointId];
    if (anchor == null) return;
    final preview = await _api.getTextPreview(_sketchId!, textId);
    final text = texts[textId];
    if (text == null) return;
    texts[textId] = text.copyWith(outline: _textOutlineFrom(preview, anchor));
    notifyListeners();
  }

  /// Re-fetches every Constraint from the backend - called after anything
  /// that can create/update one server-side, so [constraints] stays current
  /// within the same session without a full [adoptSketch] re-entry.
  Future<void> _refreshConstraints() async {
    if (_sketchId == null) return;
    final fetched = await _api.listConstraints(_sketchId!);
    constraints.clear();
    for (final constraint in fetched) {
      constraints[constraint.id] = constraint;
    }
    _absorbLabelPlacements(fetched);
    _absorbShows(fetched);
  }

  void _adoptSketchDto(SketchDto sketch) {
    _sketchId = sketch.id;
    _originPointId = sketch.originPointId;
    _worldAxisLines
      ..clear()
      ..addAll(sketch.worldAxisLines);
    _plane = sketch.plane;
    _flip = sketch.flip;
    _rotationQuarterTurns = sketch.rotationQuarterTurns;
    points[sketch.originPointId] = SketchPointView(id: sketch.originPointId, x: 0, y: 0);
  }

  /// Touch input: relative movement, scaled by [touchSensitivity] and the
  /// current [zoom] level so that dragging across the same fraction of the
  /// visible canvas covers roughly the same fraction of visible sketch-space
  /// regardless of zoom - zoomed out (zoom < 1) means more sketch-space is
  /// visible per pixel, so the same drag should move the cursor further,
  /// and vice versa zoomed in. The cursor's absolute position persists
  /// across separate touches - this only ever adds a delta. Trackpad-style:
  /// a tap always commits at wherever this cursor currently sits (see
  /// [SketchController.handleCanvasTap]), not at the tap's own location.
  ///
  /// Never itself clamped/snapped/reset - a cursor that drifts off-canvas
  /// (see [isCursorVisible]) simply keeps going, and simply disappears from
  /// the crosshair painting, exactly like every other cursor-movement path
  /// in this class, which stays purely in sketch-space and is otherwise
  /// unaffected by pan/zoom.
  ///
  /// Bug-fix round 2: this used to check [isCursorVisible] itself and, if
  /// already off-canvas, reset to centre right here - but that ran on
  /// *every* relative-move event, not just the start of a new gesture. A
  /// fast drag toward an edge can overshoot past canvas bounds for a single
  /// frame before RTS edge-pan's own ticker (which runs independently of
  /// pointer events, see sketch_canvas.dart's `_onEdgePanTick`) has a
  /// chance to compensate - that was enough to trip the reset on the very
  /// next move event of the *same* continuing drag, which is what caused
  /// the reported "keeps jumping to the middle" during active RTS panning.
  /// The reset-to-centre-if-hidden behaviour now lives in
  /// [resetCursorToCentreIfHidden] instead, called only once, at the start
  /// of a brand new touch gesture (see sketch_canvas.dart's
  /// `_handlePointerDown`) - never mid-drag.
  void moveCursorRelative(double dxPixels, double dyPixels, double zoom) {
    final scale = touchSensitivity / zoom;
    cursorX += dxPixels * scale;
    cursorY -= dyPixels * scale; // screen y is down; sketch y is up.
    _trackArcSweep();
    _trackEllipseArcSweep();
    _updateShapeCenterReveal();
    notifyListeners();
  }

  /// Mouse input: absolute, 1:1 with device position - drives the crosshair
  /// preview ahead of a click. Always on-canvas already (pointer events only
  /// fire within the canvas's own hit-test area), so - unlike
  /// [moveCursorRelative] - there is never a stale/off-canvas position to
  /// reconcile here.
  void moveCursorAbsoluteScreen(Offset screenPosition, ViewTransform transform) {
    final coord = transform.screenToSketch(screenPosition.dx, screenPosition.dy);
    cursorX = coord.x;
    cursorY = coord.y;
    reportPixelsPerUnit(transform.pixelsPerUnit);
    _trackArcSweep();
    _trackEllipseArcSweep();
    _updateShapeCenterReveal();
    notifyListeners();
  }

  /// P17: the 3D-embedded sketcher's own cursor-movement entry point -
  /// unlike [moveCursorAbsoluteScreen]/[moveCursorRelative], the caller
  /// (`PartViewport`'s draw-cursor raycast, converted via
  /// [worldPointToSketch] in `sketch_screen.dart`) has already resolved a
  /// real sketch-space point, so there's no screen-to-sketch conversion left
  /// to do here - just the same [_trackArcSweep]/[notifyListeners] tail
  /// every other cursor-movement entry point already shares.
  void moveCursorToSketchPoint(double sketchX, double sketchY, {double? pixelsPerUnit}) {
    cursorX = sketchX;
    cursorY = sketchY;
    if (pixelsPerUnit != null) reportPixelsPerUnit(pixelsPerUnit);
    _trackArcSweep();
    _trackEllipseArcSweep();
    _updateShapeCenterReveal();
    notifyListeners();
  }

  /// Whether the cursor's current on-screen position - under [transform] -
  /// falls within [canvasSize], per [clampCursorToCanvas]. The cursor's own
  /// sketch-space position is never itself touched by panning or zooming
  /// (see this class's/[SketchCanvas]'s doc comments), so a pan/zoom that
  /// moves the view out from under a stationary cursor is exactly what
  /// makes this false - the sketch canvas's crosshair painting hides the
  /// cursor entirely in that case, and [moveCursorRelative] uses this to
  /// reset to centre on the next drag rather than resuming from off-canvas.
  bool isCursorVisible(Size canvasSize, ViewTransform transform) {
    final screen = transform.sketchToScreen(cursorX, cursorY);
    return clampCursorToCanvas(screen, canvasSize) == screen;
  }

  /// Bug-fix round 2: resets the cursor to canvas centre if - and only if -
  /// it's currently off-canvas (see [isCursorVisible]), implementing "the
  /// cursor reappears at centre the next time you interact with it".
  /// Deliberately called only once per gesture, from the very start of a
  /// brand new single-finger touch (see sketch_canvas.dart's
  /// `_handlePointerDown`) - never from [moveCursorRelative] itself (which
  /// runs on every move event of an already-in-progress drag) - see that
  /// method's doc comment for the bug this ordering fixes.
  void resetCursorToCentreIfHidden(Size canvasSize, ViewTransform transform) {
    if (isCursorVisible(canvasSize, transform)) return;
    final centre = transform.screenToSketch(canvasSize.width / 2, canvasSize.height / 2);
    cursorX = centre.x;
    cursorY = centre.y;
    notifyListeners();
  }

  /// [SketchMode.draw]'s tap handling - dispatches by [activeTool] and then
  /// by that tool's construction method ([lineConstructionMethod]/
  /// [circleConstructionMethod]). [cursorX]/[cursorY] have already been set
  /// to the tapped location by [handleCanvasTap] before this runs, so every
  /// snap/point-coincidence check in the methods below (which all read
  /// those fields) applies unchanged regardless of which method is active.
  Future<void> _handleDrawTap() async {
    if (_busy || _sketchId == null) return;

    // The tap lands where the ghost shows it: lined up with other Points (see [_genericAlignment]).
    final (alignedX, alignedY, _) = _genericAlignment();
    cursorX = alignedX;
    cursorY = alignedY;

    if (_activeTool == SketchTool.point) {
      await _clickPointTool();
      return;
    }

    if (_activeTool == SketchTool.circle) {
      switch (_circleMethod) {
        case CircleConstructionMethod.centerRadius:
          await _clickCircleTool();
        case CircleConstructionMethod.threePoint:
          await _clickThreePointCircleTool();
      }
      return;
    }

    if (_activeTool == SketchTool.rectangle) {
      switch (_rectangleMethod) {
        case RectangleConstructionMethod.twoCorner:
          await _clickTwoCornerRectangleTool();
        case RectangleConstructionMethod.centreCorner:
          await _clickCentreCornerRectangleTool();
        case RectangleConstructionMethod.threePoint:
          await _clickThreePointRectangleTool();
      }
      return;
    }

    if (_activeTool == SketchTool.arc) {
      await _clickArcTool();
      return;
    }

    if (_activeTool == SketchTool.polygon) {
      await _clickPolygonTool();
      return;
    }

    if (_activeTool == SketchTool.slot) {
      await _clickSlotTool();
      return;
    }

    if (_activeTool == SketchTool.ellipse) {
      await _clickEllipseTool();
      return;
    }

    if (_activeTool == SketchTool.ellipseArc) {
      await _clickEllipseArcTool();
      return;
    }

    if (_activeTool == SketchTool.spline) {
      await _clickSplineTool();
      return;
    }

    if (_activeTool == SketchTool.text) {
      await _clickTextTool();
      return;
    }

    switch (_lineMethod) {
      case LineConstructionMethod.endToEnd:
        await _clickEndToEndLineTool();
      case LineConstructionMethod.midpoint:
        await _clickMidpointLineTool();
    }
  }

  /// Creates a CoincidentConstraint linking [pointId] to the nearest
  /// existing Point within [snapRadius] of ([x], [y]), if any - shared by
  /// every path that places a *computed/derived* Point (a rectangle's
  /// tracked centre, a 3-point circle's circumcenter-derived centre) rather
  /// than a Point the user tapped directly, so it still snaps onto nearby
  /// geometry (e.g. landing exactly on the sketch origin) the same way
  /// [_clickPointTool]'s directly-tapped placement already does. Bug-fix:
  /// these derived-point paths previously called [_api.createPoint]
  /// directly with no proximity check at all - confirmed on-device by
  /// placing a Rectangle's centre exactly on the origin and observing no
  /// constraint was created.
  Future<void> _autoCoincideIfNear(String pointId, double x, double y) async {
    final existingId = _existingPointIdNear(x, y, excludeId: pointId);
    if (existingId == null) return;
    final constraint = await _unlessImplied(_api.createCoincidentConstraint(_sketchId!, pointId, existingId));
    if (constraint == null) return;
    _pushUndo(() async => _api.deleteConstraint(_sketchId!, constraint.id));
    _autoCoincidentIndicatorPointId = pointId;
  }

  /// [SketchTool.point]: a single, self-terminating tap that places one
  /// Point. Still snaps onto a nearby Line's midpoint via
  /// [_materializeMidpoint] (same as every other placement path, through
  /// [_nearestLineMidpointId]) - but unlike [_pointIdAt]'s generic
  /// existing-Point reuse (appropriate for a Line/Circle/Rectangle's
  /// endpoint, which genuinely *is* the same geometry as whatever it
  /// shares), a standalone Point landing within [snapRadius] of an
  /// already-existing Point is deliberately kept distinct and linked by an
  /// auto-created [CoincidentConstraint] instead of being merged into the
  /// same Point id (Prompt B item B4) - this Point tool's whole purpose is
  /// placing an independently-addressable (and later independently
  /// draggable, re-constrainable) Point, so silently collapsing it into
  /// whatever it happens to land on would defeat that. If multiple
  /// existing Points are within range, the nearest one wins (see
  /// [_existingPointIdNear]).
  ///
  /// Bug fix (on-device feedback: "when I'm sketching and I drop a point
  /// on a line or on a circle I would expect an inferred constraint with
  /// line or curve to be applied"): dropping a standalone Point directly
  /// on an existing Line/Circle/Arc/Ellipse's curve - not on one of its
  /// own defining Points, which [_existingPointIdNear] already covers, and
  /// not at a Line's own midpoint, which [_nearestLineMidpointId] already
  /// covers - used to land a genuinely unconstrained Point there with no
  /// relationship to what it visually touched at all. Falls back to
  /// [_pointOnCurveTarget] (the same detection [_tangentOrPointOnCurveInference]
  /// uses for the Line tool's own endpoint) once neither of those two
  /// closer-priority snaps applies.
  Future<void> _clickPointTool() async {
    _selectionSet.clear();
    _ribbonVisible = false;
    await _runGuarded(() async {
      final midpointLineId = _nearestLineMidpointId(cursorX, cursorY, snapRadius);
      String pointId;
      if (midpointLineId != null) {
        pointId = await _materializeMidpoint(midpointLineId);
      } else {
        // Resolved *before* the new Point exists (not after, with an
        // exclude-self id, the way the old single existing-Point check
        // used to) - [_pointOnCurveTarget] goes through [_entityAt], which
        // has no exclude-id of its own, so checking after creation let the
        // brand new Point itself (sitting exactly at the query
        // coordinates) win [_entityAt]'s own Point-first pass ahead of the
        // Line/Circle/Arc/Ellipse curve it was actually dropped on - the
        // on-device bug this whole block fixes.
        final existingId = _existingPointIdNear(cursorX, cursorY);
        final onCurveTarget = existingId == null ? _pointOnCurveTarget(cursorX, cursorY) : null;

        final (placeX, placeY, _) = _placementTarget();
        final point = await _api.createPoint(_sketchId!, placeX, placeY);
        points[point.id] = SketchPointView(id: point.id, x: point.x, y: point.y);
        _pushUndo(() async {
          await _api.deletePoint(_sketchId!, point.id);
          points.remove(point.id);
        });
        pointId = point.id;

        if (existingId != null) {
          final constraint = await _unlessImplied(_api.createCoincidentConstraint(_sketchId!, pointId, existingId));
          if (constraint != null) {
            _pushConstraintUndo(constraint.id);
            _autoCoincidentIndicatorPointId = pointId;
          }
        } else if (onCurveTarget != null) {
          final (target, _, _) = onCurveTarget;
          final constraint = await _unlessImplied(_pointOnCurveConstraintFor(pointId, target));
          if (constraint != null) _pushConstraintUndo(constraint.id);
        }
      }
      // A midpoint-snapped or auto-coincident placement adds a new
      // Constraint, which a plain new Point never did before - solve and
      // refresh unconditionally, same as every other entity-placement
      // tool, so it's reflected immediately.
      await _solveKeeping(const []);
    });
  }

  /// [LineConstructionMethod.endToEnd]: the original chained placement - one
  /// tap starts the chain at a Point, every following tap creates a Line
  /// from the previous tap's Point to a new one (or closes the loop back
  /// onto the chain's start, see [isHoveringChainStart]), continuing until
  /// [finishChain] or a mode/tool switch ends it.
  Future<void> _clickEndToEndLineTool() async {
    if (!chainInProgress) {
      _selectionSet.clear();
      _ribbonVisible = false;
      await _runGuarded(() async {
        final (x, y, _) = _placementTarget();
        final pointId = await _pointIdAt(x, y);
        _chainStartPointId = pointId;
        _chainFirstPointId = pointId;
      });
      return;
    }

    final target = _lineEndTarget();
    if (target == null) return;
    final closingLoop = target.closing;

    // Session N (#7): tangent-arc continuation pre-empts the ordinary
    // straight-Line path entirely once toggled on and a genuine tangent
    // source applies - scoped to *not* closing the loop, since closing
    // needs the free end to land exactly on the chain's own fixed first
    // Point (see [isHoveringChainStart]), which the tangent-arc solve
    // has no way to target (it always uses the live cursor as its own
    // free point Q) - a deliberate scope limit for this pass, not a
    // bug: closing a loop with a tangent arc falls back to an ordinary
    // straight closing edge instead.
    if (_tangentArcModeEnabled && !closingLoop) {
      final continuation = _tangentArcContinuation(_chainStartPointId!, cursorX, cursorY);
      if (continuation != null) {
        await _commitTangentArcContinuation(continuation);
        return;
      }
    }

    // [target] is what the ghost shows: the first Point when closing (with Horizontal/Vertical if the closing edge is within the
    // snap angle), an existing Point, or a new Point at the snapped position with the inference it carries.
    final inference = target.inference;
    await _runGuarded(() async {
      final endPointId =
          closingLoop
              ? _chainFirstPointId!
              : await _pointIdAt(target.x, target.y, excludeId: _chainStartPointId, inferPointOnCurve: false);

      final line = await _api.createLine(_sketchId!, _chainStartPointId!, endPointId);
      lines[line.id] = SketchLineView(
        id: line.id,
        startPointId: line.startPointId,
        endPointId: line.endPointId,
        construction: line.construction,
      );
      _pushUndo(() async {
        await _api.deleteLine(_sketchId!, line.id);
        lines.remove(line.id);
      });
      await _applyLineInference(line.id, endPointId, inference);

      // One user action (this tap, now that the line is fully placed) = one
      // solve call - never on intermediate cursor movement.
      await _solveKeeping(const []);

      if (closingLoop) {
        _chainStartPointId = null;
        _chainFirstPointId = null;
      } else {
        _chainStartPointId = endPointId;
      }
    });
  }

  /// Session N (#7): commits the tangent-Arc [continuation]
  /// [_tangentArcContinuation] already computed - a new centre Point (the
  /// solved tangent-circle centre), a new end Point at the live cursor,
  /// and the Arc itself between the chain's current start and that new
  /// end, tied to [continuation]'s own source entity by whichever real
  /// Constraint applies (a plain [TangentConstraint] against a Line
  /// source, or the newer [CurveTangentConstraint] - "the shared Point is
  /// collinear with both Arcs' centres" - against an Arc source). Mirrors
  /// [_clickArcTool]'s own end-Point handling (a bare [_api.createPoint],
  /// no coincidence-check) rather than [_pointIdAtCursor]'s generic
  /// tap-to-place path - this end Point's position is solved geometry, not
  /// a raw tap, the same reasoning that method's own third tap already
  /// follows. Continues the chain from the new end Point afterward, same
  /// as an ordinary Line continuation - further taps draw another tangent
  /// Arc (if still toggled on and a source still applies) or an ordinary
  /// Line (once toggled off, or once continuing from a Point with no
  /// tangent source of its own - e.g. this Arc's own far end, which
  /// nothing yet connects on its *other* side).
  Future<void> _commitTangentArcContinuation(
    (SketchSelection, double, double, double, double) continuation,
  ) async {
    final (source, centerX, centerY, anchorX, anchorY) = continuation;
    final startId = _chainStartPointId!;
    await _runGuarded(() async {
      final center = await _api.createPoint(_sketchId!, centerX, centerY);
      points[center.id] = SketchPointView(id: center.id, x: center.x, y: center.y);
      _pushUndo(() async {
        await _api.deletePoint(_sketchId!, center.id);
        points.remove(center.id);
      });
      await _autoCoincideIfNear(center.id, center.x, center.y);

      final endPoint = await _api.createPoint(_sketchId!, cursorX, cursorY);
      points[endPoint.id] = SketchPointView(id: endPoint.id, x: endPoint.x, y: endPoint.y);
      _pushUndo(() async {
        await _api.deletePoint(_sketchId!, endPoint.id);
        points.remove(endPoint.id);
      });

      // The backend's Arc always sweeps counter-clockwise from its own
      // startPointId to endPointId (see the backend's app.sketch.models.Arc
      // docstring, and _clickArcTool's own identical swap) - pick whichever
      // of (anchor, new end) as (start, end) makes that sweep the shorter
      // one, the correct default for a smooth tangent continuation. Unlike
      // _clickArcTool's own live _arcSweepAccumulator (there is no
      // continuous cursor-sweep history for a closed-form tangent arc,
      // just the one commit), this reads the shorter-vs-longer choice
      // directly off the two endpoints' angles around the solved centre.
      final startAngle = math.atan2(anchorY - centerY, anchorX - centerX);
      final endAngleRaw = math.atan2(cursorY - centerY, cursorX - centerX);
      var sweep = endAngleRaw - startAngle;
      while (sweep <= -math.pi) {
        sweep += 2 * math.pi;
      }
      while (sweep > math.pi) {
        sweep -= 2 * math.pi;
      }
      final sweptClockwise = sweep < 0;
      final arcStartId = sweptClockwise ? endPoint.id : startId;
      final arcEndId = sweptClockwise ? startId : endPoint.id;

      final arc = await _api.createArc(_sketchId!, center.id, arcStartId, arcEndId);
      _noteStructural(arc.id, arc.structuralConstraintIds);
      arcs[arc.id] = SketchArcView(
        id: arc.id,
        centerPointId: arc.centerPointId,
        startPointId: arc.startPointId,
        endPointId: arc.endPointId,
        construction: arc.construction,
      );
      _pushUndo(() async {
        await _api.deleteArc(_sketchId!, arc.id);
        arcs.remove(arc.id);
      });

      final tangentConstraint = await _unlessImplied(source.kind == SelectionKind.line
          ? _api.createTangentConstraint(_sketchId!, arc.id, source.id)
          : _api.createCurveTangentConstraint(_sketchId!, arc.id, source.id, startId));
      if (tangentConstraint != null) _pushConstraintUndo(tangentConstraint.id);

      await _solveKeeping(const []);

      _chainStartPointId = endPoint.id;
    });
  }

  /// [LineConstructionMethod.midpoint]: the first tap picks the line's
  /// center (a construction aid only - never itself a real Point); the
  /// second tap places one end as a real Point, and the other end is a
  /// freshly created Point at that end's mirror image through the center.
  /// Self-terminating, like a Circle tap pair - there is no chaining under
  /// this method.
  Future<void> _clickMidpointLineTool() async {
    if (_midpointAnchorX == null) {
      _selectionSet.clear();
      _ribbonVisible = false;
      // Snap the centre onto an existing Point (the origin included) so the
      // line's midpoint can be constrained to it on the second tap.
      var snapId = _existingPointIdNear(cursorX, cursorY);
      if (snapId == null) {
        // Or onto another Line's midpoint (or a Slot cap apex / Text handle): materialize it so the
        // new line's midpoint can be tied to it like any other Point.
        final construction = _nearestConstructionSnapAt(cursorX, cursorY, snapRadius);
        if (construction != null) {
          await _runGuarded(() async {
            snapId = await construction.materialize();
          });
        }
      }
      final snapPoint = snapId != null ? points[snapId!] : null;
      _midpointAnchorPointId = snapId;
      _midpointAnchorX = snapPoint?.x ?? cursorX;
      _midpointAnchorY = snapPoint?.y ?? cursorY;
      notifyListeners();
      return;
    }

    final midX = _midpointAnchorX!;
    final midY = _midpointAnchorY!;
    final target = _resolveLineEnd(midX, midY);
    final inference = target.inference;
    await _runGuarded(() async {
      final endAId = await _pointIdAt(target.x, target.y, inferPointOnCurve: false);
      final endA = points[endAId]!;
      final mirrored = await _api.createPoint(_sketchId!, 2 * midX - endA.x, 2 * midY - endA.y);
      points[mirrored.id] = SketchPointView(id: mirrored.id, x: mirrored.x, y: mirrored.y);
      _pushUndo(() async {
        await _api.deletePoint(_sketchId!, mirrored.id);
        points.remove(mirrored.id);
      });

      final line = await _api.createLine(_sketchId!, endAId, mirrored.id);
      lines[line.id] = SketchLineView(
        id: line.id,
        startPointId: line.startPointId,
        endPointId: line.endPointId,
        construction: line.construction,
      );
      _pushUndo(() async {
        await _api.deleteLine(_sketchId!, line.id);
        lines.remove(line.id);
      });
      await _applyLineInference(line.id, endAId, inference);

      // Tie the line's midpoint to the Point the first tap snapped to. The
      // origin is never constrained directly: a fresh Point coincident with
      // it takes the at_midpoint constraint instead, as [_pointIdAt] does.
      final anchorId = _midpointAnchorPointId;
      if (anchorId != null && points.containsKey(anchorId) && anchorId != endAId) {
        final midpointPointId =
            anchorId == _originPointId ? await _createPointCoincidentWithExisting(anchorId) : anchorId;
        final midpointConstraint = await _unlessImplied(_api.createAtMidpointConstraint(_sketchId!, midpointPointId, line.id));
        if (midpointConstraint != null) {
          constraints[midpointConstraint.id] = midpointConstraint;
          _pushConstraintUndo(midpointConstraint.id, () async {
            await _api.deleteConstraint(_sketchId!, midpointConstraint.id);
            constraints.remove(midpointConstraint.id);
          });
        }
      }

      await _solveKeeping(const []);
      _midpointAnchorX = null;
      _midpointAnchorY = null;
      _midpointAnchorPointId = null;
    });
  }

  /// Session N: generalizes the old Phase 6.1 "adds the Horizontal/Vertical
  /// constraint the snap axis implies" helper to every
  /// [_combinedLineInference] kind - one real constraint against the
  /// just-placed [lineId]/[endPointId] ([endPointId] only matters for
  /// [LineInferenceKind.pointOnCurve], the only kind that constrains a
  /// Point rather than the Line itself), reusing exactly the same [_api]
  /// calls the flyout's own explicit-selection constraint buttons make
  /// ([addParallelConstraint]/[addPerpendicularConstraint]/
  /// [addPointOnLineConstraint] etc.) - just triggered by placement
  /// instead of a selection. Like the old H/V-only version, this creates
  /// the constraint against whatever position the real Point/Line already
  /// landed at (the raw cursor position - see [LineInference]'s own doc
  /// comment on [LineInference.snappedX]/[LineInference.snappedY] being
  /// ghost-only), relying on [_solveAndTrackDof] to pull it onto the
  /// constraint afterward, exactly as H/V always has. No-op when
  /// [inference] is null.
  /// Part 4b: an inferred relation the sketch already implies is refused by the backend and dropped here without a word ([_unlessImplied]).
  Future<void> _applyLineInference(String lineId, String endPointId, LineInference? inference) async {
    if (inference == null) return;
    final constraint = await _unlessImplied(switch (inference.kind) {
      LineInferenceKind.horizontal => _api.createHorizontalConstraint(_sketchId!, lineId),
      LineInferenceKind.vertical => _api.createVerticalConstraint(_sketchId!, lineId),
      LineInferenceKind.parallel => _api.createParallelConstraint(_sketchId!, inference.target!.id, lineId),
      LineInferenceKind.perpendicular => _api.createPerpendicularConstraint(_sketchId!, inference.target!.id, lineId),
      LineInferenceKind.tangent => _api.createTangentConstraint(_sketchId!, inference.target!.id, lineId),
      LineInferenceKind.pointOnCurve => _pointOnCurveConstraintFor(endPointId, inference.target!),
      LineInferenceKind.collinear => _api.createCollinearConstraint(_sketchId!, inference.target!.id, lineId),
    });
    if (constraint != null) _pushConstraintUndo(constraint.id);
  }

  /// The Line/Circle/Arc/Ellipse-specific `create*` call
  /// [LineInferenceKind.pointOnCurve] needs, dispatched on [target]'s own
  /// [SelectionKind] - the same three backend constraint types
  /// [addPointOnLineConstraint]/[addPointOnCircleConstraint]/
  /// [addPointOnEllipseConstraint] already wire up for the flyout's
  /// explicit-selection flow, Circle and Arc sharing the one
  /// `point_on_circle` constraint type same as everywhere else in this
  /// file. [target] is always one of those three kinds here -
  /// [_tangentOrPointOnCurveInference] never reports any other kind for
  /// [LineInferenceKind.pointOnCurve].
  Future<ConstraintDto> _pointOnCurveConstraintFor(String pointId, SketchSelection target) {
    switch (target.kind) {
      case SelectionKind.line:
        return _api.createPointOnLineConstraint(_sketchId!, pointId, target.id);
      case SelectionKind.circle:
      case SelectionKind.arc:
        return _api.createPointOnCircleConstraint(_sketchId!, pointId, target.id);
      case SelectionKind.ellipse:
        return _api.createPointOnEllipseConstraint(_sketchId!, pointId, target.id);
      default:
        throw StateError('Unsupported point-on-curve target kind: ${target.kind}');
    }
  }

  /// Circle tool's tap handling: first tap places the center Point, second
  /// tap only ever measures a *distance* from it (never an angle - see
  /// [SketchApiClient.createCircleWithVerticalRadius]'s own doc comment),
  /// creates the Circle (which auto-creates its radius DistanceConstraint
  /// server-side, on what becomes the circle's own north cardinal point),
  /// and solves - self-terminating, unlike a Line chain, so there is no
  /// separate "finish" step.
  Future<void> _clickCircleTool() async {
    if (!circleInProgress) {
      _selectionSet.clear();
      _ribbonVisible = false;
      await _runGuarded(() async {
        // Resolved before the centre Point exists, same "an exclude-id-less
        // check would otherwise match the brand new Point itself" ordering
        // as [_pointOnCurveTarget]'s own callers - and only consulted when
        // there's no existing-Point merge already covering this tap (see
        // [_concentricTarget]'s own doc comment for why that case needs no
        // Constraint at all).
        _circleConcentricTarget =
            _existingPointIdNear(cursorX, cursorY) == null ? _concentricTarget(cursorX, cursorY) : null;
        _circleCenterPointId = await _pointIdAtCursor();
      });
      return;
    }

    await _runGuarded(() async {
      final center = points[_circleCenterPointId!]!;
      final radius = math.sqrt(math.pow(cursorX - center.x, 2) + math.pow(cursorY - center.y, 2));
      if (radius < 1e-9) {
        errorMessage = 'Cannot place a circle with zero radius';
        _circleCenterPointId = null;
        _circleConcentricTarget = null;
        return;
      }

      final circle = await _api.createCircleWithVerticalRadius(_sketchId!, _circleCenterPointId!, radius);
      _noteStructural(circle.id, circle.structuralConstraintIds);
      circles[circle.id] = SketchCircleView(
        id: circle.id,
        centerPointId: circle.centerPointId,
        radiusPointId: circle.radiusPointId,
        construction: circle.construction,
        cardinalPointIds: circle.cardinalPointIds,
      );
      // The four cardinal Points are always freshly created server-side -
      // see Circle.cardinal_point_ids' own docstring (same fetch-and-cache
      // pattern _restoreDeletedEntities' own circle case uses).
      for (final id in circle.cardinalPointIds) {
        final point = await _api.getPoint(_sketchId!, id);
        points[point.id] = SketchPointView(id: point.id, x: point.x, y: point.y);
      }
      _pushUndo(() async {
        await _api.deleteCircle(_sketchId!, circle.id);
        circles.remove(circle.id);
      });

      final concentricTarget = _circleConcentricTarget;
      if (concentricTarget != null) {
        final constraint = await _unlessImplied(_api.createConcentricConstraint(_sketchId!, circle.id, concentricTarget.id));
        if (constraint != null) _pushConstraintUndo(constraint.id);
      }

      // Same rule as a completed Line: one finished entity = one solve call.
      await _solveKeeping(const []);

      _circleCenterPointId = null;
      _circleConcentricTarget = null;
    });
  }

  /// Arc tool's tap handling: first tap places the center Point, second
  /// tap places the start Point (together fixing the radius, same as
  /// Circle's center+radius Point pair), third tap places the end Point -
  /// always exactly on the same circle as start, in the cursor's
  /// direction from center (see [_pointOnCircleTowardCursor]), never the
  /// raw cursor position - and creates the Arc (which auto-creates its
  /// pair of radius DistanceConstraints server-side, see the backend's
  /// `Sketch.add_arc`). Self-terminating, like Circle, so there is no
  /// separate "finish" step.
  Future<void> _clickArcTool() async {
    if (_arcCenterPointId == null) {
      _selectionSet.clear();
      _ribbonVisible = false;
      await _runGuarded(() async {
        // See [_clickCircleTool]'s own identical capture for why this is
        // resolved before the centre Point exists and only when no
        // existing-Point merge already applies.
        _arcConcentricTarget =
            _existingPointIdNear(cursorX, cursorY) == null ? _concentricTarget(cursorX, cursorY) : null;
        _arcCenterPointId = await _pointIdAtCursor();
      });
      return;
    }

    if (_arcStartPointId == null) {
      await _runGuarded(() async {
        _arcStartPointId = await _pointIdAtCursor(excludeId: _arcCenterPointId);
        final startId = _arcStartPointId;
        if (startId != null) {
          // Re-anchors sweep tracking at the start Point's own angle,
          // rather than wherever the cursor happened to be mid-placement -
          // see [_arcSweepAccumulator]'s own doc comment.
          final center = points[_arcCenterPointId!]!;
          final start = points[startId]!;
          _arcSweepLastAngle = math.atan2(start.y - center.y, start.x - center.x);
          _arcSweepAccumulator = 0;
        }
      });
      return;
    }

    final centerId = _arcCenterPointId!;
    final startId = _arcStartPointId!;
    await _runGuarded(() async {
      final center = points[centerId]!;
      final start = points[startId]!;
      final end = _pointOnCircleTowardCursor(center.x, center.y, start.x, start.y);
      if (end == null) {
        errorMessage = 'Cannot place an arc end point directly on its own center';
        _arcCenterPointId = null;
        _arcStartPointId = null;
        _arcConcentricTarget = null;
        _resetArcSweepTracking();
        return;
      }

      final endPoint = await _api.createPoint(_sketchId!, end.$1, end.$2);
      points[endPoint.id] = SketchPointView(id: endPoint.id, x: endPoint.x, y: endPoint.y);
      _pushUndo(() async {
        await _api.deletePoint(_sketchId!, endPoint.id);
        points.remove(endPoint.id);
      });

      // On-device feedback: the backend's Arc always sweeps counter-
      // clockwise from its own startPointId to endPointId (see the
      // backend's app.sketch.models.Arc docstring) - a net-clockwise
      // cursor sweep since the start Point was placed
      // (_arcSweepAccumulator < 0) needs the two rim points swapped here so
      // that CCW interpretation still produces the small clockwise-looking
      // arc the user actually swept, instead of silently substituting its
      // complementary near-360-degree counter-clockwise sweep.
      final sweptClockwise = _arcSweepAccumulator < 0;
      final arcStartId = sweptClockwise ? endPoint.id : startId;
      final arcEndId = sweptClockwise ? startId : endPoint.id;

      final arc = await _api.createArc(_sketchId!, centerId, arcStartId, arcEndId);
      _noteStructural(arc.id, arc.structuralConstraintIds);
      arcs[arc.id] = SketchArcView(
        id: arc.id,
        centerPointId: arc.centerPointId,
        startPointId: arc.startPointId,
        endPointId: arc.endPointId,
        construction: arc.construction,
      );
      _pushUndo(() async {
        await _api.deleteArc(_sketchId!, arc.id);
        arcs.remove(arc.id);
      });

      final concentricTarget = _arcConcentricTarget;
      if (concentricTarget != null) {
        final constraint = await _unlessImplied(_api.createConcentricConstraint(_sketchId!, arc.id, concentricTarget.id));
        if (constraint != null) _pushConstraintUndo(constraint.id);
      }

      // Same rule as a completed Circle: one finished entity = one solve call.
      await _solveKeeping(const []);

      _arcCenterPointId = null;
      _arcStartPointId = null;
      _arcConcentricTarget = null;
      _resetArcSweepTracking();
    });
  }

  /// Loads a freshly created Polygon's two reference Circles (and their
  /// cardinal/radius Points) into the local maps. Shared by
  /// [_clickPolygonTool] and the undo restore of a deleted Polygon.
  Future<void> _loadPolygonReferenceCircles(PolygonDto polygon) async {
    // On-device feedback ("the 2 construction circles should be drawn
    // and visible to the user to dimension and use in the sketch"): no
    // single-Circle GET exists, so both freshly-created reference
    // Circles are picked out of a full `listCircles` fetch by id - the
    // circumscribed one's own radius Point is always already known
    // (it's `firstVertexId`, reused directly - see `add_polygon`'s own
    // doc comment), but every cardinal Point on *either* Circle, and the
    // inscribed one's own radius Point, are freshly created server-side
    // and fetched the same way the extra vertex Points above are.
    final createdCircleIds = <String>{
      if (polygon.circumscribedCircleId != null) polygon.circumscribedCircleId!,
      if (polygon.inscribedCircleId != null) polygon.inscribedCircleId!,
    };
    if (createdCircleIds.isNotEmpty) {
      final allCircles = await _api.listCircles(_sketchId!);
      for (final circle in allCircles) {
        if (!createdCircleIds.contains(circle.id)) continue;
        _noteStructural(circle.id, circle.structuralConstraintIds);
        circles[circle.id] = SketchCircleView(
          id: circle.id,
          centerPointId: circle.centerPointId,
          radiusPointId: circle.radiusPointId,
          construction: circle.construction,
          cardinalPointIds: circle.cardinalPointIds,
        );
        for (final pointId in [circle.radiusPointId, ...circle.cardinalPointIds]) {
          if (points.containsKey(pointId)) continue;
          final point = await _api.getPoint(_sketchId!, pointId);
          points[point.id] = SketchPointView(id: point.id, x: point.x, y: point.y);
        }
      }
    }
  }

  /// Polygon tool's tap handling: first tap places the center Point,
  /// second tap places the first vertex (fixing circumradius and
  /// rotation) and immediately completes the shape - self-terminating,
  /// like Circle. Only the center and first-vertex Points are placed/
  /// snapped client-side (reusing [_pointIdAt]'s existing-point/midpoint
  /// snapping, same as every other multi-point placement path) - every
  /// other vertex, the [polygonSides] edge Lines, and the whole radius/
  /// equal-radius/equal-length/angle solver constraint chain that locks
  /// the shape rigid under drag (see the backend's `Sketch.add_polygon`
  /// docstring for the constraint reasoning) are created atomically by a
  /// single [SketchApiClient.createPolygon] call - a real, persisted
  /// Polygon entity, not the old multi-call client orchestration this
  /// replaces (see [SketchPolygonView]'s own doc comment for why that
  /// mattered).
  Future<void> _clickPolygonTool() async {
    if (_polygonCenterPointId == null) {
      _selectionSet.clear();
      _ribbonVisible = false;
      await _runGuarded(() async {
        _polygonCenterPointId = await _pointIdAtCursor();
      });
      return;
    }

    final centerId = _polygonCenterPointId!;
    await _runGuarded(() async {
      final center = points[centerId]!;
      final dx = cursorX - center.x;
      final dy = cursorY - center.y;
      if (math.sqrt(dx * dx + dy * dy) < 1e-9) {
        errorMessage = 'Cannot place a polygon vertex directly on its own center';
        _polygonCenterPointId = null;
        return;
      }

      final firstVertexId = await _pointIdAt(cursorX, cursorY, excludeId: centerId);

      final polygon = await _api.createPolygon(
        _sketchId!,
        centerId,
        firstVertexId,
        _polygonSides,
        referenceCircles: _createPolygonReferenceCircles,
      );
      polygons[polygon.id] = SketchPolygonView(
        id: polygon.id,
        centerPointId: polygon.centerPointId,
        vertexPointIds: polygon.vertexPointIds,
        lineIds: polygon.lineIds,
        radialLineIds: polygon.radialLineIds,
        sides: polygon.sides,
        construction: polygon.construction,
        circumscribedCircleId: polygon.circumscribedCircleId,
        inscribedCircleId: polygon.inscribedCircleId,
        structuralConstraintIds: polygon.structuralConstraintIds.toSet(),
      );
      for (var i = 0; i < polygon.lineIds.length; i++) {
        lines[polygon.lineIds[i]] = SketchLineView(
          id: polygon.lineIds[i],
          startPointId: polygon.vertexPointIds[i],
          endPointId: polygon.vertexPointIds[(i + 1) % polygon.vertexPointIds.length],
        );
      }
      for (var i = 0; i < polygon.radialLineIds.length; i++) {
        lines[polygon.radialLineIds[i]] = SketchLineView(
          id: polygon.radialLineIds[i],
          startPointId: polygon.centerPointId,
          endPointId: polygon.vertexPointIds[i],
          construction: true,
        );
      }
      // Vertex 0 is the (already-known) firstVertexId placed/snapped above -
      // vertices 1..sides-1 are freshly created server-side by add_polygon
      // and aren't locally known yet, same as Ellipse's own minor/negative-
      // tip Points. Fetched eagerly so `lines[...]` below (which references
      // these ids immediately, synchronously) has them; the later
      // [_refreshAllPoints] call would also pick them up itself now.
      for (final id in polygon.vertexPointIds.skip(1)) {
        final point = await _api.getPoint(_sketchId!, id);
        points[point.id] = SketchPointView(id: point.id, x: point.x, y: point.y);
      }
      await _loadPolygonReferenceCircles(polygon);
      _pushUndo(() async {
        await _api.deletePolygon(_sketchId!, polygon.id);
        polygons.remove(polygon.id);
        for (final lineId in polygon.lineIds) {
          lines.remove(lineId);
        }
        for (final lineId in polygon.radialLineIds) {
          lines.remove(lineId);
        }
        for (final circleId in [polygon.circumscribedCircleId, polygon.inscribedCircleId]) {
          circles.remove(circleId);
        }
      });

      // Same rule as a completed Circle/Arc: one finished entity = one solve
      // call.
      await _solveAndTrackDof();

      _polygonCenterPointId = null;
    });
  }

  /// Slot tool's tap handling: first tap places the centerline's start
  /// Point, second tap places its end Point (fixing length and
  /// orientation), third tap sets the width via its perpendicular
  /// distance from the centerline and immediately completes the shape -
  /// self-terminating, like Arc/Polygon. Both end-cap Arcs, both straight
  /// Lines, the construction centreline, and the whole radius/equal-
  /// radius/tangent constraint chain (see the backend's `Sketch.add_slot`
  /// docstring for the constraint reasoning) are created atomically by a
  /// single [SketchApiClient.createSlot] call - a real, persisted Slot
  /// entity, not the old ~8-call client orchestration this replaces (see
  /// [SketchSlotView]'s own doc comment for why that mattered - primarily,
  /// letting a corner drag be reliably recognized as belonging to a Slot
  /// for [_intactSlotForPoint]'s closed-form drag path).
  Future<void> _clickSlotTool() async {
    if (_slotCenter1PointId == null) {
      _selectionSet.clear();
      _ribbonVisible = false;
      await _runGuarded(() async {
        _slotCenter1PointId = await _pointIdAtCursor();
      });
      return;
    }

    if (_slotCenter2PointId == null) {
      await _runGuarded(() async {
        _slotCenter2PointId = await _pointIdAtCursor(excludeId: _slotCenter1PointId);
      });
      return;
    }

    final c1Id = _slotCenter1PointId!;
    final c2Id = _slotCenter2PointId!;
    await _runGuarded(() async {
      final c1 = points[c1Id]!;
      final c2 = points[c2Id]!;
      final radius = _perpendicularDistanceToLine(cursorX, cursorY, c1.x, c1.y, c2.x, c2.y);
      if (radius == null || radius < 1e-9) {
        errorMessage = 'Cannot place a slot with a zero-length centerline or zero width';
        _slotCenter1PointId = null;
        _slotCenter2PointId = null;
        return;
      }

      final slot = await _api.createSlot(_sketchId!, c1Id, c2Id, radius);
      _noteStructural(slot.id, slot.structuralConstraintIds);
      slots[slot.id] = SketchSlotView(
        id: slot.id,
        center1PointId: slot.center1PointId,
        center2PointId: slot.center2PointId,
        centerlineId: slot.centerlineId,
        arc1Id: slot.arc1Id,
        arc2Id: slot.arc2Id,
        line1Id: slot.line1Id,
        line2Id: slot.line2Id,
        aPointId: slot.aPointId,
        bPointId: slot.bPointId,
        cPointId: slot.cPointId,
        dPointId: slot.dPointId,
        construction: slot.construction,
        chord1Id: slot.chord1Id,
        chord2Id: slot.chord2Id,
      );
      lines[slot.centerlineId] = SketchLineView(
        id: slot.centerlineId,
        startPointId: c1Id,
        endPointId: c2Id,
        construction: true,
      );
      arcs[slot.arc1Id] = SketchArcView(
        id: slot.arc1Id,
        centerPointId: c1Id,
        startPointId: slot.aPointId,
        endPointId: slot.bPointId,
      );
      arcs[slot.arc2Id] = SketchArcView(
        id: slot.arc2Id,
        centerPointId: c2Id,
        startPointId: slot.cPointId,
        endPointId: slot.dPointId,
      );
      lines[slot.line1Id] = SketchLineView(id: slot.line1Id, startPointId: slot.bPointId, endPointId: slot.cPointId);
      lines[slot.line2Id] = SketchLineView(id: slot.line2Id, startPointId: slot.dPointId, endPointId: slot.aPointId);
      _addSlotChordLines(slot.chord1Id, slot.chord2Id, slot);
      // The 4 corners are freshly created server-side by add_slot and
      // aren't locally known yet, same as Polygon's own extra vertices.
      for (final id in [slot.aPointId, slot.bPointId, slot.cPointId, slot.dPointId]) {
        final point = await _api.getPoint(_sketchId!, id);
        points[point.id] = SketchPointView(id: point.id, x: point.x, y: point.y);
      }
      _pushUndo(() async {
        await _api.deleteSlot(_sketchId!, slot.id);
        slots.remove(slot.id);
        for (final id in [slot.centerlineId, slot.arc1Id, slot.arc2Id]) {
          arcs.remove(id);
          lines.remove(id);
        }
        lines.remove(slot.line1Id);
        lines.remove(slot.line2Id);
        for (final chordId in [slot.chord1Id, slot.chord2Id]) {
          if (chordId != null) lines.remove(chordId);
        }
      });

      // Same rule as a completed Circle/Arc/Polygon: one finished entity = one solve call.
      await _solveAndTrackDof();

      _slotCenter1PointId = null;
      _slotCenter2PointId = null;
    });
  }

  /// Ellipse tool's tap handling: first tap places the center Point,
  /// second tap places the major-axis Point (together fixing the major
  /// radius and rotation, same as Arc's center+start Point pair), third
  /// tap sets the minor radius as the cursor's perpendicular distance
  /// from the major axis (see [_perpendicularDistanceToLine], the same
  /// measure [_ellipseDrawGhost] previews) and creates the Ellipse.
  /// Self-terminating, like Circle/Arc/Slot, so there is no separate
  /// "finish" step.
  Future<void> _clickEllipseTool() async {
    if (_ellipseCenterPointId == null) {
      _selectionSet.clear();
      _ribbonVisible = false;
      await _runGuarded(() async {
        _ellipseCenterPointId = await _pointIdAtCursor();
      });
      return;
    }

    if (_ellipseMajorPointId == null) {
      await _runGuarded(() async {
        // Captured before resolving - see _ellipseMajorPointIsReused's own
        // doc comment for why this has to happen now, not at tap-3 time.
        _ellipseMajorPointIsReused = _existingPointIdNear(cursorX, cursorY, excludeId: _ellipseCenterPointId) != null;
        _ellipseMajorPointId = await _pointIdAtCursor(excludeId: _ellipseCenterPointId);
      });
      return;
    }

    final centerId = _ellipseCenterPointId!;
    final majorId = _ellipseMajorPointId!;
    await _runGuarded(() async {
      final center = points[centerId]!;
      final major = points[majorId]!;
      final axes = _resolveEllipseAxes(center.x, center.y, major.x, major.y, cursorX, cursorY);
      if (axes == null) {
        errorMessage = 'Cannot place an ellipse with a zero-length major axis or zero minor radius';
        _ellipseCenterPointId = null;
        _ellipseMajorPointId = null;
        return;
      }
      var (majorX, majorY, minorRadius) = axes;
      // Swap (see [_resolveEllipseAxes]'s own doc comment): the already-
      // placed majorId Point itself needs to move to the real major axis
      // position, since [_api.createEllipse] takes a Point id for the
      // major axis, not a raw position - the backend derives the major
      // radius/rotation from wherever that Point actually sits. Only when
      // that Point was *freshly created* for this placement, though (see
      // [_ellipseMajorPointIsReused]'s own doc comment) - relocating a
      // reused, already-existing Point could silently drag along whatever
      // other Line/Circle/entity relies on its exact position (or, for the
      // origin specifically, violates the CoincidentConstraint tying a
      // fresh-but-origin-pinned Point to it - see [_pointIdAt]'s own "never
      // reuse the origin's own id" fix), an unrelated side effect purely
      // from this Ellipse's own internal axis relabeling. Falls back to
      // the old clamped-not-swapped behaviour for a reused Point instead
      // of attempting an unsafe move.
      if ((majorX != major.x || majorY != major.y) && !_ellipseMajorPointIsReused) {
        final updated = await _api.updatePoint(_sketchId!, majorId, majorX, majorY);
        points[majorId] = SketchPointView(id: updated.id, x: updated.x, y: updated.y);
      } else if (_ellipseMajorPointIsReused) {
        majorX = major.x;
        majorY = major.y;
        final rawMinorRadius = _perpendicularDistanceToLine(cursorX, cursorY, center.x, center.y, major.x, major.y);
        final majorRadius = math.sqrt(math.pow(major.x - center.x, 2) + math.pow(major.y - center.y, 2));
        minorRadius = rawMinorRadius == null ? majorRadius : math.min(rawMinorRadius, majorRadius);
      }
      if (minorRadius < 1e-9) {
        errorMessage = 'Cannot place an ellipse with a zero-length major axis or zero minor radius';
        _ellipseCenterPointId = null;
        _ellipseMajorPointId = null;
        return;
      }

      final ellipse = await _api.createEllipse(_sketchId!, centerId, majorId, minorRadius);
      _noteStructural(ellipse.id, ellipse.structuralConstraintIds);
      ellipses[ellipse.id] = SketchEllipseView(
        id: ellipse.id,
        centerPointId: ellipse.centerPointId,
        majorPointId: ellipse.majorPointId,
        majorPointNegId: ellipse.majorPointNegId,
        minorPointId: ellipse.minorPointId,
        minorPointNegId: ellipse.minorPointNegId,
        majorAxisLineId: ellipse.majorAxisLineId,
        minorAxisLineId: ellipse.minorAxisLineId,
        minorRadius: ellipse.minorRadius,
        construction: ellipse.construction,
      );
      // Feedback round: the backend now also creates a real minor-axis
      // Point and two negative-tip Points (placed exactly perpendicular to
      // the major axis / diametrically opposite each positive tip)
      // alongside the Ellipse - not locally known yet, unlike
      // centerId/majorId which the earlier taps already placed, so they
      // need an explicit fetch (_refreshAllPoints only refreshes
      // already-known Points).
      for (final id in [ellipse.minorPointId, ellipse.majorPointNegId, ellipse.minorPointNegId]) {
        final point = await _api.getPoint(_sketchId!, id);
        points[point.id] = SketchPointView(id: point.id, x: point.x, y: point.y);
      }
      // Two real, full-diameter construction Lines (major/minor axis,
      // spanning negative tip to positive tip) - mirrors the Slot tool's
      // own centerline registration.
      lines[ellipse.majorAxisLineId] = SketchLineView(
        id: ellipse.majorAxisLineId,
        startPointId: ellipse.majorPointNegId,
        endPointId: ellipse.majorPointId,
        construction: true,
      );
      lines[ellipse.minorAxisLineId] = SketchLineView(
        id: ellipse.minorAxisLineId,
        startPointId: ellipse.minorPointNegId,
        endPointId: ellipse.minorPointId,
        construction: true,
      );
      _pushUndo(() async {
        await _api.deleteEllipse(_sketchId!, ellipse.id);
        ellipses.remove(ellipse.id);
        lines.remove(ellipse.majorAxisLineId);
        lines.remove(ellipse.minorAxisLineId);
      });

      // Same rule as a completed Circle/Arc/Polygon/Slot: one finished entity = one solve call.
      await _solveAndTrackDof();

      _ellipseCenterPointId = null;
      _ellipseMajorPointId = null;
    });
  }

  /// Ellipse-arc tool's tap handling: center, then major-axis point (fixes
  /// major radius + rotation, same as [_clickEllipseTool]'s own first two
  /// stages), then minor radius (perpendicular-distance click, identical to
  /// [_clickEllipseTool]'s own third stage), then start angle, then end
  /// angle - the same "+2 for start/end" shape [_clickArcTool] adds on top
  /// of Circle's center-then-radius. The last two stages read the cursor's
  /// own parametric angle (see [_ellipseParametricAngle]) rather than a
  /// placed Point - [Sketch.add_ellipse_arc] takes `start_angle`/
  /// `end_angle` directly and places both curve Points server-side, unlike
  /// Arc's own `end_point_id`-based creation (see the backend's
  /// `EllipseArc` docstring for why: no stored angle, but the *creation*
  /// call itself is angle-parametrized). Self-terminating, like every other
  /// draw tool here.
  Future<void> _clickEllipseArcTool() async {
    if (_ellipseArcCenterPointId == null) {
      _selectionSet.clear();
      _ribbonVisible = false;
      await _runGuarded(() async {
        _ellipseArcCenterPointId = await _pointIdAtCursor();
      });
      return;
    }

    if (_ellipseArcMajorPointId == null) {
      await _runGuarded(() async {
        _ellipseArcMajorPointId = await _pointIdAtCursor(excludeId: _ellipseArcCenterPointId);
      });
      return;
    }

    if (_ellipseArcMinorRadius == null) {
      await _runGuarded(() async {
        final center = points[_ellipseArcCenterPointId!]!;
        final major = points[_ellipseArcMajorPointId!]!;
        final majorRadius = math.sqrt(math.pow(major.x - center.x, 2) + math.pow(major.y - center.y, 2));
        final rawMinorRadius = _perpendicularDistanceToLine(cursorX, cursorY, center.x, center.y, major.x, major.y);
        final minorRadius = rawMinorRadius == null ? null : math.min(rawMinorRadius, majorRadius);
        if (minorRadius == null || minorRadius < 1e-9) {
          errorMessage = 'Cannot place an ellipse arc with a zero-length major axis or zero minor radius';
          _ellipseArcCenterPointId = null;
          _ellipseArcMajorPointId = null;
          return;
        }
        _ellipseArcMinorRadius = minorRadius;
      });
      return;
    }

    if (_ellipseArcStartAngle == null) {
      await _runGuarded(() async {
        final center = points[_ellipseArcCenterPointId!]!;
        final major = points[_ellipseArcMajorPointId!]!;
        _ellipseArcStartAngle = _ellipseParametricAngle(
          center.x,
          center.y,
          major.x,
          major.y,
          _ellipseArcMinorRadius!,
          cursorX,
          cursorY,
        );
        // Re-anchors sweep tracking at the start angle itself, rather than
        // wherever the cursor happened to be mid-placement - mirrors
        // [_clickArcTool]'s identical re-anchoring of [_arcSweepLastAngle].
        _ellipseArcSweepLastAngle = _ellipseArcStartAngle;
        _ellipseArcSweepAccumulator = 0;
      });
      return;
    }

    final centerId = _ellipseArcCenterPointId!;
    final majorId = _ellipseArcMajorPointId!;
    final minorRadius = _ellipseArcMinorRadius!;
    final startAngle = _ellipseArcStartAngle!;
    await _runGuarded(() async {
      final center = points[centerId]!;
      final major = points[majorId]!;
      final endAngle =
          _ellipseParametricAngle(center.x, center.y, major.x, major.y, minorRadius, cursorX, cursorY);

      // Same reasoning as [_clickArcTool]'s own sweptClockwise swap: the
      // backend always sweeps counter-clockwise from its own start_angle to
      // end_angle, so a net-clockwise cursor sweep since the start angle
      // was fixed needs the two angles swapped here for the small
      // clockwise-looking sweep the user actually traced, rather than its
      // complementary near-360-degree counter-clockwise one.
      final sweptClockwise = _ellipseArcSweepAccumulator < 0;
      final createStartAngle = sweptClockwise ? endAngle : startAngle;
      final createEndAngle = sweptClockwise ? startAngle : endAngle;

      final ellipseArc = await _api.createEllipseArc(
        _sketchId!,
        centerId,
        majorId,
        minorRadius,
        createStartAngle,
        createEndAngle,
      );
      _noteStructural(ellipseArc.id, ellipseArc.structuralConstraintIds);
      ellipseArcs[ellipseArc.id] = SketchEllipseArcView(
        id: ellipseArc.id,
        centerPointId: ellipseArc.centerPointId,
        majorPointId: ellipseArc.majorPointId,
        minorPointId: ellipseArc.minorPointId,
        startPointId: ellipseArc.startPointId,
        endPointId: ellipseArc.endPointId,
        majorAxisLineId: ellipseArc.majorAxisLineId,
        minorAxisLineId: ellipseArc.minorAxisLineId,
        minorRadius: ellipseArc.minorRadius,
        construction: ellipseArc.construction,
      );
      // The new minor/start/end Points aren't locally known yet - same
      // reasoning as [_clickEllipseTool]'s own explicit fetch.
      for (final id in [ellipseArc.minorPointId, ellipseArc.startPointId, ellipseArc.endPointId]) {
        final point = await _api.getPoint(_sketchId!, id);
        points[point.id] = SketchPointView(id: point.id, x: point.x, y: point.y);
      }
      lines[ellipseArc.majorAxisLineId] = SketchLineView(
        id: ellipseArc.majorAxisLineId,
        startPointId: ellipseArc.centerPointId,
        endPointId: ellipseArc.majorPointId,
        construction: true,
      );
      lines[ellipseArc.minorAxisLineId] = SketchLineView(
        id: ellipseArc.minorAxisLineId,
        startPointId: ellipseArc.centerPointId,
        endPointId: ellipseArc.minorPointId,
        construction: true,
      );
      _pushUndo(() async {
        await _api.deleteEllipseArc(_sketchId!, ellipseArc.id);
        ellipseArcs.remove(ellipseArc.id);
        lines.remove(ellipseArc.majorAxisLineId);
        lines.remove(ellipseArc.minorAxisLineId);
      });

      // Same rule as a completed Circle/Arc/Ellipse/Polygon/Slot: one
      // finished entity = one solve call.
      await _solveAndTrackDof();

      _ellipseArcCenterPointId = null;
      _ellipseArcMajorPointId = null;
      _ellipseArcMinorRadius = null;
      _ellipseArcStartAngle = null;
      _resetEllipseArcSweepTracking();
    });
  }

  /// Spline tool's tap handling: every tap places one more through-point
  /// Point and appends it to [splineThroughPointIds] - unlike every other
  /// draw tool, nothing is actually created server-side until
  /// [finishSpline] commits the whole accumulated list as one Spline
  /// entity (see [splineThroughPointIds]'s own doc comment for why).
  /// Guards against tapping the immediately-previous through-point again
  /// (same `excludeId` guard every other multi-tap tool uses) but not
  /// against revisiting an *earlier* one - same as a Line chain, which
  /// allows exactly that (e.g. to close a loop). The backend itself
  /// rejects a spline with any duplicate through-point anywhere in the
  /// list, surfaced via [errorMessage] from [finishSpline] in that rare
  /// case, rather than the client trying to pre-validate the whole
  /// accumulated list against every past tap.
  Future<void> _clickSplineTool() async {
    final isFirstTap = _splineThroughPointIds.isEmpty;
    if (isFirstTap) {
      _selectionSet.clear();
      _ribbonVisible = false;
    }
    await _runGuarded(() async {
      final excludeId = _splineThroughPointIds.isEmpty ? null : _splineThroughPointIds.last;
      final pointId = await _pointIdAtCursor(excludeId: excludeId);
      _splineThroughPointIds.add(pointId);
      notifyListeners();
    });
  }

  /// Commits [splineThroughPointIds] as one real Spline entity (a no-op,
  /// silently clearing state, if fewer than 2 through-points were tapped -
  /// nothing to create). Mirrors [finishChain] in spirit (ends the
  /// in-progress tap sequence, stays in [SketchMode.draw] with the Spline
  /// tool still active for the next one) but does real work first, unlike
  /// [finishChain]'s pure state-clear - a Spline's Points are collected
  /// without creating the entity itself until this is called (see
  /// [splineThroughPointIds]'s own doc comment), so this is where the
  /// actual API call happens.
  Future<void> finishSpline() async {
    if (_splineThroughPointIds.length < 2) {
      _splineThroughPointIds.clear();
      notifyListeners();
      return;
    }
    final throughPointIds = List<String>.from(_splineThroughPointIds);
    await _runGuarded(() async {
      final spline = await _api.createSpline(_sketchId!, throughPointIds);
      // Unlike every other entity here, a Spline's control-handle Points
      // are never tapped by the user - the server creates them from
      // scratch inside Sketch.add_spline (see [splineThroughPointIds]'s
      // own doc comment) - so, unlike Circle/Arc/Ellipse's own defining
      // Points, they aren't already in [points] by the time the entity
      // itself is created. [_refreshAllPoints] alone wouldn't pick them
      // up either: it only re-fetches ids already in [points], not brand
      // new ones - so they're fetched and cached here explicitly.
      for (final id in spline.controlPointIds) {
        final point = await _api.getPoint(_sketchId!, id);
        points[id] = SketchPointView(id: point.id, x: point.x, y: point.y);
      }
      splines[spline.id] = SketchSplineView(
        id: spline.id,
        throughPointIds: spline.throughPointIds,
        controlPointIds: spline.controlPointIds,
        construction: spline.construction,
      );
      _pushUndo(() async {
        await _api.deleteSpline(_sketchId!, spline.id);
        splines.remove(spline.id);
      });

      // Same rule as any other completed entity: one finished entity = one solve call.
      await _solveAndTrackDof();

      _splineThroughPointIds.clear();
    });
  }

  /// The initial content a freshly-placed Text entity is created with -
  /// unlike every other entity here, Text has no tap sequence that could
  /// meaningfully preview its final shape (glyph outlines aren't
  /// something a user "aims" the way a Circle's radius or a Line's
  /// endpoint is), so [SketchTool.text] is a single, self-terminating tap
  /// (see [_clickTextTool]) that commits immediately with this
  /// placeholder, exactly like [SketchTool.point]'s own single-tap
  /// commit - refined afterward via the ribbon's "Edit Text" action
  /// ([setTextFields]).
  static const String _defaultTextContent = 'Text';

  /// [SketchTool.text]: a single, self-terminating tap that places the
  /// anchor Point (via [_pointIdAtCursor], so it snaps onto/shares an
  /// existing Point exactly like Circle/Arc/Ellipse/Spline's own anchor
  /// Points do - unlike [SketchTool.point]'s deliberately-distinct
  /// Coincident-linked placement) and creates the Text entity immediately
  /// with [_defaultTextContent] at the backend's own default font/size.
  ///
  /// On-device feedback ("when starting the text tool, after placing the
  /// locating point, user should be sent straight to the text edit tool
  /// to change text and settings"): once placement succeeds, this now
  /// also exits to Select mode with the new Text as the current
  /// [selection] (so its box and handles - [textBox]/
  /// [textCenterHandle]/[textResizeHandle], gated on being the current
  /// selection - render immediately, in both the 2D canvas and the
  /// 3D-embedded viewport, no separate re-select step needed) and opens
  /// [TextValueBar] directly via [openTextBar] - not the ribbon (left
  /// closed, same as every other tool's own post-placement state; showing
  /// both the ribbon *and* the bar over the same selection would be
  /// redundant chrome for no benefit). Skipped entirely if creation itself
  /// failed (`createdTextId` stays null - [_runGuarded] already recorded
  /// [errorMessage]).
  Future<void> _clickTextTool() async {
    _selectionSet.clear();
    _ribbonVisible = false;
    String? createdTextId;
    await _runGuarded(() async {
      final anchorPointId = await _pointIdAtCursor();
      final text = await _api.createText(_sketchId!, anchorPointId, const TextFields(content: _defaultTextContent));
      texts[text.id] = SketchTextView.fromDto(text);
      _pushUndo(() async {
        await _api.deleteText(_sketchId!, text.id);
        texts.remove(text.id);
      });

      // Same rule as any other completed entity: one finished entity = one solve call.
      await _solveAndTrackDof();
      await _refreshTextPreview(text.id);
      createdTextId = text.id;
    });
    if (createdTextId != null) {
      exitToSelectMode(); // also clears _selectionSet - must run before setting it below.
      _selectionSet.add(SketchSelection(kind: SelectionKind.text, id: createdTextId!));
      openTextBar(createdTextId!);
    }
  }

  /// Saves [changes] (fields named as in [TextFields.toJson]) to a Text, as one edit with one undo step. False if nothing could be
  /// saved: a refusal for characters no font has is put in [textDraftError], any other in [errorMessage].
  ///
  /// Unlike most edits here, one asked for while another is running waits
  /// its turn instead of being dropped: what the user typed must not vanish.
  Future<bool> setTextFields(String textId, Map<String, Object> changes) async {
    while (_busy) {
      await _untilFree();
    }
    final text = texts[textId];
    if (_sketchId == null || text == null) return false;
    // The edit waited for may already have set some of these.
    final changed = text.fields.withChanges(changes).changesFrom(text.fields);
    if (changed.isEmpty) return true;
    final before = text.fields.toJson();
    final reverse = {for (final name in changed.keys) name: before[name]!};

    var saved = false;
    await _runGuarded(() async {
      final TextDto updated;
      try {
        updated = await _api.updateText(_sketchId!, textId, changes: changed);
      } on ApiException catch (e) {
        if (e.detailType != 'text_unsupported_characters') rethrow;
        _textDraftError = _textProblem(e);
        return;
      }
      saved = true;
      _pushUndo(() async => _putText(await _api.updateText(_sketchId!, textId, changes: reverse)));
      await _putText(updated);
    });
    return saved;
  }

  /// [CircleConstructionMethod.threePoint]: the first two taps are
  /// construction aids only (never real Points); the third tap becomes a
  /// real Point on the circumference, paired with a freshly created center
  /// Point solved from all three tapped locations (see [_circumcenter]).
  /// Three collinear taps have no circumcenter - that attempt is silently
  /// abandoned (the picks are cleared, surfaced via [errorMessage]) rather
  /// than left to retry against a degenerate state.
  Future<void> _clickThreePointCircleTool() async {
    if (_threePointFirstX == null) {
      _selectionSet.clear();
      _ribbonVisible = false;
      _threePointFirstX = cursorX;
      _threePointFirstY = cursorY;
      notifyListeners();
      return;
    }
    if (_threePointSecondX == null) {
      _threePointSecondX = cursorX;
      _threePointSecondY = cursorY;
      notifyListeners();
      return;
    }

    final ax = _threePointFirstX!, ay = _threePointFirstY!;
    final bx = _threePointSecondX!, by = _threePointSecondY!;
    final cx = cursorX, cy = cursorY;
    _threePointFirstX = null;
    _threePointFirstY = null;
    _threePointSecondX = null;
    _threePointSecondY = null;

    final center = _circumcenter(ax, ay, bx, by, cx, cy);
    if (center == null) {
      errorMessage = 'Pick three non-collinear points to define a circle';
      notifyListeners();
      return;
    }

    await _runGuarded(() async {
      final centerPoint = await _api.createPoint(_sketchId!, center.$1, center.$2);
      points[centerPoint.id] = SketchPointView(id: centerPoint.id, x: centerPoint.x, y: centerPoint.y);
      _pushUndo(() async {
        await _api.deletePoint(_sketchId!, centerPoint.id);
        points.remove(centerPoint.id);
      });
      await _autoCoincideIfNear(centerPoint.id, center.$1, center.$2);
      final radiusPoint = await _api.createPoint(_sketchId!, cx, cy);
      points[radiusPoint.id] = SketchPointView(id: radiusPoint.id, x: radiusPoint.x, y: radiusPoint.y);
      _pushUndo(() async {
        await _api.deletePoint(_sketchId!, radiusPoint.id);
        points.remove(radiusPoint.id);
      });

      final circle = await _api.createCircle(_sketchId!, centerPoint.id, radiusPoint.id);
      _noteStructural(circle.id, circle.structuralConstraintIds);
      circles[circle.id] = SketchCircleView(
        id: circle.id,
        centerPointId: circle.centerPointId,
        radiusPointId: circle.radiusPointId,
        construction: circle.construction,
        cardinalPointIds: circle.cardinalPointIds,
      );
      // The four cardinal Points are always freshly created server-side -
      // see Circle.cardinal_point_ids' own docstring.
      for (final id in circle.cardinalPointIds) {
        final point = await _api.getPoint(_sketchId!, id);
        points[point.id] = SketchPointView(id: point.id, x: point.x, y: point.y);
      }
      _pushUndo(() async {
        await _api.deleteCircle(_sketchId!, circle.id);
        circles.remove(circle.id);
      });

      await _solveAndTrackDof();
    });
  }

  /// The center of the circle through three points, or null if they're
  /// (near-)collinear and have no unique circumcenter.
  (double, double)? _circumcenter(double ax, double ay, double bx, double by, double cx, double cy) {
    final d = 2 * (ax * (by - cy) + bx * (cy - ay) + cx * (ay - by));
    if (d.abs() < 1e-9) return null;
    final ux = ((ax * ax + ay * ay) * (by - cy) +
            (bx * bx + by * by) * (cy - ay) +
            (cx * cx + cy * cy) * (ay - by)) /
        d;
    final uy = ((ax * ax + ay * ay) * (cx - bx) +
            (bx * bx + by * by) * (ax - cx) +
            (cx * cx + cy * cy) * (bx - ax)) /
        d;
    return (ux, uy);
  }

  /// Resolves the Point id a tap at the current cursor should use: the
  /// real origin Point's id if the cursor is hovering it (and that id isn't
  /// [excludeId] - e.g. an entity's own center/chain-start id, which it can
  /// never coincide with), otherwise a freshly created Point at the cursor.
  /// The single place every tap-to-place path goes through to place/reuse a
  /// Point, so origin-snapping applies uniformly to chain starts, chain
  /// continuations, and both Circle taps. [inferPointOnCurve] is for the
  /// Line tool's own two call sites only - see [_pointIdAt]'s own doc
  /// comment on that parameter.
  Future<String> _pointIdAtCursor({String? excludeId, bool inferPointOnCurve = true}) =>
      _pointIdAt(cursorX, cursorY, excludeId: excludeId, inferPointOnCurve: inferPointOnCurve);

  /// [_pointIdAtCursor]'s logic, generalized to an arbitrary sketch-space
  /// location - the Rectangle tool's computed (non-tapped) corners go
  /// through this directly, since they aren't necessarily at the cursor's
  /// current position.
  ///
  /// Bug fix (on-device feedback: "when I'm sketching and I drop a point
  /// on a line or on a circle I would expect an inferred constraint with
  /// line or curve to be applied" - the same report [_clickPointTool]'s
  /// own identical fix addresses, but for every *other* tool's defining
  /// Points: a Circle's center, an Arc's endpoint, a Rectangle corner, a
  /// Polygon vertex, ...): once neither an existing-Point merge nor a
  /// Line-midpoint snap applies, falls back to [_pointOnCurveTarget]
  /// before creating a genuinely unconstrained new Point. [inferPointOnCurve]
  /// defaults to true for that reason - every one of this method's callers
  /// wants it - except the Line tool's own two ([_clickEndToEndLineTool]'s
  /// chain-continuation endpoint, [_clickMidpointLineTool]'s free end),
  /// which pass false: those two already get point-on-curve (and tangent,
  /// and parallel/perpendicular, and H/V) from [_combinedLineInference]'s
  /// own richer, direction-aware analysis, called separately and applied
  /// via [_applyLineInference] - checking again here would risk a second,
  /// possibly conflicting PointOnLine/PointOnCircle/PointOnEllipse
  /// Constraint alongside whatever that already decided (e.g. a genuine
  /// TangentConstraint here, plus a redundant/contradictory
  /// PointOnCircleConstraint from this method, on the very same Line and
  /// Circle). A Line's own *chain-start* tap (the very first, with no
  /// segment direction yet to reason about) has no such competing
  /// mechanism, so it's deliberately left at this method's own default.
  Future<String> _pointIdAt(double x, double y, {String? excludeId, bool inferPointOnCurve = true}) async {
    // Remembers the Point this tap made (if it made one rather than snapping
    // onto an existing one) and the undo entries that creating it pushed, so
    // [_discardOrphanTransientPoints] can take it back if the tool is
    // cancelled before the Point becomes part of an entity.
    final knownBefore = points.keys.toSet();
    final undoBefore = _undoStack.toSet();
    final id = await _pointIdAtUntracked(x, y, excludeId: excludeId, inferPointOnCurve: inferPointOnCurve);
    if (!knownBefore.contains(id)) {
      _transientPointUndo[id] = [
        for (final entry in _undoStack)
          if (!undoBefore.contains(entry)) entry,
      ];
    }
    return id;
  }

  /// Points a draw tap created that no entity owns yet, each with the undo
  /// entries its creation pushed - a Rectangle's first corner, a Circle's
  /// centre, a Line chain's start. They are real Points on the backend from
  /// the moment of the tap (the tools need them there), so a tool that is
  /// cancelled part-way would otherwise leave them behind as loose Points.
  final Map<String, List<Future<void> Function()>> _transientPointUndo = {};

  /// Whether any entity (not a Constraint) is built on Point [id].
  bool _pointOwnsEntities(String id) {
    final cascade = computeDeleteCascade([SketchSelection(kind: SelectionKind.point, id: id)]);
    return cascade.lines.isNotEmpty ||
        cascade.circles.isNotEmpty ||
        cascade.arcs.isNotEmpty ||
        cascade.ellipses.isNotEmpty ||
        cascade.ellipseArcs.isNotEmpty ||
        cascade.polygons.isNotEmpty ||
        cascade.slots.isNotEmpty ||
        cascade.rectangles.isNotEmpty ||
        cascade.collapsedPolygons.isNotEmpty ||
        cascade.collapsedSlots.isNotEmpty ||
        cascade.collapsedRectangles.isNotEmpty ||
        cascade.splines.isNotEmpty ||
        cascade.texts.isNotEmpty;
  }

  /// A draw tool was cancelled or switched away from (see
  /// [_resetTransientDrawState]) or a chain was ended: takes back every
  /// Point it created that never became part of an entity, by running the
  /// undo entries its creation pushed (so the undo history stays correct
  /// too). Points an entity already uses are left alone.
  void _discardOrphanTransientPoints() {
    if (_transientPointUndo.isEmpty) return;
    final tracked = Map.of(_transientPointUndo);
    _transientPointUndo.clear();
    final orphans = [
      for (final id in tracked.keys)
        if (points.containsKey(id) && !_pointOwnsEntities(id)) id,
    ];
    if (orphans.isEmpty || _sketchId == null) return;
    unawaited(_runGuarded(() async {
      for (final id in orphans.reversed) {
        for (final undo in tracked[id]!.reversed) {
          _undoStack.remove(undo);
          await undo();
        }
      }
      await _solveAndTrackDof();
    }));
  }

  Future<String> _pointIdAtUntracked(double x, double y, {String? excludeId, bool inferPointOnCurve = true}) async {
    final existing = _existingPointIdNear(x, y, excludeId: excludeId);
    if (existing != null) {
      // Bug fix (on-device feedback: "no entity should be able to use the
      // origin point as one of its points - there should be a new point
      // with a coincidence constraint created when a point is dropped on
      // the origin, otherwise the user can't decouple the entity from the
      // origin"): every other existing Point is still safe to reuse
      // directly here (two Lines sharing a real vertex is correct CAD
      // topology, not something to avoid), but the origin is different -
      // it's a fixed, undeletable anchor, so directly reusing its id would
      // permanently weld the new entity's own anchor point to it with no
      // constraint to later delete. Land on a new, distinct Point instead,
      // tied to the origin by an ordinary CoincidentConstraint (same
      // mechanism [_autoCoincideIfNear] already uses for derived points) -
      // since every tap-to-place tool funnels through this one method (see
      // this method's own doc comment), the fix applies uniformly across
      // all of them.
      if (existing == _originPointId) {
        return _createPointCoincidentWithExisting(existing);
      }
      return existing;
    }
    final midpointLineId = _nearestLineMidpointId(x, y, snapRadius);
    if (midpointLineId != null) {
      return await _materializeMidpoint(midpointLineId);
    }
    // Resolved before the new Point exists, same "an exclude-id-less
    // _entityAt would otherwise match the brand new Point itself" reasoning
    // as [_clickPointTool]'s own identical fix.
    final onCurveTarget = inferPointOnCurve ? _pointOnCurveTarget(x, y) : null;
    final point = await _api.createPoint(_sketchId!, x, y);
    points[point.id] = SketchPointView(id: point.id, x: point.x, y: point.y);
    _pushUndo(() async {
      await _api.deletePoint(_sketchId!, point.id);
      points.remove(point.id);
    });
    if (onCurveTarget != null) {
      final (target, _, _) = onCurveTarget;
      final constraint = await _pointOnCurveConstraintFor(point.id, target);
      _pushUndo(() async => _api.deleteConstraint(_sketchId!, constraint.id));
    }
    return point.id;
  }

  /// Creates a new Point exactly at [targetId]'s own current position and
  /// links it to [targetId] with a CoincidentConstraint, rather than
  /// reusing [targetId]'s own id directly - see [_pointIdAt]'s own doc
  /// comment for why this matters for the origin. Mirrors
  /// [_autoCoincideIfNear]'s own create-then-constrain pattern.
  ///
  /// Bug fix: this used to create the new Point at the raw tapped
  /// position - within [snapRadius] of [targetId], but not necessarily
  /// exactly on it - leaving the fresh CoincidentConstraint one small solve away
  /// from satisfied instead of already satisfied. Harmless for most
  /// entities, but for a Polygon specifically that first post-placement
  /// solve (see `_clickPolygonTool`'s own trailing `_solveAndTrackDof`)
  /// pulls the just-created centre Point that small extra distance while
  /// its own circumradius is still only a *provisional* (solver-skipped -
  /// see `DistanceConstraint.provisional`) DistanceConstraint away from
  /// the redundant EqualRadius/EqualLength/AngleConstraint chain `add_
  /// polygon` builds - confirmed directly against the real solver: nudging
  /// that already-fragile, scale-free chain's centre Point during the same
  /// solve as an unrelated CoincidentConstraint reliably lands it in the
  /// degenerate all-vertices-at-centre solution instead of the intended
  /// one, i.e. exactly the on-device "polygon collapses to a single
  /// invisible point" report - reproduced with every vertex within 1e-7 of
  /// the origin. Creating the Point already exactly on [targetId] removes
  /// the nudge entirely (the constraint starts satisfied, zero residual,
  /// nothing for the solver to resolve), fixing the collapse at its root
  /// rather than special-casing Polygon.
  Future<String> _createPointCoincidentWithExisting(String targetId) async {
    final target = points[targetId]!;
    final point = await _api.createPoint(_sketchId!, target.x, target.y);
    points[point.id] = SketchPointView(id: point.id, x: point.x, y: point.y);
    _pushUndo(() async {
      await _api.deletePoint(_sketchId!, point.id);
      points.remove(point.id);
    });
    final constraint = await _api.createCoincidentConstraint(_sketchId!, point.id, targetId);
    _pushUndo(() async => _api.deleteConstraint(_sketchId!, constraint.id));
    _autoCoincidentIndicatorPointId = point.id;
    return point.id;
  }

  /// Stage 15 item 6: creates the 4 shared corner Points (snapping/reusing
  /// per [_pointIdAt], same as every other entity placement) and the 4
  /// connecting Lines for a Rectangle, going around in order (so each
  /// consecutive pair of corners shares an edge), then solves once.
  /// [corner0Id]/[corner1Id] let a caller pass in a Point already placed by
  /// an earlier tap (so it isn't re-created/re-snapped) - null means
  /// "create/snap fresh at this coordinate".
  ///
  /// [axisAligned] (Prompt B item B1) selects how the 4 sides are
  /// constrained: true (the default, used by the two-corner and
  /// centre-corner methods, whose corners are always axis-aligned by
  /// construction - corner0/corner1 share a Y, corner1/corner2 share an X,
  /// and so on around the loop) applies Horizontal to line1/line3 and
  /// Vertical to line2/line4 directly, which pins orientation more directly
  /// than 3 Perpendicular constraints (the old approach) and degrades
  /// better as the rectangle is resized. false (the 3-point method, whose
  /// rectangle can sit at an arbitrary angle) keeps the original 3
  /// Perpendicular constraints between consecutive edges - a quadrilateral's
  /// interior angles sum to 360 degrees, so constraining 3 of its 4 corners
  /// to 90 degrees forces the last corner to 90 degrees too, no fourth/
  /// redundant constraint needed.
  ///
  /// [axisAligned] also gates Prompt B item B2's construction geometry: two
  /// corner-to-corner construction diagonals (never part of any profile -
  /// see profile.py's construction filter) plus a real, non-construction
  /// center Point pinned to *one* diagonal's midpoint via
  /// [SketchApiClient.createAtMidpointConstraint] - so the center tracks
  /// correctly as the rectangle scales, and stays referenceable for future
  /// constraints. Bug-fix round 2: a second AtMidpoint pinning the same
  /// center Point to the *other* diagonal too was removed - both diagonals
  /// share the same true midpoint once the H/V constraints above hold, so
  /// the second constraint was redundant, and verified (against the real
  /// py-slvs wheel) to make the whole solve fail to converge outright
  /// rather than just being harmlessly ignored. Skipped for the 3-point
  /// method: an arbitrary-angle rectangle has no axis-aligned "center"
  /// concept this item is scoped to.
  /// `Sketch.add_rectangle` creates all 4 edge Lines, both diagonal
  /// construction Lines and the centre Point (axis-aligned only), and the
  /// whole axis/midpoint constraint chain atomically, server-side -
  /// replaces the old up-to-10-sequential-call version (create each Line,
  /// each H/V or Perpendicular constraint, each diagonal, the centre
  /// Point, the AtMidpoint constraint, one at a time), the same "used to
  /// be a client-only shortcut" fix `_clickSlotTool`'s own promotion
  /// already got - see the Rectangle class's own docstring (backend) and
  /// [SketchRectangleView]'s own doc comment for what this creates and
  /// why it's no longer independently tap-selectable.
  Future<void> _buildRectangle({
    String? corner0Id,
    String? corner1Id,
    required (double, double) corner0,
    required (double, double) corner1,
    required (double, double) corner2,
    required (double, double) corner3,
    bool axisAligned = true,
  }) async {
    final p0 = corner0Id ?? await _pointIdAt(corner0.$1, corner0.$2);
    final p1 = corner1Id ?? await _pointIdAt(corner1.$1, corner1.$2);
    final p2 = await _pointIdAt(corner2.$1, corner2.$2);
    final p3 = await _pointIdAt(corner3.$1, corner3.$2);
    final cornerIds = [p0, p1, p2, p3];

    final rectangle = await _api.createRectangle(_sketchId!, cornerIds, axisAligned: axisAligned);
    _noteStructural(rectangle.id, rectangle.structuralConstraintIds);
    rectangles[rectangle.id] = SketchRectangleView(
      id: rectangle.id,
      cornerPointIds: rectangle.cornerPointIds,
      lineIds: rectangle.lineIds,
      axisAligned: rectangle.axisAligned,
      centerPointId: rectangle.centerPointId,
      diagonalLineId: rectangle.diagonalLineId,
      diagonal2LineId: rectangle.diagonal2LineId,
      construction: rectangle.construction,
    );
    // The 4 edge Lines' own start/end pairing is add_rectangle's own
    // fixed, documented order (corner0->corner1->corner2->corner3->
    // corner0) - already known locally, no extra fetch needed.
    for (var i = 0; i < 4; i++) {
      lines[rectangle.lineIds[i]] = SketchLineView(
        id: rectangle.lineIds[i],
        startPointId: cornerIds[i],
        endPointId: cornerIds[(i + 1) % 4],
      );
    }
    final diagonalLineId = rectangle.diagonalLineId;
    if (diagonalLineId != null) {
      lines[diagonalLineId] = SketchLineView(id: diagonalLineId, startPointId: p0, endPointId: p2, construction: true);
    }
    final diagonal2LineId = rectangle.diagonal2LineId;
    if (diagonal2LineId != null) {
      lines[diagonal2LineId] =
          SketchLineView(id: diagonal2LineId, startPointId: p1, endPointId: p3, construction: true);
    }

    _pushUndo(() async {
      await _api.deleteRectangle(_sketchId!, rectangle.id);
      rectangles.remove(rectangle.id);
      for (final lineId in rectangle.lineIds) {
        lines.remove(lineId);
      }
      if (diagonalLineId != null) lines.remove(diagonalLineId);
      if (diagonal2LineId != null) lines.remove(diagonal2LineId);
      final centerId = rectangle.centerPointId;
      if (centerId != null) points.remove(centerId);
    });

    // The centre Point (axis-aligned only) is freshly created server-side
    // and isn't locally known yet, same as Slot's own corners/Ellipse's
    // own minor-axis Point.
    final centerId = rectangle.centerPointId;
    if (centerId != null) {
      final center = await _api.getPoint(_sketchId!, centerId);
      points[center.id] = SketchPointView(id: center.id, x: center.x, y: center.y);
      await _autoCoincideIfNear(center.id, center.x, center.y);
    }

    await _solveAndTrackDof();
  }

  /// [RectangleConstructionMethod.twoCorner]: the first tap places one real
  /// corner Point; the second tap is the opposite corner's location (not
  /// itself snapped/placed until [_buildRectangle] runs) - the other two
  /// corners are derived to keep the rectangle axis-aligned.
  Future<void> _clickTwoCornerRectangleTool() async {
    if (_rectFirstPointId == null) {
      _selectionSet.clear();
      _ribbonVisible = false;
      await _runGuarded(() async {
        final pointId = await _pointIdAtCursor();
        _rectFirstPointId = pointId;
        _rectFirstX = points[pointId]!.x;
        _rectFirstY = points[pointId]!.y;
      });
      return;
    }

    final x0 = _rectFirstX!;
    final y0 = _rectFirstY!;
    final firstPointId = _rectFirstPointId!;
    final x2 = cursorX;
    final y2 = cursorY;
    _rectFirstX = null;
    _rectFirstY = null;
    _rectFirstPointId = null;

    await _runGuarded(() async {
      await _buildRectangle(
        corner0Id: firstPointId,
        corner0: (x0, y0),
        corner1: (x2, y0),
        corner2: (x2, y2),
        corner3: (x0, y2),
      );
    });
  }

  /// [RectangleConstructionMethod.centreCorner]: the first tap is a
  /// construction aid only (the rectangle's center, never itself a real
  /// Point - same role as [_midpointAnchorX]); the second tap places one
  /// real corner, mirrored through the center for the opposite corner, with
  /// the remaining two corners derived to stay axis-aligned.
  Future<void> _clickCentreCornerRectangleTool() async {
    if (_rectFirstX == null) {
      _selectionSet.clear();
      _ribbonVisible = false;
      _rectFirstX = cursorX;
      _rectFirstY = cursorY;
      notifyListeners();
      return;
    }

    final cx = _rectFirstX!;
    final cy = _rectFirstY!;
    _rectFirstX = null;
    _rectFirstY = null;

    await _runGuarded(() async {
      final cornerId = await _pointIdAtCursor();
      final corner = points[cornerId]!;
      final dx = corner.x - cx;
      final dy = corner.y - cy;
      await _buildRectangle(
        corner0Id: cornerId,
        corner0: (corner.x, corner.y),
        corner1: (cx - dx, corner.y),
        corner2: (cx - dx, cy - dy),
        corner3: (corner.x, cy - dy),
      );
    });
  }

  /// [RectangleConstructionMethod.threePoint]: the first two taps place the
  /// rectangle's first side as two real Points (like a Line's endpoints);
  /// the third tap is off that side and sets the rectangle's height via its
  /// perpendicular distance from the first side - the only construction
  /// method that doesn't force an axis-aligned result. Mirrors
  /// [_clickThreePointCircleTool]'s "abandon on a degenerate pick" handling:
  /// two coincident first-side taps, or a third tap that lands back on the
  /// first side, can't define a rectangle and are surfaced via
  /// [errorMessage] rather than retried.
  Future<void> _clickThreePointRectangleTool() async {
    if (_rectFirstPointId == null) {
      _selectionSet.clear();
      _ribbonVisible = false;
      await _runGuarded(() async {
        final pointId = await _pointIdAtCursor();
        _rectFirstPointId = pointId;
        _rectFirstX = points[pointId]!.x;
        _rectFirstY = points[pointId]!.y;
      });
      return;
    }

    if (_rectSecondPointId == null) {
      await _runGuarded(() async {
        final pointId = await _pointIdAtCursor(excludeId: _rectFirstPointId);
        _rectSecondPointId = pointId;
        _rectSecondX = points[pointId]!.x;
        _rectSecondY = points[pointId]!.y;
      });
      return;
    }

    final ax = _rectFirstX!, ay = _rectFirstY!;
    final bx = _rectSecondX!, by = _rectSecondY!;
    final pointAId = _rectFirstPointId!;
    final pointBId = _rectSecondPointId!;
    final px = cursorX, py = cursorY;
    _rectFirstX = null;
    _rectFirstY = null;
    _rectFirstPointId = null;
    _rectSecondX = null;
    _rectSecondY = null;
    _rectSecondPointId = null;

    final abx = bx - ax;
    final aby = by - ay;
    final lenAB = math.sqrt(abx * abx + aby * aby);
    if (lenAB < 1e-9) {
      errorMessage = "Pick two distinct points to define the rectangle's first side";
      notifyListeners();
      return;
    }
    final nx = -aby / lenAB;
    final ny = abx / lenAB;
    final height = (px - ax) * nx + (py - ay) * ny;
    if (height.abs() < 1e-9) {
      errorMessage = 'Pick a third point off the first side to give the rectangle some height';
      notifyListeners();
      return;
    }

    await _runGuarded(() async {
      await _buildRectangle(
        corner0Id: pointAId,
        corner1Id: pointBId,
        corner0: (ax, ay),
        corner1: (bx, by),
        corner2: (bx + height * nx, by + height * ny),
        corner3: (ax + height * nx, ay + height * ny),
        axisAligned: false,
      );
    });
  }

  /// Ends the current chain without closing a loop - the next tap starts an
  /// unrelated new chain. Stays in [SketchMode.draw] - only the chain ends,
  /// not the tool/mode.
  void finishChain() {
    _discardOrphanTransientPoints();
    _chainStartPointId = null;
    _chainFirstPointId = null;
    notifyListeners();
  }

  List<ProfileLoopDto> _closedProfileFills = const [];

  /// Every outer profile loop the sketch's closed-profile detection found,
  /// each already carrying its own holes - one entry for a single closed
  /// loop (C1, may have inner holes), 2+ for a MultiProfile of disjoint
  /// outer loops (C2, each with its own holes), or empty if there's no
  /// usable profile at all (no loop, an open chain, a branch, overlapping/
  /// invalid nesting). Refreshed alongside points/constraints on every
  /// [_solveAndTrackDof] call - its response already bundles the profile
  /// (Phase 0 round-trip reduction; this used to be a separate
  /// `GET /sketch/sketches/{id}/profile` call).
  ///
  /// Bug fix: previously this only ever held a single loop's Point ids and
  /// was null whenever `status != closed_loop`, so a sketch with a
  /// MultiProfile (or a hole) never got its area(s) filled in the 2D
  /// canvas at all - see [SketchCanvas._paintClosedProfileFill].
  List<ProfileLoopDto> get closedProfileFills => _closedProfileFills;

  List<String> _profileBranchPointIds = const [];

  /// Bug fix (on-device feedback: a shape that looked closed on screen
  /// wasn't picked up as a profile, with no clue why): every Point the
  /// backend's closed-loop detection found connected to 3+ non-construction
  /// Lines/Arcs/Splines - a real T-junction, not a rendering glitch, most
  /// often created by an auto-Coincident drag-snap (see
  /// [ProfileDetectionDto.branchPointIds]'s own doc comment) landing on an
  /// existing joint instead of a chain's one true open end. Empty whenever
  /// the last profile check wasn't `branch`. [SketchCanvas] renders a
  /// distinct marker at each id so the offending point is visible without
  /// leaving the sketcher.
  List<String> get profileBranchPointIds => _profileBranchPointIds;

  /// Segment counts for [profileLoopOutline]'s own tessellation - kept local
  /// to this file (rather than reusing a `viewport3d`-side constant) per
  /// this package's own data-flow direction: `sketch` must never depend on
  /// `viewport3d`.
  static const int _profileLoopCircleSegments = 48;
  static const int _profileLoopArcSegments = 24;
  static const int _profileLoopSplineSegments = 16;

  /// P31 (2D-sketcher feature parity): [loop]'s own boundary, tessellated
  /// into a flat sketch-local (x, y) polygon - the pure, sketch-space
  /// counterpart of `sketch_canvas.dart`'s own `_addLoopBoundary` (same
  /// per-hop straight-vs-curved distinction, same Arc/Ellipse trace-
  /// direction resolution against [loop.pointIds]/[loop.lineIds]'s own
  /// convention - see that method's own doc comment), just producing plain
  /// points instead of a screen-space `Path`. V1 scope: [loop]'s own
  /// boundary only - a caller wanting holes calls this again per entry in
  /// [ProfileLoopDto.innerLoops] separately; this method never looks at
  /// that field itself. Returns null if any referenced Point/entity is
  /// missing (same "degrade gracefully, not throw" contract
  /// `_addLoopBoundary` already has) or the loop is degenerate (fewer than
  /// 2 Points).
  List<(double, double)>? profileLoopOutline(ProfileLoopDto loop) {
    // On-device feedback fix (mirrors sketch_canvas.dart's own
    // _addLoopBoundary fix, same rationale): a loop's Points/Arcs may now
    // be a Pattern/Mirror instance's own derived (synthetic-id) copies,
    // absent from [points]/[arcs] - fall back to
    // [committedPatternMirrorExpansion] before giving up.
    final expansion = committedPatternMirrorExpansion;
    (double, double)? pointXY(String id) {
      final real = points[id];
      if (real != null) return (real.x, real.y);
      return expansion.points[id];
    }

    final anchors = <(double, double)>[];
    for (final id in loop.pointIds) {
      final xy = pointXY(id);
      if (xy == null) return null;
      anchors.add(xy);
    }
    if (anchors.length < 2) return null;

    // Ellipse-loop special case: a whole-Ellipse profile is packed as
    // exactly 2 Points (centre, major-axis) referencing the Ellipse's own
    // single id - mirrors _addLoopBoundary's identical special case. Also
    // matches a synthetic (Pattern/Mirror-derived) Ellipse copy's id, same
    // as [syntheticArcs] below does for Arc - a patterned/mirrored Ellipse
    // is now a valid whole-loop profile too, and without this fallback it
    // would wrongly fall through to the "!hasArc && !hasSpline" 2-anchor
    // branch further down, which assumes a plain Circle.
    final soleEntityId = loop.lineIds.length == 1 ? loop.lineIds[0] : null;
    PatternMirrorExpandedEntity? syntheticEllipse;
    if (soleEntityId != null) {
      for (final e in expansion.entities) {
        if (e.id == soleEntityId && e.kind == PatternMirrorEntityKind.ellipse) {
          syntheticEllipse = e;
          break;
        }
      }
    }
    final ellipse = soleEntityId == null ? null : ellipses[soleEntityId];
    if ((ellipse != null || syntheticEllipse != null) && anchors.length == 2) {
      final center = anchors[0];
      final major = anchors[1];
      final majorRadius = _distanceXY(center, major);
      final minorPointId = ellipse?.minorPointId ?? syntheticEllipse?.minorPointId;
      final minorPoint = minorPointId == null ? null : pointXY(minorPointId);
      if (minorPoint == null) return null;
      final minorRadius = _distanceXY(center, minorPoint);
      final rotation = math.atan2(major.$2 - center.$2, major.$1 - center.$1);
      final cosR = math.cos(rotation);
      final sinR = math.sin(rotation);
      return [
        // Exclusive of `_profileLoopCircleSegments` itself so the ring
        // isn't explicitly closed - same "implicit closure, no duplicate
        // final point" convention every other case below uses.
        for (var i = 0; i < _profileLoopCircleSegments; i++)
          () {
            final t = 2 * math.pi * i / _profileLoopCircleSegments;
            final localX = majorRadius * math.cos(t);
            final localY = minorRadius * math.sin(t);
            return (center.$1 + localX * cosR - localY * sinR, center.$2 + localX * sinR + localY * cosR);
          }(),
      ];
    }

    final syntheticArcs = <String, PatternMirrorExpandedEntity>{
      for (final entity in expansion.entities)
        if (entity.kind == PatternMirrorEntityKind.arc) entity.id: entity,
    };
    final hasArc = loop.lineIds.any((id) => arcs.containsKey(id) || syntheticArcs.containsKey(id));
    final hasSpline = loop.lineIds.any((id) => splines.containsKey(id));
    if (!hasArc && !hasSpline) {
      // A whole-Circle profile is packed as exactly 2 Points (centre,
      // radius) referencing the Circle's own single id, same convention as
      // the Ellipse case above.
      if (anchors.length == 2) {
        final center = anchors[0];
        final radius = _distanceXY(center, anchors[1]);
        return [
          for (var i = 0; i < _profileLoopCircleSegments; i++)
            () {
              final angle = 2 * math.pi * i / _profileLoopCircleSegments;
              return (center.$1 + radius * math.cos(angle), center.$2 + radius * math.sin(angle));
            }(),
        ];
      }
      // A plain Line-only polygon - the Points themselves are the outline.
      return anchors;
    }

    // A Line/Arc/Spline-mixed loop (e.g. a rounded-corner rectangle) - each
    // hop tessellated as its own straight or curved run, mirroring
    // _addLoopBoundary's identical per-hop distinction exactly (including
    // its Arc/Spline trace-direction resolution against loop.pointIds).
    final outline = <(double, double)>[anchors[0]];
    final n = anchors.length;
    for (var i = 0; i < n; i++) {
      final entityId = i < loop.lineIds.length ? loop.lineIds[i] : null;
      final spline = entityId == null ? null : splines[entityId];
      if (spline != null) {
        var segments = spline.segments();
        if (loop.pointIds[i] == spline.throughPointIds.last) {
          segments = [for (final s in segments.reversed) (s.$4, s.$3, s.$2, s.$1)];
        }
        for (final segment in segments) {
          final p0 = outline.last;
          final c1 = points[segment.$2];
          final c2 = points[segment.$3];
          final end = points[segment.$4];
          if (c1 == null || c2 == null || end == null) return null;
          for (var step = 1; step <= _profileLoopSplineSegments; step++) {
            final t = step / _profileLoopSplineSegments;
            final mt = 1 - t;
            final x = mt * mt * mt * p0.$1 +
                3 * mt * mt * t * c1.x +
                3 * mt * t * t * c2.x +
                t * t * t * end.x;
            final y = mt * mt * mt * p0.$2 +
                3 * mt * mt * t * c1.y +
                3 * mt * t * t * c2.y +
                t * t * t * end.y;
            outline.add((x, y));
          }
        }
        continue;
      }
      final arc = entityId == null ? null : arcs[entityId];
      final syntheticArc = arc == null && entityId != null ? syntheticArcs[entityId] : null;
      final arcCenterId = arc?.centerPointId ?? syntheticArc?.centerPointId;
      final arcStartId = arc?.startPointId ?? syntheticArc?.startPointId;
      final arcEndId = arc?.endPointId ?? syntheticArc?.endPointId;
      final arcCenter = arcCenterId == null ? null : pointXY(arcCenterId);
      final arcStart = arcStartId == null ? null : pointXY(arcStartId);
      final arcEnd = arcEndId == null ? null : pointXY(arcEndId);
      final next = anchors[(i + 1) % n];
      if ((arc == null && syntheticArc == null) || arcCenter == null || arcStart == null || arcEnd == null) {
        outline.add(next);
        continue;
      }
      final radius = _distanceXY(arcCenter, arcStart);
      final startAngle = math.atan2(arcStart.$2 - arcCenter.$2, arcStart.$1 - arcCenter.$1);
      final endAngle = math.atan2(arcEnd.$2 - arcCenter.$2, arcEnd.$1 - arcCenter.$1);
      final sweep = normalizeSketchAngle(endAngle - startAngle);
      final forward = loop.pointIds[i] == arcStartId;
      final fromAngle = forward ? startAngle : endAngle;
      final actualSweep = forward ? sweep : -sweep;
      for (var step = 1; step <= _profileLoopArcSegments; step++) {
        final angle = fromAngle + actualSweep * step / _profileLoopArcSegments;
        outline.add((arcCenter.$1 + radius * math.cos(angle), arcCenter.$2 + radius * math.sin(angle)));
      }
    }
    // The walk above always lands back on anchors[0] (loop.pointIds wraps),
    // duplicating outline's own first point - drop it so every case shares
    // the same "implicit closure, no duplicate final point" convention.
    outline.removeLast();
    return outline;
  }

  double _sketchPointDistanceXY(SketchPointView a, SketchPointView b) {
    final dx = b.x - a.x;
    final dy = b.y - a.y;
    return math.sqrt(dx * dx + dy * dy);
  }

  double _distanceXY((double, double) a, (double, double) b) {
    final dx = b.$1 - a.$1;
    final dy = b.$2 - a.$2;
    return math.sqrt(dx * dx + dy * dy);
  }

  /// P42 (on-device feedback: "a punch out in a profile doesn't show on the
  /// shaded area in the sketcher"): [profileLoopOutline]'s own outer
  /// boundary, with every one of [loop]'s own [ProfileLoopDto.innerLoops]
  /// (holes) merged into it via the standard "bridge" technique - a hole is
  /// spliced into the outer sequence as `..., O, hole[0], hole[1], ...,
  /// hole[0], O, ...` (walk out to the hole's own nearest vertex, all the
  /// way around it, back to that same vertex, back to the outer vertex),
  /// turning "simple polygon with a hole" into one ordinary simple polygon
  /// [earClipTriangleIndices] (`sketch_geometry_3d.dart`) already knows how
  /// to triangulate, with no changes needed there at all - the zero-width
  /// slit this leaves is exactly why that function's own hard iteration cap
  /// matters here (a real, if degenerate, edge case it already has to
  /// tolerate, not a new risk introduced by this).
  ///
  /// V1 scope, matching [profileLoopOutline]'s own doc comment: only
  /// [loop]'s own *direct* holes - a hole's own further-nested holes
  /// (`innerLoops` recursively) are not bridged in turn, an accepted,
  /// documented gap for the rare "hole inside a hole" case, not every real
  /// sketch this is meant to fix. Multiple sibling holes are each bridged
  /// independently to whichever outer/already-merged vertex is nearest -
  /// correct for the common case (holes that don't touch or overlap each
  /// other), not a fully general, crossing-proof solver.
  List<(double, double)>? profileLoopOutlineWithHoles(ProfileLoopDto loop) {
    var outline = profileLoopOutline(loop);
    if (outline == null) return null;
    final outlineIsCcw = _signedArea(outline) >= 0;
    for (final hole in loop.innerLoops) {
      var holeOutline = profileLoopOutline(hole);
      if (holeOutline == null || holeOutline.length < 3) continue;
      // A hole must wind opposite the outer boundary for the bridge/keyhole
      // technique below to leave a genuinely simple (non-self-crossing)
      // polygon behind - reverse it if [profileLoopOutline] happened to
      // hand back the same winding as the outer loop.
      final holeIsCcw = _signedArea(holeOutline) >= 0;
      if (holeIsCcw == outlineIsCcw) holeOutline = holeOutline.reversed.toList();
      outline = _bridgeHoleIntoOutline(outline!, holeOutline);
    }
    return outline;
  }

  double _signedArea(List<(double, double)> polygon) {
    var area = 0.0;
    for (var i = 0; i < polygon.length; i++) {
      final (x1, y1) = polygon[i];
      final (x2, y2) = polygon[(i + 1) % polygon.length];
      area += x1 * y2 - x2 * y1;
    }
    return area / 2;
  }

  List<(double, double)> _bridgeHoleIntoOutline(
    List<(double, double)> outline,
    List<(double, double)> hole,
  ) {
    var bestOuterIndex = 0;
    var bestHoleIndex = 0;
    var bestDistSq = double.infinity;
    for (var oi = 0; oi < outline.length; oi++) {
      for (var hi = 0; hi < hole.length; hi++) {
        final dx = outline[oi].$1 - hole[hi].$1;
        final dy = outline[oi].$2 - hole[hi].$2;
        final distSq = dx * dx + dy * dy;
        if (distSq < bestDistSq) {
          bestDistSq = distSq;
          bestOuterIndex = oi;
          bestHoleIndex = hi;
        }
      }
    }
    final holeLength = hole.length;
    final reorderedHole = [
      for (var i = 0; i <= holeLength; i++) hole[(bestHoleIndex + i) % holeLength],
    ];
    return [
      ...outline.sublist(0, bestOuterIndex + 1),
      ...reorderedHole,
      outline[bestOuterIndex],
      ...outline.sublist(bestOuterIndex + 1),
    ];
  }

  /// P32 (2D-sketcher feature parity): every visible constraint's own
  /// overlay layout, in sketch-local space - mirrors `sketch_canvas.dart`'s
  /// own `_paintDimensionOverlays` dispatch/filtering exactly (same
  /// [isCardinalAxisConstraint]/`provisional`/[isImplicitPolygonEdgeTie]
  /// skips), just producing [ConstraintOverlayItem] data instead of
  /// drawing. See that type's own doc comment for why this stays
  /// renderer-agnostic (no screen-space math here at all).
  List<ConstraintOverlayItem> constraintOverlayItems() {
    final items = <ConstraintOverlayItem>[
      // DIDSA-VR plan, phase 3: the reference (driven) dimensions, bracketed (see [ReferenceDimensionItem]).
      for (final label in referenceDimensionLabels)
        ReferenceDimensionItem(
          constraintId: 'reference:${label.id}',
          selected: false,
          anchorA: label.anchorA,
          anchorB: label.anchorB,
          text: label.text,
        ),
      // W1: each linked offset's ONE dimension, at its first member, under the group's own id (so a tap selects it like any dimension).
      for (final label in offsetGroupLabels)
        ConstraintLinearDimensionItem(
          constraintId: label.id,
          selected: selectionSet.any((s) => s.kind == SelectionKind.constraint && s.id == label.id),
          pointA: label.anchorA,
          pointB: label.anchorB,
          orientation: null,
          text: label.text,
          labelOffset: Offset.zero,
        ),
    ];
    for (final entry in constraints.entries) {
      final isSelected = selectionSet.any((s) => s.kind == SelectionKind.constraint && s.id == entry.key);
      final labelOffset = labelOffsetFor(entry.key);
      switch (entry.value) {
        case DistanceConstraintDto c:
          if (isCardinalAxisConstraint(c)) break;
          if (c.provisional) break;
          if (isRadiusDistanceConstraint(c)) {
            final center = points[c.pointAId];
            final rim = points[c.pointBId];
            if (center == null || rim == null) break;
            final showsDiameter = showsDiameterFor(entry.key);
            items.add(ConstraintRadialDimensionItem(
              constraintId: entry.key,
              selected: isSelected,
              center: (center.x, center.y),
              rim: (rim.x, rim.y),
              radius: c.distance,
              isDiameter: showsDiameter,
              text: showsDiameter ? '⌀${dimensionValueText(c.distance * 2)}' : 'R${dimensionValueText(c.distance)}',
              // P44f bug fix ("the arrow should remain at the same angular
              // position when orbiting" - reported against a dragged
              // dimension): the leader's own angle now comes from
              // the saved placement's angle (camera-independent, sketch-local),
              // not labelOffset's screen pixels - labelOffset stays zero
              // here (see ConstraintRadialDimensionItem.labelOffset's own
              // updated doc comment for why it's unused by radial items
              // now).
              labelOffset: Offset.zero,
              defaultAngleOffsetDegrees: labelPlacementFor(entry.key)?.angle ?? 0.0,
              sketchLocalLegLength: labelPlacementFor(entry.key)?.leg,
            ));
            break;
          }
          final ellipseAxis = ellipseAxisForDistanceConstraint(c);
          final String pointAId;
          final String pointBId;
          final double displayValue;
          if (ellipseAxis != null) {
            (pointAId, pointBId) = ellipseAxis;
            displayValue = ellipseAxisDisplayValue(c);
          } else {
            pointAId = c.pointAId;
            pointBId = c.pointBId;
            displayValue = c.distance;
          }
          final a = points[pointAId];
          final b = points[pointBId];
          if (a == null || b == null) break;
          items.add(ConstraintLinearDimensionItem(
            constraintId: entry.key,
            selected: isSelected,
            pointA: (a.x, a.y),
            pointB: (b.x, b.y),
            orientation: c.orientation,
            text: dimensionValueText(displayValue),
            labelOffset: labelOffset,
            sketchLocalOffsetDistance: labelPlacementFor(entry.key)?.offset,
            sketchLocalAlongOffset: labelPlacementFor(entry.key)?.along,
          ));
        case VerticalConstraintDto c:
          final labelItem = _pairMidpointLabel(c.pointAId, c.pointBId, 'V', entry.key, isSelected, labelOffset);
          if (labelItem != null) items.add(labelItem);
        case HorizontalConstraintDto c:
          final labelItem = _pairMidpointLabel(c.pointAId, c.pointBId, 'H', entry.key, isSelected, labelOffset);
          if (labelItem != null) items.add(labelItem);
        case AngleConstraintDto c:
          if (isImplicitPolygonEdgeTie(c.line1Id, c.line2Id)) break;
          final angleLine1 = lines[c.line1Id];
          final angleLine2 = lines[c.line2Id];
          if (angleLine1 == null || angleLine2 == null) break;
          final angleLine1Start = points[angleLine1.startPointId];
          final angleLine1End = points[angleLine1.endPointId];
          final angleLine2Start = points[angleLine2.startPointId];
          final angleLine2End = points[angleLine2.endPointId];
          if (angleLine1Start == null || angleLine1End == null || angleLine2Start == null || angleLine2End == null) {
            break;
          }
          items.add(ConstraintAngleDimensionItem(
            constraintId: entry.key,
            selected: isSelected,
            line1Start: (angleLine1Start.x, angleLine1Start.y),
            line1End: (angleLine1End.x, angleLine1End.y),
            line2Start: (angleLine2Start.x, angleLine2Start.y),
            line2End: (angleLine2End.x, angleLine2End.y),
            text: '${dimensionValueText(c.angleDegrees, decimals: 1)}°',
            labelOffset: labelOffset,
            sketchLocalArcRadius: labelPlacementFor(entry.key)?.radius,
            sketchLocalAlongOffset: labelPlacementFor(entry.key)?.along,
            valueDegrees: c.angleDegrees,
            quadrant: c.quadrant,
          ));
        case LineDistanceConstraintDto c:
          final line1 = lines[c.line1Id];
          final line2 = lines[c.line2Id];
          if (line1 == null || line2 == null) break;
          final line1Start = points[line1.startPointId];
          final line1End = points[line1.endPointId];
          final line2Start = points[line2.startPointId];
          final line2End = points[line2.endPointId];
          if (line1Start == null || line1End == null || line2Start == null || line2End == null) break;
          items.add(ConstraintLineDistanceDimensionItem(
            constraintId: entry.key,
            selected: isSelected,
            line1Start: (line1Start.x, line1Start.y),
            line1End: (line1End.x, line1End.y),
            line2Start: (line2Start.x, line2Start.y),
            line2End: (line2End.x, line2End.y),
            text: dimensionValueText(c.distance),
            labelOffset: labelOffset,
            sketchLocalOffsetDistance: labelPlacementFor(entry.key)?.offset,
            sketchLocalAlongOffset: labelPlacementFor(entry.key)?.along,
          ));
        case CoincidentConstraintDto c:
          final labelItem = _pairMidpointLabel(c.pointAId, c.pointBId, 'Coinc.', entry.key, isSelected, labelOffset);
          if (labelItem != null) items.add(labelItem);
        case ConcentricConstraintDto c:
          final labelItem =
              _pairMidpointLabel(c.center1PointId, c.center2PointId, 'Conc.', entry.key, isSelected, labelOffset);
          if (labelItem != null) items.add(labelItem);
        case EqualRadiusConstraintDto c:
          if (isImplicitEqualRadiusTie(c)) break;
          final labelItem =
              _pairMidpointLabel(c.center1PointId, c.center2PointId, '=R', entry.key, isSelected, labelOffset);
          if (labelItem != null) items.add(labelItem);
        case CurveTangentConstraintDto c:
          // Anchored at the shared Point itself (unlike Concentric/Equal
          // Radius's own midpoint-between-centres glyph) - that's the one
          // location this constraint is actually about, and a midpoint
          // between two Arcs' centres can land somewhere with no visual
          // relation to either curve.
          final labelItem = _pointGlyphLabel(c.sharedPointId, 'Tan.', entry.key, isSelected, labelOffset);
          if (labelItem != null) items.add(labelItem);
        case ParallelConstraintDto c:
          if (isImplicitLineDistanceParallel(c.line1Id, c.line2Id)) break;
          final labelItem =
              _lineMidpointPairLabel(c.line1Id, c.line2Id, '∥', entry.key, isSelected, labelOffset);
          if (labelItem != null) items.add(labelItem);
        case PerpendicularConstraintDto c:
          if (isImplicitEllipseAxisPerpendicular(c.line1Id, c.line2Id)) break;
          final labelItem =
              _lineMidpointPairLabel(c.line1Id, c.line2Id, '⟂', entry.key, isSelected, labelOffset);
          if (labelItem != null) items.add(labelItem);
        case EqualLengthConstraintDto c:
          if (isImplicitPolygonEdgeTie(c.line1Id, c.line2Id)) break;
          final labelItem = _lineMidpointPairLabel(c.line1Id, c.line2Id, '=', entry.key, isSelected, labelOffset);
          if (labelItem != null) items.add(labelItem);
        case CollinearConstraintDto c:
          final labelItem =
              _lineMidpointPairLabel(c.line1Id, c.line2Id, 'Collin.', entry.key, isSelected, labelOffset);
          if (labelItem != null) items.add(labelItem);
        case TangentConstraintDto c:
          if (isImplicitPolygonInscribedTangent(c)) break;
          // Pre-existing gap fix (found while wiring Tangent's own
          // context-flyout button): this had no overlay case at all, even
          // though a Slot's own internal corner tangency has always used
          // this DTO - simple center-anchored glyph, same "no real
          // dimension value to show" shape Collinear/Parallel/Perpendicular
          // above already use, just anchored at the one Point this
          // constraint's own centre-to-line distance is actually about
          // (its perpendicular foot on the Line has no stable identity to
          // anchor at instead).
          final labelItem = _pointGlyphLabel(c.centerPointId, 'Tan.', entry.key, isSelected, labelOffset);
          if (labelItem != null) items.add(labelItem);
        case final ConstraintDto c when isLaidOutDimension(c):
          final layout = dimensionLayout(c, _pointAt, labelPlacementFor(entry.key));
          if (layout == null) break;
          items.add(ConstraintLaidOutDimensionItem(
            constraintId: entry.key,
            selected: isSelected,
            layout: layout,
            text: dimensionLabelText(c),
          ));
        case PointLineDistanceConstraintDto c:
          final point = points[c.pointId];
          final line = lines[c.lineId];
          if (point == null || line == null) break;
          final lineStart = points[line.startPointId];
          final lineEnd = points[line.endPointId];
          if (lineStart == null || lineEnd == null) break;
          // Bug fix (on-device feedback: "dimensions should match technical
          // drawing conventions" - a point-to-line distance dimension used
          // to be a plain floating chip, no extension lines at all):
          // geometrically this is just a linear dimension between the
          // Point and its own perpendicular foot on the Line's *infinite*
          // extension (not clamped to the drawn segment - the constraint
          // itself measures onto the infinite extension) - reusing
          // [ConstraintLinearDimensionItem] gets full extension-line/
          // arrowhead/leader rendering and camera-independent drag for
          // free, since that item type's paint/drag path is already
          // complete end-to-end.
          final lineDx = lineEnd.x - lineStart.x;
          final lineDy = lineEnd.y - lineStart.y;
          final lineLenSq = lineDx * lineDx + lineDy * lineDy;
          final (double, double) foot;
          if (lineLenSq < 1e-12) {
            foot = (lineStart.x, lineStart.y);
          } else {
            final t = ((point.x - lineStart.x) * lineDx + (point.y - lineStart.y) * lineDy) / lineLenSq;
            foot = (lineStart.x + t * lineDx, lineStart.y + t * lineDy);
          }
          items.add(ConstraintLinearDimensionItem(
            constraintId: entry.key,
            selected: isSelected,
            pointA: (point.x, point.y),
            pointB: foot,
            orientation: null,
            text: dimensionValueText(c.distance),
            labelOffset: labelOffset,
            sketchLocalOffsetDistance: labelPlacementFor(entry.key)?.offset,
            sketchLocalAlongOffset: labelPlacementFor(entry.key)?.along,
          ));
        case PointOnLineConstraintDto c:
          final labelItem = _pointGlyphLabel(c.pointId, 'Coinc.', entry.key, isSelected, labelOffset);
          if (labelItem != null) items.add(labelItem);
        case PointOnCircleConstraintDto c:
          final labelItem = _pointGlyphLabel(c.pointId, 'Coinc.', entry.key, isSelected, labelOffset);
          if (labelItem != null) items.add(labelItem);
        case PointOnEllipseConstraintDto c:
          final labelItem = _pointGlyphLabel(c.pointId, 'Coinc.', entry.key, isSelected, labelOffset);
          if (labelItem != null) items.add(labelItem);
        case FixedConstraintDto c:
          // One small "Fix" glyph per Point this constraint actually
          // covers (a Line's own 2 endpoints, a Circle's centre + radius +
          // cardinal Points, ...) - each Point it locks is individually
          // immovable, so each gets its own marker, all sharing this same
          // constraint's id (selecting/deleting any one glyph acts on the
          // whole Fix, same as every other multi-Point constraint here).
          for (final pointId in c.pointIds) {
            final labelItem = _pointGlyphLabel(pointId, 'Fix', entry.key, isSelected, labelOffset);
            if (labelItem != null) items.add(labelItem);
          }
        default:
          break;
      }
    }
    return items;
  }

  /// P39 (2D-sketcher feature parity): [ghosts]' own overlay layout, in the
  /// same sketch-local, renderer-agnostic [ConstraintOverlayItem] shapes
  /// [constraintOverlayItems] already produces for *confirmed* constraints -
  /// mirrors `sketch_canvas.dart`'s own `_paintGhosts` (every ghost dashed
  /// and labeled a literal `?`/`⌀?`, never the live geometric value - see
  /// [currentGhostValue]'s own doc comment for why), just reusing the fuller
  /// witness-line/arrowhead layout every other dimension already renders
  /// with here, rather than `_paintGhosts`'s own plainer dashed-segment-only
  /// look - a deliberate simplification: once a ghost is confirmed (see
  /// [confirmGhostValue]), it becomes an ordinary constraint rendered by
  /// this exact same machinery anyway, so the two now look consistent
  /// throughout a dimension's whole lifecycle instead of changing style the
  /// moment it's confirmed. [selected] carries "this is the active ghost"
  /// (see [activeGhostKey]) rather than "this is a selected constraint" -
  /// the same emphasis-color meaning, different trigger.
  List<ConstraintOverlayItem> dimensionGhostOverlayItems() {
    final items = <ConstraintOverlayItem>[];
    for (final ghost in ghosts) {
      final isActive = ghost.key == _activeGhostKey;
      final labelOffset = labelOffsetFor(ghost.key);
      // Part A: the preview sits where the cursor is until a click drops it, then where it was dropped.
      final placement = ghostPlacement(ghost);
      switch (ghost.kind) {
        case GhostKind.length:
        case GhostKind.linear:
        case GhostKind.vertical:
        case GhostKind.horizontal:
          final a = points[ghost.pointAId];
          final b = points[ghost.pointBId];
          if (a == null || b == null) continue;
          items.add(ConstraintLinearDimensionItem(
            constraintId: ghost.key,
            selected: isActive,
            pointA: (a.x, a.y),
            pointB: (b.x, b.y),
            orientation: switch (ghost.kind) {
              GhostKind.vertical => 'vertical',
              GhostKind.horizontal => 'horizontal',
              _ => 'linear',
            },
            text: '?',
            labelOffset: labelOffset,
            sketchLocalOffsetDistance: placement?.offset,
            sketchLocalAlongOffset: placement?.along,
          ));
        case GhostKind.pointLine:
          final point = points[ghost.pointAId];
          final foot = _footOnLine(ghost.pointAId, ghost.lineAId);
          if (point == null || foot == null) continue;
          items.add(ConstraintLinearDimensionItem(
            constraintId: ghost.key,
            selected: isActive,
            pointA: (point.x, point.y),
            pointB: foot,
            orientation: null,
            text: '?',
            labelOffset: labelOffset,
            sketchLocalOffsetDistance: placement?.offset,
            sketchLocalAlongOffset: placement?.along,
          ));
        case GhostKind.radius:
        case GhostKind.diameter:
          final axis = _ellipseAxisForGhost(ghost);
          if (axis != null) {
            // An Ellipse axis is a tip-to-tip length dimension once confirmed, so it is previewed as one.
            final tipA = points[axis.$1];
            final tipB = points[axis.$2];
            if (tipA == null || tipB == null) continue;
            items.add(ConstraintLinearDimensionItem(
              constraintId: ghost.key,
              selected: isActive,
              pointA: (tipA.x, tipA.y),
              pointB: (tipB.x, tipB.y),
              orientation: null,
              text: '?',
              labelOffset: labelOffset,
              sketchLocalOffsetDistance: placement?.offset,
              sketchLocalAlongOffset: placement?.along,
            ));
            continue;
          }
          final center = points[ghost.pointAId];
          final rim = points[ghost.pointBId];
          if (center == null || rim == null) continue;
          final isDiameter = ghost.kind == GhostKind.diameter;
          // P47 bug fix (on-device feedback: "when I chose a circle in the
          // dimension tool, I am offered diameter as an option but I should
          // also be offered radius"): the radius and diameter ghosts share
          // the exact same center/rim, so with no drag yet on either their
          // computed screen-space label centers would otherwise land
          // exactly on top of each other - `constraintOverlayItemAt`'s
          // reversed hit-test order always resolves that shared spot to
          // whichever was appended last (diameter), so radius was never
          // reachable. Rotates diameter's own *default* leader angle (only
          // before the user has ever dragged it) away from radius's via
          // [ConstraintRadialDimensionItem.defaultAngleOffsetDegrees] - an
          // angular offset (scales with the circle's own screen size)
          // rather than a fixed pixel nudge (P47's first attempt, which
          // barely registered against a large circle's own already-huge
          // radius-scaled leader).
          //
          // P44f bug fix ("the arrow should remain at the same angular
          // position when orbiting"): once dragged, [labelPlacementFor]
          // (camera-independent, sketch-local - see its own doc comment)
          // wins over this default, same as [_labelOffsets] used to gate
          // "has this been dragged yet" for every other dimension kind -
          // `labelOffset` itself stays zero here now; it no longer carries
          // any of the leader's own direction for a radial item.
          final defaultAngleOffsetDegrees = placement?.angle ?? (isDiameter ? 50.0 : 0.0);
          items.add(ConstraintRadialDimensionItem(
            constraintId: ghost.key,
            selected: isActive,
            center: (center.x, center.y),
            rim: (rim.x, rim.y),
            radius: _sketchPointDistanceXY(center, rim),
            isDiameter: isDiameter,
            // "R" prefix (P47 follow-up: "radius glyph needs an R") mirrors
            // a confirmed radius dimension's own text exactly - see
            // constraintOverlayItems()'s `'R${c.distance...}'` case.
            text: isDiameter ? '⌀?' : 'R?',
            labelOffset: Offset.zero,
            defaultAngleOffsetDegrees: defaultAngleOffsetDegrees,
            sketchLocalLegLength: placement?.leg,
          ));
        case GhostKind.lineDistance:
          final lineA = lines[ghost.lineAId];
          final lineB = lines[ghost.lineBId];
          if (lineA == null || lineB == null) continue;
          final line1Start = points[lineA.startPointId];
          final line1End = points[lineA.endPointId];
          final line2Start = points[lineB.startPointId];
          final line2End = points[lineB.endPointId];
          if (line1Start == null || line1End == null || line2Start == null || line2End == null) continue;
          items.add(ConstraintLineDistanceDimensionItem(
            constraintId: ghost.key,
            selected: isActive,
            line1Start: (line1Start.x, line1Start.y),
            line1End: (line1End.x, line1End.y),
            line2Start: (line2Start.x, line2Start.y),
            line2End: (line2End.x, line2End.y),
            text: '?',
            labelOffset: labelOffset,
            sketchLocalOffsetDistance: placement?.offset,
            sketchLocalAlongOffset: placement?.along,
          ));
        case GhostKind.angle:
          final angleLineA = lines[ghost.lineAId];
          final angleLineB = lines[ghost.lineBId];
          if (angleLineA == null || angleLineB == null) continue;
          final angleLine1Start = points[angleLineA.startPointId];
          final angleLine1End = points[angleLineA.endPointId];
          final angleLine2Start = points[angleLineB.startPointId];
          final angleLine2End = points[angleLineB.endPointId];
          if (angleLine1Start == null || angleLine1End == null || angleLine2Start == null || angleLine2End == null) {
            continue;
          }
          items.add(ConstraintAngleDimensionItem(
            constraintId: ghost.key,
            selected: isActive,
            line1Start: (angleLine1Start.x, angleLine1Start.y),
            line1End: (angleLine1End.x, angleLine1End.y),
            line2Start: (angleLine2Start.x, angleLine2Start.y),
            line2End: (angleLine2End.x, angleLine2End.y),
            text: '?',
            labelOffset: labelOffset,
            sketchLocalArcRadius: placement?.radius,
            sketchLocalAlongOffset: placement?.along,
            quadrant: angleGhostQuadrant(ghost),
          ));
        case GhostKind.typed:
          final constraint = ghostAsConstraint(ghost);
          if (constraint == null) continue;
          final layout = dimensionLayout(constraint, _pointAt, placement);
          if (layout == null) continue;
          items.add(ConstraintLaidOutDimensionItem(
            constraintId: ghost.key,
            selected: isActive,
            layout: layout,
            text: dimensionPreviewText(constraint),
          ));
      }
    }
    return items;
  }

  ConstraintLabelItem? _pairMidpointLabel(
    String pointAId,
    String pointBId,
    String text,
    String constraintId,
    bool selected,
    Offset labelOffset,
  ) {
    final a = points[pointAId];
    final b = points[pointBId];
    if (a == null || b == null) return null;
    return ConstraintLabelItem(
      constraintId: constraintId,
      selected: selected,
      anchorA: (a.x, a.y),
      anchorB: (b.x, b.y),
      text: text,
      labelOffset: labelOffset,
      plainBlackText: false,
    );
  }

  /// A small label glyph anchored at a single Point - [_pairMidpointLabel]'s
  /// own "both anchors coincide" case (see `sketch_canvas.dart`'s
  /// `_constraintLabelCenter`/`_coincidentGlyphNudge` for how that's
  /// rendered: nudged to one side rather than centered exactly on the
  /// Point, so the glyph stays legible instead of sitting directly under
  /// it), reused here for constraints with no natural *second* anchor
  /// Point of their own - PointOnLineConstraintDto/PointOnCircleConstraintDto/
  /// PointOnEllipseConstraintDto ("this Point coincides with that
  /// Line/Circle/Ellipse", not with another Point) and FixedConstraintDto
  /// (one glyph per locked Point, not a pair relationship at all).
  ConstraintLabelItem? _pointGlyphLabel(
    String pointId,
    String text,
    String constraintId,
    bool selected,
    Offset labelOffset,
  ) {
    final p = points[pointId];
    if (p == null) return null;
    return ConstraintLabelItem(
      constraintId: constraintId,
      selected: selected,
      anchorA: (p.x, p.y),
      anchorB: (p.x, p.y),
      text: text,
      labelOffset: labelOffset,
      plainBlackText: false,
    );
  }

  ConstraintLabelItem? _lineMidpointPairLabel(
    String line1Id,
    String line2Id,
    String text,
    String constraintId,
    bool selected,
    Offset labelOffset, {
    bool plainBlackText = false,
  }) {
    final mid1 = _lineMidpointXY(line1Id);
    final mid2 = _lineMidpointXY(line2Id);
    if (mid1 == null || mid2 == null) return null;
    return ConstraintLabelItem(
      constraintId: constraintId,
      selected: selected,
      anchorA: mid1,
      anchorB: mid2,
      text: text,
      labelOffset: labelOffset,
      plainBlackText: plainBlackText,
    );
  }

  (double, double)? _lineMidpointXY(String lineId) {
    final line = lines[lineId];
    if (line == null) return null;
    final start = points[line.startPointId];
    final end = points[line.endPointId];
    if (start == null || end == null) return null;
    return ((start.x + end.x) / 2, (start.y + end.y) / 2);
  }

  // --- Stage 19b item 4: undo --------------------------------------------

  /// Client-side-only undo (Stage 19b item 4). The backend is the source of
  /// truth for every entity (see this class's own doc comment), so a literal
  /// "snapshot the local maps and restore them" undo would desync from it -
  /// instead each mutating method below pushes a closure that performs the
  /// real backend-and-local *inverse* of what it just did; [undo] pops and
  /// runs the most recent one through the same solve/refresh pipeline every
  /// other mutation already uses. Capped at 50 entries (oldest dropped once
  /// full) - fresh per [SketchController] instance, so never shared across
  /// sketches.
  final List<Future<void> Function()> _undoStack = [];
  static const int _maxUndoStackEntries = 50;

  bool get canUndo => _undoStack.isNotEmpty;

  /// How many undo steps are held (tests check that a taken-back constraint leaves none).
  @visibleForTesting
  int get undoDepth => _undoStack.length;

  void _pushUndo(Future<void> Function() inverse) {
    _undoStack.add(inverse);
    if (_undoStack.length > _maxUndoStackEntries) {
      _undoStack.removeAt(0);
    }
  }

  // TODO: redo

  /// Pops and runs the most recent undo entry pushed by [_pushUndo], then
  /// re-solves/refreshes exactly like any other mutation - a no-op if the
  /// stack is empty, already busy, or there's no active sketch.
  Future<void> undo() async {
    if (_undoStack.isEmpty || _busy || _sketchId == null) return;
    final inverse = _undoStack.removeLast();
    await _runGuarded(() async {
      await inverse();
      await _solveAndTrackDof();
    });
  }

  /// On-device feedback ("there are occasions when the sketch is wrong and
  /// the next draw causes it to solve correctly"): a manual, no-op-geometry
  /// re-solve - re-runs the same anchor-free [_solveAndTrackDof] every
  /// ordinary mutation's finish tail already calls, without changing any
  /// Point/Line/Constraint first, for whenever the solver's last-reported
  /// state looks stale or wrong on its own (rather than needing to wait for
  /// the next real edit to force a fresh solve). No-op while already busy
  /// or with no active sketch, same guard every other mutating method here
  /// uses.
  Future<void> resolve() async {
    if (_busy || _sketchId == null) return;
    await _runGuarded(() => _solveAndTrackDof());
  }

  /// Completes when the edit now running has finished. Another waiter may have started one since, so check [_busy] again.
  Future<void> _untilFree() {
    final free = Completer<void>();
    late final VoidCallback check;
    check = () {
      if (_busy) return;
      removeListener(check);
      free.complete();
    };
    addListener(check);
    return free.future;
  }

  Future<void> _runGuarded(Future<void> Function() body) async {
    _busy = true;
    errorMessage = null;
    notifyListeners();
    try {
      await body();
    } on ApiException catch (e) {
      // Part 4a: a constraint or dimension the sketch already implies is refused, not added; the user is told so in plain words.
      errorMessage = e.isRedundantConstraint ? ApiException.redundantConstraintMessage(e.detailKind) : e.message;
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  /// Part 4b of docs/bug-report-2026-12-03-sketch-dof-plan.md: a constraint a drawing tool makes on its own (an inferred relation, a snap, a
  /// concentric or tangent tie) that the backend refuses as already implied (`422 redundant_constraint`) is dropped silently, with no message:
  /// the sketch already says it. Null then; any other failure goes on as before.
  Future<ConstraintDto?> _unlessImplied(Future<ConstraintDto> create) async {
    try {
      return await create;
    } on ApiException catch (e) {
      if (e.isRedundantConstraint) return null;
      rethrow;
    }
  }

  /// Makes several constraints for one user action, in order. One the backend refuses as already implied (part 4a; often implied by one made
  /// earlier in the same action, as Fix on both ends of a dimensioned Horizontal line) is skipped and the others are kept; only when every one
  /// is refused does the refusal go on to [_runGuarded]'s message. Any other failure deletes the ones already made before it goes on, so the
  /// action never leaves a half-made set without an undo entry.
  Future<List<ConstraintDto>> _createSkippingImplied(Iterable<Future<ConstraintDto> Function()> makers) async {
    final created = <ConstraintDto>[];
    ApiException? refused;
    for (final make in makers) {
      try {
        created.add(await make());
      } on ApiException catch (e) {
        if (e.isRedundantConstraint) {
          refused = e;
          continue;
        }
        for (final constraint in created.reversed) {
          await _api.deleteConstraint(_sketchId!, constraint.id);
        }
        rethrow;
      }
    }
    if (created.isEmpty && refused != null) throw refused;
    return created;
  }

  @override
  void dispose() {
    _disposed = true;
    _dropTextDraft();
    _centerRevealHideTimer?.cancel();
    _api.close();
    super.dispose();
  }
}
