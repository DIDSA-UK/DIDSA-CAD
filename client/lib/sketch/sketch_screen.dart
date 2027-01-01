import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:vector_math/vector_math.dart' as vm;

import '../api/document_api_client.dart' show AssemblyBodyGeometryDto, AssemblyOccurrenceInstanceDto, BodyMeshDto;
import '../api/sketch_api_client.dart'
    show
        ApiException,
        ArcDto,
        CircleDto,
        EllipseArcDto,
        EllipseDto,
        LineDto,
        PointDto,
        SketchDto,
        SplineDto,
        TextContourDto,
        TextDto;
import '../didsa_logo_button.dart';
import '../layout/adaptive_sheet.dart';
import '../storage/picked_file.dart' show savedFileNameFromUri;
import '../layout/layout_mode.dart';
import '../viewport3d/desktop_chrome.dart';
import '../viewport3d/feature_tree_helpers.dart' show TreeConvertPick, TreeConvertPickScope;
import '../viewport3d/part_viewport.dart';
import '../viewport3d/keyboard_shortcuts.dart';
import '../viewport3d/controls_preferences.dart';
import '../viewport3d/controls_settings_screen.dart';
import '../viewport3d/mouse_navigation.dart' show SelectClick;
import '../viewport3d/view_cube.dart' show showViewCube;
import '../viewport3d/reference_planes.dart';
import '../viewport3d/render_mode.dart';
import '../viewport3d/selection_filter.dart' show SelectionFilterState;
import '../viewport3d/selection_hit_test.dart' show HoverHit, SelectionEntityKind, SelectionEntityRef, kSketchMidpointIdPrefix;
import '../viewport3d/sketch_geometry_3d.dart';
import '../viewport3d/svg_icon.dart';
import '../viewport3d/view_prefs_sheets.dart';
import '../viewport3d/view_preferences.dart';
import 'sketch_canvas.dart';
import 'sketch_construction_method_bar.dart';
import 'sketch_controller.dart';
import 'sketch_convert_bar.dart';
import 'sketch_dimension_bar.dart';
import 'offset_preferences.dart';
import 'sketch_offset_bar.dart';
import 'sketch_pattern_bar.dart';
import 'sketch_context_menu.dart';
import 'sketch_ribbon.dart';
import 'sketch_speed_dial.dart';
import 'sketch_text_bar.dart';
import 'sketch_trim_bar.dart';

/// Opacity every body starts at when the 3D sketch view is entered: 0.40, that is 60% transparent (the owner's ask, was
/// 0.75). Session-only and separate from the Part view's own stored body opacity, which entering or leaving a sketch
/// never changes, so leaving a sketch always returns to the Part view's own setting.
const double kSketchEntryBodyOpacity = 0.40;

/// Phase 4.1/4.2: converts [controller]'s live points into the
/// [PointDto]/[LineDto]/[CircleDto] shapes [sketchGeometry3DFrom] expects -
/// needed because [SketchController]'s own `SketchPointView`/`SketchLineView`/
/// `SketchCircleView` are a distinct, unsaved-state-oriented set of types
/// that don't carry the `length`/`radius` fields those DTOs do (the backend
/// computes those; the live client-side views don't store them), so they're
/// recomputed here via plain distance formulas.
///
/// Bug fix (on-device feedback: a Circle's own outline vanishing entirely -
/// fill still showing - as soon as its centre Point was hidden by the
/// hover-reveal feature): this always returns *every* Point now, full
/// fidelity - see [hiddenPointIdsFrom] for the "hide this marker until
/// hover-revealed" concern, kept entirely separate. This function used to
/// filter shape-center Points out of the list it returns, which also
/// starved [sketchGeometry3DFrom]'s own `pointsById` lookups for every
/// Circle whose centre was hidden (it silently drops the whole entity the
/// moment one of its own Points is missing) - a Point being hidden from
/// view must never mean an *entity* built from it goes missing too.
List<PointDto> _pointDtosFrom(SketchController controller) => [
      for (final p in controller.points.values) PointDto(id: p.id, x: p.x, y: p.y),
    ];

/// On-device feedback: a Circle's/Polygon's own centre Point used to be
/// rendered unconditionally, every frame - now hidden unless hover-revealed
/// (`SketchController.revealedShapeCenterPointId`), selected, actively
/// grabbed, or the live in-progress anchor of that same draw tool, mirroring
/// `sketch_canvas.dart`'s own equivalent gate exactly (see
/// `revealedShapeCenterPointId`'s own doc comment for why). Feeds
/// [SketchGeometry3D.hiddenPointIds] (see that field's own doc comment for
/// why this is *not* done by omitting Points from [_pointDtosFrom] instead).
Set<String> _hiddenPointIdsFrom(SketchController controller) {
  final shapeCenterIds = <String>{
    for (final circle in controller.circles.values) circle.centerPointId,
    for (final polygon in controller.polygons.values) polygon.centerPointId,
  };
  final revealedId = controller.revealedShapeCenterPointId;
  bool isSelected(String id) =>
      controller.selectionSet.any((s) => s.kind == SelectionKind.point && s.id == id) ||
      controller.dimensionSelection.any((s) => s.kind == SelectionKind.point && s.id == id);
  bool isInProgressAnchor(String id) =>
      (controller.circleInProgress && id == controller.circleCenterPointId) ||
      (controller.polygonInProgress && id == controller.polygonCenterPointId);
  return {
    for (final id in controller.points.keys)
      if (controller.isReferenceHelper(id)) id, // pinned reference corners / centres: not drawn as markers in 3D (see [_lineDtosFrom])
    for (final id in controller.points.keys)
      if (controller.isAxisTip(id)) id, // an axis Line's tip is never shown (docs/origin-scope.md 5.4)
    for (final id in shapeCenterIds)
      if (id != revealedId && !isSelected(id) && controller.draggingPointId != id && !isInProgressAnchor(id)) id,
  };
}

double _sketchPointDistance(SketchPointView a, SketchPointView b) {
  final dx = b.x - a.x;
  final dy = b.y - a.y;
  return math.sqrt(dx * dx + dy * dy);
}

// Bug fix (3D sketcher: "using existing bodies should feel like SOLIDWORKS"): the pinned points / construction line / circle the sketch makes to point at the
// part's own edge (reference helpers, [SketchController.isReferenceHelper]) are plumbing, not geometry the user drew. The 3D view used to draw them as an
// ordinary construction line sitting on the part's edge, which read as a second, movable edge; now they are left out of what the 3D view draws (the 2D canvas
// still shows them quietly) and the dimension leader runs to the part's own edge.
List<LineDto> _lineDtosFrom(SketchController controller) => [
      for (final line in controller.lines.values)
        if (!controller.isReferenceHelper(line.id) &&
            !controller.isWorldAxisLine(line.id) && // the 3D view has the real axes (docs/origin-scope.md 5.4)
            controller.points[line.startPointId] != null && controller.points[line.endPointId] != null)
          LineDto(
            id: line.id,
            startPointId: line.startPointId,
            endPointId: line.endPointId,
            length: _sketchPointDistance(
              controller.points[line.startPointId]!,
              controller.points[line.endPointId]!,
            ),
            construction: line.construction,
          ),
    ];

/// Bug fix: Orbit View's own Sketch-geometry render used to only convert
/// Points/Lines/Circles, silently dropping Arc/Ellipse/Spline - this and
/// [_ellipseDtosFrom]/[_splineDtosFrom] close that gap, mirroring the same
/// fix in `part_screen.dart`'s main 3D Part viewport - see
/// [sketchGeometry3DFrom]'s own doc comment.
List<ArcDto> _arcDtosFrom(SketchController controller) => [
      for (final arc in controller.arcs.values)
        if (!controller.isReferenceHelper(arc.id) &&
            controller.points[arc.centerPointId] != null && controller.points[arc.startPointId] != null)
          ArcDto(
            id: arc.id,
            centerPointId: arc.centerPointId,
            startPointId: arc.startPointId,
            endPointId: arc.endPointId,
            radius: _sketchPointDistance(
              controller.points[arc.centerPointId]!,
              controller.points[arc.startPointId]!,
            ),
            construction: arc.construction,
          ),
    ];

List<EllipseDto> _ellipseDtosFrom(SketchController controller) => [
      for (final ellipse in controller.ellipses.values)
        if (controller.points[ellipse.centerPointId] != null &&
            controller.points[ellipse.majorPointId] != null &&
            controller.points[ellipse.minorPointId] != null)
          EllipseDto(
            id: ellipse.id,
            centerPointId: ellipse.centerPointId,
            majorPointId: ellipse.majorPointId,
            majorPointNegId: ellipse.majorPointNegId,
            minorPointId: ellipse.minorPointId,
            minorPointNegId: ellipse.minorPointNegId,
            majorAxisLineId: ellipse.majorAxisLineId,
            minorAxisLineId: ellipse.minorAxisLineId,
            majorRadius: _sketchPointDistance(
              controller.points[ellipse.centerPointId]!,
              controller.points[ellipse.majorPointId]!,
            ),
            // Bug fix (on-device feedback: after dragging an axis endpoint,
            // the wireframe curve visibly didn't pass through its own axis
            // Point) - this used to read `ellipse.minorRadius`, a cached
            // scalar only reassigned once a full backend response lands
            // (creation, undo/redo, solve confirmation), while majorRadius
            // just above was already computed live. A closed-form drag on
            // minorPointId/minorPointNegId (see
            // SketchController._closedFormEllipseGeometry) moves the real
            // Point instantly, client-side only, without ever touching
            // this stored field - so mid-drag (and until the next full
            // server round trip lands) the two radii disagreed, drawing an
            // ellipse that matched neither the true major nor true minor
            // axis Point. Recomputed live, the same way majorRadius is.
            minorRadius: _sketchPointDistance(
              controller.points[ellipse.centerPointId]!,
              controller.points[ellipse.minorPointId]!,
            ),
            rotation: math.atan2(
              controller.points[ellipse.majorPointId]!.y - controller.points[ellipse.centerPointId]!.y,
              controller.points[ellipse.majorPointId]!.x - controller.points[ellipse.centerPointId]!.x,
            ),
            construction: ellipse.construction,
          ),
    ];

/// [_arcDtosFrom]'s Ellipse-Arc-shaped sibling, mirroring [_ellipseDtosFrom]'s
/// own majorRadius/rotation recompute (an EllipseArc has no stored radius/
/// rotation of its own either - see that class's backend docstring).
List<EllipseArcDto> _ellipseArcDtosFrom(SketchController controller) => [
      for (final ellipseArc in controller.ellipseArcs.values)
        if (controller.points[ellipseArc.centerPointId] != null &&
            controller.points[ellipseArc.majorPointId] != null &&
            controller.points[ellipseArc.startPointId] != null &&
            controller.points[ellipseArc.endPointId] != null)
          EllipseArcDto(
            id: ellipseArc.id,
            centerPointId: ellipseArc.centerPointId,
            majorPointId: ellipseArc.majorPointId,
            minorPointId: ellipseArc.minorPointId,
            startPointId: ellipseArc.startPointId,
            endPointId: ellipseArc.endPointId,
            majorAxisLineId: ellipseArc.majorAxisLineId,
            minorAxisLineId: ellipseArc.minorAxisLineId,
            majorRadius: _sketchPointDistance(
              controller.points[ellipseArc.centerPointId]!,
              controller.points[ellipseArc.majorPointId]!,
            ),
            // Same bug/fix as _ellipseDtosFrom's own minorRadius - see its
            // doc comment. ellipseArc.minorPointId isn't guarded by the
            // `if` above the way Ellipse's own minorPointId now is (an
            // EllipseArc's minor Point is never directly closed-form-
            // dragged the way a plain Ellipse's is - see
            // SketchController._closedFormEllipseGeometry's own doc
            // comment for why only Ellipse has that path - but it can
            // still move via the general solver drag path, which writes
            // Points locally without touching this cached field either),
            // so this falls back to the cached value rather than a null
            // check failing the whole `if` guard above and hiding the
            // entire EllipseArc.
            minorRadius: controller.points[ellipseArc.minorPointId] != null
                ? _sketchPointDistance(
                    controller.points[ellipseArc.centerPointId]!,
                    controller.points[ellipseArc.minorPointId]!,
                  )
                : ellipseArc.minorRadius,
            rotation: math.atan2(
              controller.points[ellipseArc.majorPointId]!.y - controller.points[ellipseArc.centerPointId]!.y,
              controller.points[ellipseArc.majorPointId]!.x - controller.points[ellipseArc.centerPointId]!.x,
            ),
            construction: ellipseArc.construction,
          ),
    ];

List<SplineDto> _splineDtosFrom(SketchController controller) => [
      for (final spline in controller.splines.values)
        SplineDto(
          id: spline.id,
          throughPointIds: spline.throughPointIds,
          controlPointIds: spline.controlPointIds,
          construction: spline.construction,
        ),
    ];

List<CircleDto> _circleDtosFrom(SketchController controller) => [
      for (final circle in controller.circles.values)
        if (!controller.isReferenceHelper(circle.id) &&
            controller.points[circle.centerPointId] != null &&
            controller.points[circle.radiusPointId] != null)
          CircleDto(
            id: circle.id,
            centerPointId: circle.centerPointId,
            radiusPointId: circle.radiusPointId,
            radius: _sketchPointDistance(
              controller.points[circle.centerPointId]!,
              controller.points[circle.radiusPointId]!,
            ),
            construction: circle.construction,
          ),
    ];

/// 3D-viewport Text tool round (`docs/text-tool-3d-viewport-scope.md`
/// §2.1): [sketchGeometry3DFrom]'s `texts` parameter - unlike every other
/// `_*DtosFrom` helper above, `SketchTextView` already carries everything
/// `TextDto` needs (it *is* the client's own cache of the same backend
/// response), so this is a plain field-for-field wrap, not a recompute.
List<TextDto> _textDtosFrom(SketchController controller) => [
      for (final text in controller.texts.values)
        TextDto(id: text.id, anchorPointId: text.anchorPointId, fields: text.fields, construction: text.construction),
    ];

/// [sketchGeometry3DFrom]'s `textContours` parameter - the outlines as shown now (a resize drag or the Text bar's preview included),
/// the same ones the flat 2D canvas draws.
Map<String, List<TextContourDto>> _textContoursFrom(SketchController controller) {
  final result = <String, List<TextContourDto>>{};
  for (final text in controller.texts.values) {
    final contours = controller.textAbsoluteContours(text);
    if (contours == null) continue;
    result[text.id] = [
      for (final contour in contours) TextContourDto(outer: contour.outer, holes: contour.holes),
    ];
  }
  return result;
}

/// [sketchGeometry3DFrom]'s `textBoxes` parameter.
Map<String, List<(double, double)>> _textBoxesFrom(SketchController controller) => {
      for (final text in controller.texts.values)
        if (controller.textBox(text) case final box?) text.id: box,
    };

/// The 2D sketch screen: chained line/circle sketching against the live
/// backend, against a single Sketch. By default it creates a brand-new
/// Sketch on startup (see [SketchController.ensureSketch]); when
/// [adoptSketchId] is given instead - the case when this is pushed from
/// [PartScreen] for an existing SketchFeature - it initializes from that
/// already-created Sketch instead (see [SketchController.adoptSketch]).
/// What a Part-anchored [SketchScreen] shows of the rest of the model, kept current while the sketch is open
/// (bug report 2026-11-18, part B). [SketchScreen.bodies] and [SketchScreen.otherSketchGeometries] are a snapshot taken when
/// the sketch opens; with the feature tree inside the sketcher a visibility toggle changes them, so the owner ([PartScreen])
/// pushes the current values here and [SketchScreen] rebuilds. [notifyListeners] also fires when only the tree's own inputs
/// changed (the tree is built by [SketchScreen.featureTreeBuilder] on every rebuild).
class SketchReferenceSource extends ChangeNotifier {
  SketchReferenceSource({
    this.bodies = const [],
    this.otherSketchGeometries = const {},
    this.contextInstances = const [],
    this.contextGeometry = const [],
    this.contextFocusedPath = const [],
    this.earlierSketchFeatureIds,
    this.laterSketchFeatureIds = const {},
  });

  List<BodyMeshDto> bodies;
  Map<String, SketchGeometry3D> otherSketchGeometries;

  /// X8 (F2): the other placed instances of the assembly around the focused Part, in the focused Part's own frame (as [bodies]
  /// are), with the geometry they place. Drawn faded and not pickable. Empty outside an in-context sketch.
  List<AssemblyOccurrenceInstanceDto> contextInstances;
  List<AssemblyBodyGeometryDto> contextGeometry;

  /// The focused occurrence's path, which [PartViewport] needs to tell the instance [bodies] stands for from the rest.
  List<String> contextFocusedPath;

  /// Bug report 2026-11-18 part C3: the sketch Features EARLIER than the one being edited in the Part's feature list (what Convert Entities may
  /// take from: its tree rows become pickable and its viewport picks are accepted) and the LATER ones (which the backend refuses, 422
  /// `source_after_sketch`: their rows stay locked and say why). Null earlier: not known, so no tree row is pickable.
  Set<String>? earlierSketchFeatureIds;
  Set<String> laterSketchFeatureIds;

  /// Takes the current values and tells the listeners (always: the tree may have changed even if these did not). The two sketch id sets keep
  /// their value when not given.
  void update({
    required List<BodyMeshDto> bodies,
    required Map<String, SketchGeometry3D> otherSketchGeometries,
    Set<String>? earlierSketchFeatureIds,
    Set<String>? laterSketchFeatureIds,
    List<AssemblyOccurrenceInstanceDto>? contextInstances,
    List<AssemblyBodyGeometryDto>? contextGeometry,
    List<String>? contextFocusedPath,
  }) {
    this.bodies = bodies;
    this.otherSketchGeometries = otherSketchGeometries;
    this.contextInstances = contextInstances ?? this.contextInstances;
    this.contextGeometry = contextGeometry ?? this.contextGeometry;
    this.contextFocusedPath = contextFocusedPath ?? this.contextFocusedPath;
    this.earlierSketchFeatureIds = earlierSketchFeatureIds ?? this.earlierSketchFeatureIds;
    this.laterSketchFeatureIds = laterSketchFeatureIds ?? this.laterSketchFeatureIds;
    notifyListeners();
  }
}

class SketchScreen extends StatefulWidget {
  /// Overridable for tests, so they don't talk to the real backend.
  final SketchController? controller;

  /// If set, this screen edits the Sketch with this id instead of creating
  /// a new one.
  final String? adoptSketchId;

  /// The standalone "2D Drawing" tool (floor plans and other Part-free
  /// drawings, reached from the app's own chooser screen rather than
  /// [PartScreen]) - true here means three things: this Sketch always
  /// stays on the flat 2D canvas ([_loadInitialOrbitViewPreference]'s own
  /// early-return - there's no Part/Body/plane context of its own to embed
  /// a 3D view of, unlike a Part-anchored Sketch, which now always opens in
  /// Orbit View instead); the hamburger menu's File section gains
  /// Save/Open/Exit entries for this Sketch's own local file, in place of
  /// the Part-level native file format a Part-anchored Sketch relies on
  /// instead (see [_saveStandaloneSketch]/[_openStandaloneSketch]/
  /// [_exitStandaloneSketch]); and the top-right Exit Sketch FAB an
  /// embedded Sketch shows instead is hidden (there's no File menu Exit
  /// there - see that FAB's own comment).
  final bool standalone;

  /// Stage 12 item 9: the existing solid's mesh edges, already projected
  /// onto this Sketch's plane by the caller ([PartScreen], which is the
  /// only place that has both the Part's mesh and the plane) - empty when
  /// there's nothing to show (e.g. an empty Part, or this screen reached
  /// outside [PartScreen] at all, such as in isolated tests).
  final List<((double, double), (double, double))> referenceGhostSegments;

  /// Phase 4.1/4.2: the same Part's Body meshes ([PartScreen]'s
  /// `_visibleBodies`), threaded in so the Orbit View toggle can show them
  /// shaded (not just [referenceGhostSegments]'s flat wireframe outline)
  /// behind the sketch's own geometry. Empty outside [PartScreen] (e.g.
  /// isolated tests), in which case the toggle simply shows no bodies.
  final List<BodyMeshDto> bodies;

  /// Sketcher-roadmap Phase 4.3 v1: [referenceGhostSegments]'s own pick
  /// targets - each existing Body vertex projected onto this Sketch's
  /// plane the same way, as `(bodyId, vertexIndex, x, y)` - so a dimension-
  /// mode tap near one can be resolved back to a real Body vertex and
  /// materialized as a Point (see [SketchController.
  /// pickReferenceGhostVertex]). Empty outside [PartScreen], same as
  /// [referenceGhostSegments].
  final List<(String, int, double, double)> referenceGhostVertices;

  /// Sketcher-roadmap Phase 4.3 v2: the whole-edge analogue of
  /// [referenceGhostVertices] - each existing Body edge's endpoints
  /// projected onto this Sketch's plane, as `(bodyId, edgeIndex,
  /// (startX,startY), (endX,endY))`, so a dimension-mode tap on the
  /// dashed ghost outline itself (not just one of its vertices) can be
  /// resolved back to a real Body edge and materialized as a Line (see
  /// [SketchController.pickReferenceGhostEdge]). Empty outside
  /// [PartScreen], same as [referenceGhostVertices].
  final List<(String, int, (double, double), (double, double))> referenceGhostEdges;

  /// Sketcher-roadmap Phase 4.3 v1: the owning Part's id and this Sketch's
  /// own SketchFeature id - both null unless this screen was opened from
  /// [PartScreen] (a bare Sketch reached via the standalone `/sketch` API,
  /// e.g. in isolated tests, has no Part/Bodies to reference at all).
  /// Threaded straight into [SketchController.adoptSketch] - see that
  /// method's own doc comment for why [pickReferenceGhostVertex] needs
  /// them.
  final String? documentPartId;
  final String? sketchFeatureId;

  /// On-device feedback (bug fix): this Sketch's own plane, fully oriented
  /// (flip/rotationQuarterTurns already applied - see [SketchPlaneBasis.
  /// oriented]/[SketchPlaneBasis.withOrientation]) - [PartScreen] already
  /// resolves this for a brand-new or re-opened Sketch either way (a fixed
  /// [ReferencePlaneKind] or a custom, Feature-anchored Plane), so it's
  /// threaded straight through here rather than re-derived. Lets Orbit View
  /// work for a custom-plane Sketch too, not just a fixed one - [_planeKind]
  /// alone (this Sketch's own `plane` API value) is null for a custom
  /// Plane, which used to silently make Orbit View (and, before it was
  /// removed, the old shaded-body backdrop) unreachable there entirely.
  /// Null outside [PartScreen] (e.g. isolated tests, or a fetch failure) -
  /// [_effectiveOrbitBasis] falls back to reconstructing a fixed plane's own
  /// basis from [_planeKind] in that case, same as before this existed.
  final SketchPlaneBasis? planeBasis;

  /// On-device feedback ("previously created sketches are not visible while
  /// orbiting, and should be - same as the Body hide/show button"): every
  /// other Sketch's already-resolved 3D geometry ([PartScreen]'s own
  /// `_visibleSketchGeometries`, which this Sketch's own entry is excluded
  /// from by the caller), threaded in as a static snapshot the same way
  /// [bodies] already is. Merged into [_embeddedSketchGeometries] and gated
  /// by the same [_referenceBodyHidden] toggle bodies use - "one toggle,
  /// give me a clear view of just the sketch I'm working on" now covers
  /// sibling sketches too, not just bodies. Empty outside [PartScreen], same
  /// as [bodies].
  final Map<String, SketchGeometry3D> otherSketchGeometries;

  /// X8 (F2): what [SketchReferenceSource.contextInstances] / [contextGeometry] / [contextFocusedPath] are, for a sketch opened
  /// without a source (tests). Empty: nothing around the focused Part to show.
  final List<AssemblyOccurrenceInstanceDto> contextInstances;
  final List<AssemblyBodyGeometryDto> contextGeometry;
  final List<String> contextFocusedPath;

  /// Bug report 2026-11-18, part B: builds the Part's feature tree for use inside the sketcher, so the sketcher does not need
  /// the tree's many parameters. `onClose` closes the tree (the sketcher's own button toggles it too). When given, a top-left
  /// button (`sketch-tree-fab`) opens it: on the phone it slides over the viewport, on the desktop it is a left pane beside
  /// the viewport. Null (the standalone 2D Drawing, tests) shows no button. Called on every rebuild of the screen, so the
  /// tree it returns follows [referenceSource] changes.
  final Widget Function(BuildContext context, VoidCallback onClose)? featureTreeBuilder;

  /// The current [bodies] / [otherSketchGeometries] while the sketch is open (see [SketchReferenceSource]). Null: the two
  /// snapshots above are used as given.
  final SketchReferenceSource? referenceSource;

  const SketchScreen({
    super.key,
    this.controller,
    this.adoptSketchId,
    this.referenceGhostSegments = const [],
    this.referenceGhostVertices = const [],
    this.referenceGhostEdges = const [],
    this.bodies = const [],
    this.documentPartId,
    this.sketchFeatureId,
    this.planeBasis,
    this.otherSketchGeometries = const {},
    this.contextInstances = const [],
    this.contextGeometry = const [],
    this.contextFocusedPath = const [],
    this.featureTreeBuilder,
    this.referenceSource,
    this.standalone = false,
  });

  @override
  State<SketchScreen> createState() => _SketchScreenState();
}

class _SketchScreenState extends State<SketchScreen> {
  late final SketchController _controller;

  /// Stage 12 item 9's Hide/Show Reference Body toggle - in-memory only,
  /// same as PartScreen's `_referencePlanesHidden`. Defaults to shown. On-
  /// device feedback: originally gated only `SketchCanvas`'s own projected
  /// ghost-wireframe overlay (2D canvas); now also gates the real body
  /// meshes `PartViewport` renders in Orbit View (`bodiesHidden`) - one
  /// toggle, "give me a clear view of just the sketch" either way.
  bool _referenceBodyHidden = false;

  /// X8: the View menu's "Other components" switch. Hides the faded assembly context only (not the focused Part's own bodies);
  /// session-only, shown again each time a sketch opens.
  bool _contextHidden = false;

  /// Whether the hamburger menu panel (see [_buildMenuPanel]) is open -
  /// plain state instead of Flutter's built-in [Scaffold.drawer]/[Drawer],
  /// which is always full-screen height by construction with no way to
  /// bound it - see [_buildMenuPanel]'s doc comment for why that mattered.
  bool _menuOpen = false;

  /// Whether the standalone 2D Drawing's File menu (Save / Open / Exit, top left) is open.
  bool _fileMenuOpen = false;

  /// Whether the feature tree ([SketchScreen.featureTreeBuilder]) is open: over the viewport on the phone, a left pane on the
  /// desktop. Session-only.
  bool _treeOpen = false;
  double _treePaneWidth = DesktopLeftPane.defaultWidth;

  List<BodyMeshDto> get _bodies => widget.referenceSource?.bodies ?? widget.bodies;
  List<AssemblyOccurrenceInstanceDto> get _contextInstances =>
      widget.referenceSource?.contextInstances ?? widget.contextInstances;
  List<AssemblyBodyGeometryDto> get _contextGeometry => widget.referenceSource?.contextGeometry ?? widget.contextGeometry;
  List<String> get _contextFocusedPath => widget.referenceSource?.contextFocusedPath ?? widget.contextFocusedPath;
  Map<String, SketchGeometry3D> get _otherSketchGeometries =>
      widget.referenceSource?.otherSketchGeometries ?? widget.otherSketchGeometries;

  void _onReferenceSourceChanged() {
    _controller.convertSourceSketchFeatureIds = widget.referenceSource?.earlierSketchFeatureIds;
    if (mounted) setState(() {});
  }

  /// The feature tree for [SketchScreen.featureTreeBuilder], with what Convert Entities needs handed down to it (bug report 2026-11-18 part C3,
  /// [TreeConvertPickScope]): in Convert mode the rows of the sketches earlier than this one can be picked (they stage the whole sketch), the later
  /// ones stay locked and say why. Outside Convert mode nothing changes.
  Widget _buildFeatureTree(BuildContext context) {
    final tree = widget.featureTreeBuilder!(context, () => setState(() => _treeOpen = false));
    final source = widget.referenceSource;
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) => TreeConvertPickScope(
        pick: _controller.mode == SketchMode.convert && source != null
            ? TreeConvertPick(
                pickable: source.earlierSketchFeatureIds ?? const {},
                picked: _controller.pendingConvertSketches.toSet(),
                later: source.laterSketchFeatureIds,
                laterReason: SketchController.convertSourceAfterSketchMessage,
                onPick: _controller.stageConvertSketch,
              )
            : null,
        child: tree,
      ),
    );
  }

  /// Stage 23f's View submenu controls - all in-memory only/session-only
  /// per the brief, with no `shared_preferences` persistence (unlike
  /// `viewport3d`'s analogous `ViewPreferences`).
  bool _constraintLabelsVisible = true;
  Color _canvasColor = SketchCanvas.defaultColor;

  /// Phase 4.2's Orbit View toggle: look-only, 2D editing stays disabled
  /// while active (see [_buildBaseLayer]'s doc comment). Session-only, same
  /// as the other view-preference fields above.
  bool _orbitViewActive = false;

  /// P19 on-device feedback: "the orbit button is supposed to swap between
  /// cursor control and orbit mode" - the FAB that used to enter/exit Orbit
  /// View outright (see the removed `_exitOrbitView`/`_enterOrbitView`'s own
  /// old doc comments in git history) is repurposed to toggle *this* once
  /// already inside Orbit View, rather than leaving it. True (the default
  /// on every fresh [_enterOrbitView]) drives [PartViewport]'s P16-P18
  /// cursor+ghost+commit interaction model (single-finger drag moves the
  /// draw/select cursor); false reverts [PartViewport] to plain camera
  /// orbiting with immediate tap-to-place/tap-to-select - exactly its
  /// pre-cursor-retrofit behaviour (single-finger drag orbits, a tap hits
  /// [_handleEmbeddedSketchTap]/[_handleEmbeddedSketchEntityTap] straight
  /// away) - so switching to Orbit sub-mode is a real "look around freely"
  /// mode, not merely a relabelled cursor mode. The device-wide "default
  /// sketcher" setting this FAB's own doc comment used to point to as "the
  /// only way back to the flat 2D canvas" has since been removed entirely
  /// (see [_loadInitialOrbitViewPreference]'s own doc comment) - Orbit View
  /// is now the only place a Part-anchored Sketch is ever edited, so there
  /// is no "back to the flat 2D canvas" to go to any more regardless.
  bool _orbitCursorActive = true;

  /// Lets [_returnOrbitToDefaultView] drive the embedded [PartViewport]'s
  /// own [PartViewportState.animateToPlane] - the only way to control its
  /// internally-owned [OrbitCamera] from outside (see
  /// `viewport3d/orbit_camera.dart`: no camera is ever injectable).
  final GlobalKey<PartViewportState> _orbitViewportKey = GlobalKey<PartViewportState>();

  /// On-device feedback: bodies are no longer shown behind the flat 2D
  /// canvas at all (see [_buildBaseLayer]'s own doc comment for why - a
  /// perspective-camera backdrop synced to an orthographic 2D canvas is a
  /// fundamentally unfixable mismatch, since `flutter_scene` has no
  /// orthographic camera) - Orbit View is now the only place a Sketch's
  /// real Body geometry is shown. [_orbitRenderMode]/[_orbitBodyColourHex]/
  /// [_orbitBodyOpacity] are Orbit View's own View preferences (see
  /// [_build3DViewMenu]), session-only like the 2D canvas's own view
  /// preferences above. [_orbitRenderMode] defaults to `shadedWithEdges`
  /// (on-device feedback: edges should be visible by default).
  /// [_orbitBodyOpacity] defaults to [kSketchEntryBodyOpacity] (60% transparent; 4.1 first asked for ~25%),
  /// overriding [ViewPreferences.defaultBodyOpacity]'s `1.0` rather than
  /// reusing the Part viewport's own persisted preference.
  ViewportRenderMode _orbitRenderMode = ViewportRenderMode.shadedWithEdges;
  String _orbitBodyColourHex = ViewPreferences.defaultBodyColourHex;
  double _orbitBodyOpacity = kSketchEntryBodyOpacity;

  /// Sketcher restructure Phase 2 follow-up (P8/P9): on-device feedback -
  /// now that real Bodies are visible behind the embedded sketch plane
  /// (previously an unfixable mismatch, see the doc comment above), the
  /// sketch plane's own translucent surface finally has something worth
  /// seeing through it, and grid lines give the plane visual structure now
  /// there's no flat canvas underneath it. Session-only, same convention as
  /// [_orbitRenderMode]/[_orbitBodyColourHex]/[_orbitBodyOpacity] just above.
  /// [_orbitGridVisible] defaults **on**, per the explicit ask.
  String _orbitCanvasColourHex = '#F2F2F2';
  double _orbitCanvasOpacity = 0.18;
  bool _orbitGridVisible = true;

  @override
  void initState() {
    super.initState();
    _controller = widget.controller ?? SketchController();
    widget.referenceSource?.addListener(_onReferenceSourceChanged);
    _controller.convertSourceSketchFeatureIds = widget.referenceSource?.earlierSketchFeatureIds;
    final adoptSketchId = widget.adoptSketchId;
    if (adoptSketchId != null) {
      _controller.adoptSketch(
        adoptSketchId,
        partId: widget.documentPartId,
        sketchFeatureId: widget.sketchFeatureId,
      );
    } else {
      _controller.ensureSketch();
    }
    _loadInitialOrbitViewPreference();
  }

  /// The device-wide "default sketcher" setting (CAD Settings' own
  /// SegmentedButton, backed by the now-removed `SketcherPreferences`) used
  /// to decide whether a newly opened Sketch started in Orbit View (the
  /// 3D-embedded sketcher) or the flat 2D canvas. Orbit View is now the
  /// only path for a Part-anchored Sketch - the 3D part design environment
  /// is meant to sketch directly in the same 3D viewport/camera as the rest
  /// of that environment, not on a flat 2D canvas underneath it. The flat
  /// 2D canvas remains [widget.standalone]'s own early-return below - it's
  /// the same widget the standalone "2D Drawing" tool builds on, which has
  /// no Part/Body/plane of its own to embed a 3D view of. Still loads
  /// [ViewPreferences] unconditionally (the main 3D viewport's own
  /// background colour/etc, read defensively since a bare, Part-less
  /// Sketch may never go through [PartScreen]'s own load) so
  /// [ViewPreferences.bgColourHex] reflects the real persisted value by the
  /// time [_buildBaseLayer] first reads it.
  Future<void> _loadInitialOrbitViewPreference() async {
    await ViewPreferences.load();
    await ControlsPreferences.load();
    // W1: the Offset tool's remembered Linked switch.
    await OffsetPreferences.load();
    if (!mounted || _orbitViewActive || widget.standalone) return;
    if (_effectiveOrbitBasis != null) {
      _enterOrbitView();
    } else {
      // Plane basis hasn't resolved yet (adoptSketch/ensureSketch is still
      // in flight) - retry once the controller notifies.
      _controller.addListener(_enterOrbitViewOncePlaneReadyIfPreferred);
    }
  }

  void _enterOrbitViewOncePlaneReadyIfPreferred() {
    if (!mounted || _orbitViewActive || _effectiveOrbitBasis == null) return;
    _controller.removeListener(_enterOrbitViewOncePlaneReadyIfPreferred);
    _enterOrbitView();
  }

  @override
  void dispose() {
    widget.referenceSource?.removeListener(_onReferenceSourceChanged);
    _controller.removeListener(_enterOrbitViewOncePlaneReadyIfPreferred);
    // Only dispose a controller this widget created itself - an injected
    // (e.g. test-owned, or PartScreen-owned) controller's lifecycle belongs
    // to its caller.
    if (widget.controller == null) {
      _controller.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Desktop input D3: the keyboard shortcuts, and the open sketch bar's
    // Enter / Esc (see [ToolPanelKeys]).
    // The system back button / gesture (Android) goes back one dimension step (editor to preview, preview to picking) like Esc, and only leaves
    // the sketch once there is nothing left to cancel.
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, child) => PopScope(
        canPop: !_controller.canCancelDimensionStep,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) _controller.cancelDimensionStep();
        },
        child: child!,
      ),
      child: CadShortcutScope(
        bindings: () => _shortcutBindings,
        child: ToolPanelKeyScope(registry: _toolPanelKeys, child: _buildScaffold(context)),
      ),
    );
  }

  /// Bug report 2026-11-18, part B: on the desktop the open feature tree is a left pane beside the viewport (as the Part
  /// screen's docked tree); on the phone it slides over the viewport instead (see the Stack in [_buildScaffold]).
  Widget _withDesktopTreePane(Widget viewport) {
    final builder = widget.featureTreeBuilder;
    if (builder == null || !_treeOpen || !_desktopLayout) return viewport;
    return Row(
      children: [
        DesktopLeftPane(
          width: _treePaneWidth,
          onResize: (delta) =>
              setState(() => _treePaneWidth = (_treePaneWidth + delta).clamp(DesktopLeftPane.minWidth, DesktopLeftPane.maxWidth)),
          child: _buildFeatureTree(context),
        ),
        Expanded(child: viewport),
      ],
    );
  }

  /// Desktop input D3: the open sketch bars' Enter / Esc targets.
  final ToolPanelKeyRegistry _toolPanelKeys = ToolPanelKeyRegistry();

  /// Desktop input D3: lets F zoom the flat 2D canvas to fit.
  final GlobalKey<SketchCanvasState> _canvasKey = GlobalKey<SketchCanvasState>();

  /// Desktop input D3 (`docs/desktop-input-scope.md` R3): this screen's
  /// shortcuts - the sketch tools, Esc / Enter / Delete / Ctrl+Z / Ctrl+A,
  /// F, and (in Orbit View, the 3D view) the view keys. A null entry is a
  /// shortcut that does nothing right now (the key is left alone).
  Map<CadShortcut, VoidCallback?> get _shortcutBindings {
    final controller = _controller;
    final orbit = _orbitViewActive ? _orbitViewportKey.currentState : null;
    final idle = !controller.busy;
    VoidCallback? view(StandardView standardView) =>
        orbit == null ? null : () => unawaited(orbit.animateToStandardView(standardView));
    VoidCallback? onOrbit(void Function(PartViewportState viewport) action) =>
        orbit == null ? null : () => action(orbit);
    VoidCallback? tool(SketchTool sketchTool) => idle ? () => controller.selectDrawTool(sketchTool) : null;
    return {
      CadShortcut.cancel: _onEscapeKey,
      CadShortcut.confirm: _toolPanelKeys.confirm ?? (controller.mode == SketchMode.draw ? controller.finishChain : null),
      CadShortcut.delete: controller.mode == SketchMode.select ? sketchDeleteAction(context, controller) : null,
      CadShortcut.undo: idle && controller.canUndo ? () => unawaited(controller.undo()) : null,
      CadShortcut.selectAll: idle ? controller.selectAll : null,
      CadShortcut.zoomToFit: orbit?.zoomToFit ?? _canvasKey.currentState?.zoomToFit,
      CadShortcut.viewFront: view(StandardView.front),
      CadShortcut.viewBack: view(StandardView.back),
      CadShortcut.viewLeft: view(StandardView.left),
      CadShortcut.viewRight: view(StandardView.right),
      CadShortcut.viewTop: view(StandardView.top),
      CadShortcut.viewBottom: view(StandardView.bottom),
      CadShortcut.viewIsometric: view(StandardView.isometric),
      CadShortcut.viewCube: orbit == null ? null : () => unawaited(_showViewCube(orbit)),
      CadShortcut.zoomIn: onOrbit((viewport) => viewport.zoomByStep(1 / kKeyboardZoomStep)),
      CadShortcut.zoomOut: onOrbit((viewport) => viewport.zoomByStep(kKeyboardZoomStep)),
      CadShortcut.rotateLeft: onOrbit((viewport) => viewport.orbitByDegrees(-kKeyboardOrbitDegrees, 0)),
      CadShortcut.rotateRight: onOrbit((viewport) => viewport.orbitByDegrees(kKeyboardOrbitDegrees, 0)),
      CadShortcut.rotateUp: onOrbit((viewport) => viewport.orbitByDegrees(0, -kKeyboardOrbitDegrees)),
      CadShortcut.rotateDown: onOrbit((viewport) => viewport.orbitByDegrees(0, kKeyboardOrbitDegrees)),
      CadShortcut.panLeft: onOrbit((viewport) => viewport.panByPixels(-kKeyboardPanPixels, 0)),
      CadShortcut.panRight: onOrbit((viewport) => viewport.panByPixels(kKeyboardPanPixels, 0)),
      CadShortcut.panUp: onOrbit((viewport) => viewport.panByPixels(0, -kKeyboardPanPixels)),
      CadShortcut.panDown: onOrbit((viewport) => viewport.panByPixels(0, kKeyboardPanPixels)),
      CadShortcut.sketchLine: tool(SketchTool.line),
      CadShortcut.sketchCircle: tool(SketchTool.circle),
      CadShortcut.sketchArc: tool(SketchTool.arc),
      CadShortcut.sketchRectangle: tool(SketchTool.rectangle),
      CadShortcut.sketchDimension: idle ? controller.enterDimensionMode : null,
      CadShortcut.sketchTrim: idle ? controller.enterTrimMode : null,
      CadShortcut.sketchConstruction:
          idle && controller.selectionSet.isNotEmpty ? () => unawaited(controller.toggleSelectedConstruction()) : null,
      CadShortcut.help: () => unawaited(showCadShortcutSheet(context, _shortcutBindings.keys)),
    };
  }

  /// Desktop input D5 (Space): the view cube over Orbit View, opened under the cursor.
  Future<void> _showViewCube(PartViewportState viewport) => showViewCube(
        context,
        anchor: viewport.viewCubeAnchor(),
        basis: viewport.viewCubeBasis(),
        onPick: (target) => unawaited(viewport.animateToViewCubeTarget(target)),
      );

  /// Esc: the open sketch bar's Cancel; else the dimension value being
  /// typed; else back to Select from any tool; else clear the selection.
  /// Never leaves the sketch (the Exit Sketch button does that).
  void _onEscapeKey() {
    final cancelPanel = _toolPanelKeys.cancel;
    if (cancelPanel != null) {
      cancelPanel();
      return;
    }
    final controller = _controller;
    if (controller.cancelDimensionStep()) {
      // An open dimension editor goes back to the live preview; a preview goes back to picking.
    } else if (controller.mode != SketchMode.select) {
      controller.exitToSelectMode();
    } else if (controller.selectionSet.isNotEmpty) {
      controller.closeRibbon();
    }
  }

  bool get _desktopLayout => LayoutModeScope.isDesktop(context);

  /// Desktop layout (D6): the draw and edit tools as a ribbon under the app bar, in place of the speed dial. Each
  /// button calls what the speed dial's entry calls.
  Widget _buildDesktopSketchRibbon(BuildContext context) {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        final controller = _controller;
        final idle = !controller.busy;
        RibbonCommand draw(String label, SketchTool tool, String svg) => RibbonCommand(
              label: label,
              svg: 'assets/icons/sketch_tools/$svg.svg',
              selected: controller.mode == SketchMode.draw && controller.activeTool == tool,
              onPressed: idle ? () => controller.selectDrawTool(tool) : null,
            );
        RibbonCommand mode(String label, String svg, SketchMode sketchMode, VoidCallback enter) => RibbonCommand(
              label: label,
              svg: svg,
              selected: controller.mode == sketchMode,
              onPressed: idle ? enter : null,
            );
        final tabs = [
          RibbonTabData(
            id: 'sketch',
            label: 'Sketch',
            groups: [
              RibbonGroup([
                draw('Line', SketchTool.line, 'sketch_tool_line'),
                draw('Circle', SketchTool.circle, 'sketch_tool_circle'),
                draw('Arc', SketchTool.arc, 'sketch_tool_arc'),
                draw('Rectangle', SketchTool.rectangle, 'sketch_tool_rectangle'),
                draw('Polygon', SketchTool.polygon, 'sketch_tool_polygon'),
                draw('Slot', SketchTool.slot, 'sketch_tool_slot'),
                draw('Ellipse', SketchTool.ellipse, 'sketch_tool_ellipse'),
                draw('Ellipse Arc', SketchTool.ellipseArc, 'sketch_tool_ellipse_arc'),
                draw('Spline', SketchTool.spline, 'sketch_tool_spline'),
                draw('Point', SketchTool.point, 'sketch_tool_point'),
                draw('Text', SketchTool.text, 'sketch_tool_text'),
              ]),
              RibbonGroup([
                mode('Dimension', 'assets/icons/actions/action_dimensions.svg', SketchMode.dimension, controller.enterDimensionMode),
                mode('Trim', 'assets/icons/actions/action_trim.svg', SketchMode.trim, controller.enterTrimMode),
                mode('Convert', 'assets/icons/actions/action_convert_entities.svg', SketchMode.convert, controller.enterConvertEntitiesMode),
                mode('Offset', 'assets/icons/ribbon/ribbon_offset.svg', SketchMode.offset, controller.enterOffsetMode),
                mode('Pattern', 'assets/icons/feature/feature_pattern.svg', SketchMode.pattern, controller.enterPatternMode),
              ]),
              RibbonGroup([
                RibbonCommand(
                  label: 'Construct',
                  icon: Icons.format_line_spacing,
                  tooltip: 'Make the selection construction geometry (or back)',
                  onPressed: idle && controller.selectionSet.isNotEmpty
                      ? () => unawaited(controller.toggleSelectedConstruction())
                      : null,
                ),
                // A mouse drags by pressing on an entity and moving; the toggle is for a touch.
                if (!LayoutModeScope.mouseActiveOf(context))
                RibbonCommand(
                  label: 'Drag',
                  svg: 'assets/icons/sketchbar/sketchbar_drag_mode.svg',
                  tooltip: 'Drag mode: move entities by dragging them',
                  selected: controller.dragModeEnabled,
                  onPressed: controller.mode == SketchMode.select ? controller.toggleDragMode : null,
                ),
                RibbonCommand(
                  label: 'Inference',
                  icon: controller.inferenceSuppressed ? Icons.link_off : Icons.link,
                  tooltip: controller.inferenceSuppressed
                      ? 'Auto-inference off - click to re-enable'
                      : 'Auto-inference on - click to suppress for this tool',
                  selected: !controller.inferenceSuppressed,
                  onPressed: controller.mode == SketchMode.draw ? controller.toggleInferenceSuppressed : null,
                ),
              ]),
            ],
          ),
        ];
        return DesktopRibbon(tabs: tabs, selectedId: 'sketch', onSelect: (_) {}, showTabStrip: false);
      },
    );
  }

  /// The status bar: the tool in use and whether the sketch is fully constrained.
  Widget _buildDesktopSketchStatusBar() {
    return AnimatedBuilder(
      animation: _controller,
      builder: (context, _) {
        final controller = _controller;
        final tool = switch (controller.mode) {
          SketchMode.select => 'Select',
          SketchMode.draw => 'Draw: ${controller.activeTool.name}',
          SketchMode.dimension => 'Dimension',
          SketchMode.trim => 'Trim / Extend',
          SketchMode.convert => 'Convert entities',
          SketchMode.offset => 'Offset',
          SketchMode.pattern => 'Pattern / Mirror',
        };
        final selected = controller.selectionSet.length;
        return DesktopStatusBar(
          left: [
            selected == 0 ? tool : '$tool   |   $selected selected',
            if (controller.busy) 'Working…',
          ],
          right: [
            if (controller.hasGeometry) (controller.isUnderConstrained ? 'Under-constrained' : 'Fully constrained'),
            _orbitViewActive ? '3D view' : '2D view',
          ],
        );
      },
    );
  }

  Widget _buildScaffold(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        toolbarHeight: _desktopLayout ? kDesktopBarHeight : null,
        leading: DidsaLogoButton(height: _desktopLayout ? 24 : 32),
        leadingWidth: _desktopLayout ? 84 : 100,
        centerTitle: false,
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            // The constraint-state indicator - icon only, no label (moved
            // out of the canvas overlay, where it used to sit behind the
            // Exit Sketch FAB). Shown whenever there's actually some drawn
            // geometry to have a constraint state at all (see
            // SketchController.hasGeometry's doc comment for why that check
            // matters) - open padlock while under-constrained, closed once
            // the most recent solve reports dof == 0. Bug-fix: this used to
            // hide entirely while under-constrained, which left no way to
            // tell "under-constrained" apart from "the indicator hasn't
            // caught up yet" purely by looking at the title bar.
            AnimatedBuilder(
              animation: _controller,
              builder: (context, _) {
                if (!_controller.hasGeometry) return const SizedBox.shrink();
                final underConstrained = _controller.isUnderConstrained;
                return Padding(
                  padding: const EdgeInsets.only(right: 8),
                  child: SvgPicture.asset(
                    underConstrained
                        ? 'assets/icons/sketchbar/sketchbar_lock_partial.svg'
                        : 'assets/icons/sketchbar/sketchbar_lock_full.svg',
                    key: ValueKey(underConstrained ? 'lock-indicator-partial' : 'lock-indicator-full'),
                    width: 24,
                    height: 24,
                    colorFilter: ColorFilter.mode(
                      Theme.of(context).colorScheme.onSurface,
                      BlendMode.srcIn,
                    ),
                  ),
                );
              },
            ),
            // Bug-fix: plain Text in a mainAxisSize.min Row has no way to
            // shrink, so on a narrow/large-text-scale device it could push
            // the whole title past the AppBar's available width and trip a
            // RenderFlex overflow. Flexible+ellipsis lets it shrink instead.
            Flexible(
              child: Text(
                // Two tools share this screen, so each says which it is.
                widget.standalone ? 'DIDSA-CAD 2D Drawing' : 'DIDSA-CAD Sketch',
                textAlign: TextAlign.right,
                overflow: TextOverflow.ellipsis,
                maxLines: 1,
              ),
            ),
          ],
        ),
        actions: [
          if (_desktopLayout && !widget.standalone)
            TextButton.icon(
              key: const ValueKey('desktop-exit-sketch'),
              onPressed: () => Navigator.of(context).pop(),
              icon: const Icon(Icons.logout, size: 18),
              label: const Text('Exit Sketch'),
            ),
          // On-device feedback ("there are occasions when the sketch is
          // wrong and the next draw causes it to solve correctly... add a
          // Re-solve button"): placed left of Undo per that same feedback.
          // Always visible (like Undo), disabled only while busy - unlike
          // Undo there's no stack-empty state to gate on, a re-solve is
          // always a valid thing to ask for.
          AnimatedBuilder(
            animation: _controller,
            builder: (context, _) => IconButton(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              icon: Icon(
                Icons.autorenew,
                size: 26,
                color: _controller.busy
                    ? Theme.of(context).disabledColor
                    : Theme.of(context).colorScheme.onSurface,
              ),
              tooltip: 'Re-solve',
              onPressed: _controller.busy ? null : _controller.resolve,
            ),
          ),
          // Stage 19b item 4: always visible, disabled once the undo stack
          // is empty.
          AnimatedBuilder(
            animation: _controller,
            builder: (context, _) => IconButton(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              icon: SvgPicture.asset(
                'assets/icons/sketchbar/sketchbar_undo.svg',
                width: 30,
                height: 30,
                colorFilter: ColorFilter.mode(
                  _controller.canUndo
                      ? Theme.of(context).colorScheme.onSurface
                      : Theme.of(context).disabledColor,
                  BlendMode.srcIn,
                ),
              ),
              tooltip: withShortcut('Undo', CadShortcut.undo),
              onPressed: _controller.canUndo ? _controller.undo : null,
            ),
          ),
          // Stage 19b item 5: only shown in select mode - greyed out/hidden
          // in draw mode, where there's nothing to multi-select onto.
          AnimatedBuilder(
            animation: _controller,
            builder: (context, _) {
              if (_controller.mode != SketchMode.select) return const SizedBox.shrink();
              return IconButton(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                icon: SvgPicture.asset(
                  'assets/icons/sketchbar/sketchbar_select_all.svg',
                  width: 30,
                  height: 30,
                  colorFilter: ColorFilter.mode(
                    Theme.of(context).colorScheme.onSurface,
                    BlendMode.srcIn,
                  ),
                ),
                tooltip: withShortcut('Select all', CadShortcut.selectAll),
                onPressed: _controller.selectAll,
              );
            },
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            AnimatedBuilder(
              animation: _controller,
              builder: (context, _) {
                if (_controller.errorMessage == null) return const SizedBox.shrink();
                return Container(
                  width: double.infinity,
                  color: Colors.red.shade100,
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                  child: Text(
                    _controller.errorMessage!,
                    style: TextStyle(color: Colors.red.shade900),
                  ),
                );
              },
            ),
            _ReferenceHealthBanner(controller: _controller),
            if (_desktopLayout) _buildDesktopSketchRibbon(context),
            Expanded(
              child: _withDesktopTreePane(
Stack(
                children: [
                  // On-device feedback: this used to be called directly
                  // (unwrapped) here, so it only ever reflected
                  // _controller's state as of this Stack's *last* rebuild -
                  // in particular, _controller.plane is still null on the
                  // very first synchronous build (ensureSketch/adoptSketch
                  // resolves asynchronously), so the body backdrop's
                  // showBodyBackdrop check always failed on first load and
                  // nothing here re-evaluated it once plane actually
                  // resolved, unless something else (e.g. toggling Orbit
                  // View) happened to force a whole-screen rebuild first -
                  // exactly the reported "wasn't visible until I entered
                  // the 3D view mode" bug.
                  AnimatedBuilder(
                    animation: _controller,
                    builder: (context, _) => _buildBaseLayer(),
                  ),
                  // Top-right: Exit Sketch (most prominent/most reached-for
                  // action, embedded/Part-anchored sketches only - see the
                  // FAB's own comment below) plus the optional
                  // reference-body visibility toggle.
                  Positioned(
                    top: 8,
                    right: 8,
                    child: SafeArea(
                      bottom: false,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          // Embedded (Part-anchored) only - reached via
                          // `Navigator.push` from `PartScreen`, so `.pop()`
                          // always has this Sketch's own route to return
                          // through. The standalone "2D Drawing" tool has no
                          // equivalent FAB - its File menu's Exit entry
                          // (`_buildStandaloneFileMenu`) is the only exit
                          // path there, since a bare `.pop()` here would have
                          // nothing left on the stack to return to.
                          if (!widget.standalone && !_desktopLayout)
                            FloatingActionButton.small(
                              heroTag: 'exit-sketch-fab',
                              tooltip: 'Exit Sketch',
                              onPressed: () => Navigator.of(context).pop(),
                              child: SvgPicture.asset(
                                'assets/icons/sketchbar/sketchbar_exit.svg',
                                width: 30,
                                height: 30,
                                colorFilter: ColorFilter.mode(
                                  Theme.of(context).colorScheme.onPrimaryContainer,
                                  BlendMode.srcIn,
                                ),
                              ),
                            ),
                          if (widget.referenceGhostSegments.isNotEmpty || _otherSketchGeometries.isNotEmpty) ...[
                            // No gap when Exit Sketch above is hidden (desktop, standalone).
                            if (!widget.standalone && !_desktopLayout) const SizedBox(height: 8),
                            FloatingActionButton.small(
                              heroTag: 'reference-body-visibility-fab',
                              // On-device feedback: this toggle now also
                              // covers [widget.otherSketchGeometries] (see
                              // its own doc comment) - kept the same
                              // tooltip/icon pair rather than a third state,
                              // since "reference body" already reads as
                              // shorthand for "everything else in the model
                              // shown for context" to anyone using it.
                              tooltip:
                                  _referenceBodyHidden ? 'Show Reference Body' : 'Hide Reference Body',
                              onPressed: () => setState(() => _referenceBodyHidden = !_referenceBodyHidden),
                              child: SvgPicture.asset(
                                _referenceBodyHidden
                                    ? 'assets/icons/sketchbar/sketchbar_show_reference_body.svg'
                                    : 'assets/icons/sketchbar/sketchbar_hide_reference_body.svg',
                                width: 30,
                                height: 30,
                                colorFilter: ColorFilter.mode(
                                  Theme.of(context).colorScheme.onPrimaryContainer,
                                  BlendMode.srcIn,
                                ),
                              ),
                            ),
                          ],
                          // P19 on-device feedback: only offered once Orbit
                          // View is actually active - with the FAB's old
                          // enter/exit role gone (see [_orbitCursorActive]'s
                          // own doc comment), there's nothing here to toggle
                          // while still on the flat 2D canvas.
                          if (_orbitViewActive)
                            Padding(
                              padding: const EdgeInsets.only(top: 8),
                              child: FloatingActionButton.small(
                                heroTag: 'orbit-view-toggle-fab',
                                tooltip: _orbitCursorActive ? 'Switch to Orbit' : 'Switch to Cursor',
                                // P19 on-device feedback: "colours are
                                // reversed, when on looks off" - highlighted
                                // (primary) now means the orbit *icon*
                                // itself is genuinely active (orbit
                                // sub-mode), not cursor sub-mode (the
                                // default, unhighlighted state).
                                backgroundColor: _orbitCursorActive ? null : Theme.of(context).colorScheme.primary,
                                foregroundColor:
                                    _orbitCursorActive ? null : Theme.of(context).colorScheme.onPrimary,
                                onPressed: () => setState(() => _orbitCursorActive = !_orbitCursorActive),
                                child: SvgPicture.asset(
                                  'assets/icons/sketchbar/sketchbar_orbit_view.svg',
                                  width: 30,
                                  height: 30,
                                  colorFilter: ColorFilter.mode(
                                    _orbitCursorActive
                                        ? Theme.of(context).colorScheme.onPrimaryContainer
                                        : Theme.of(context).colorScheme.onPrimary,
                                    BlendMode.srcIn,
                                  ),
                                ),
                              ),
                            ),
                          // Sketcher restructure Phase 2: moved here from the
                          // bottom-right FAB slot, which now shows the
                          // (restricted) tool speed dial instead of this
                          // button while Orbit View is interactive - see
                          // [_buildBaseLayer]'s own doc comment.
                          if (_orbitViewActive)
                            Padding(
                              padding: const EdgeInsets.only(top: 8),
                              child: FloatingActionButton.small(
                                heroTag: 'orbit-return-to-default-fab',
                                tooltip: 'Return to Default View',
                                onPressed: _returnOrbitToDefaultView,
                                child: SvgPicture.asset(
                                  'assets/icons/sketchbar/sketchbar_reset_view.svg',
                                  width: 30,
                                  height: 30,
                                  colorFilter: ColorFilter.mode(
                                    Theme.of(context).colorScheme.onPrimaryContainer,
                                    BlendMode.srcIn,
                                  ),
                                ),
                              ),
                            ),
                          // Bug report 2026-11-18: the view options (render mode, colours, grid, constraint labels) open from a
                          // Visibility button here with the other FABs, under Reset view, as the 3D viewport's do - not from a
                          // hamburger in the top-left corner. The panel opens beside this column.
                          Padding(
                            padding: const EdgeInsets.only(top: 8),
                            child: FloatingActionButton.small(
                              key: const ValueKey('sketch-visibility-fab'),
                              heroTag: 'sketch-visibility-fab',
                              tooltip: 'Visibility',
                              backgroundColor: _menuOpen ? Theme.of(context).colorScheme.primary : null,
                              foregroundColor: _menuOpen ? Theme.of(context).colorScheme.onPrimary : null,
                              onPressed: () => setState(() {
                                _menuOpen = !_menuOpen;
                                _fileMenuOpen = false;
                              }),
                              child: Badge(
                                isLabelVisible: _referenceBodyHidden,
                                smallSize: 8,
                                child: const Icon(Icons.visibility_outlined),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  // Top-left: the menu FAB, matching the 3D viewport screen's
                  // hamburger-fab position exactly (rather than just its
                  // "stacked small FAB" style) - rendered *before* SketchRibbon
                  // below, so the ribbon (the contextual selection drawer)
                  // sits in front of it and covers it whenever the ribbon is
                  // showing over the same top-left corner, rather than the
                  // FAB floating on top of the ribbon's content.
                  // The standalone 2D Drawing's own File menu (Save / Open / Exit): it has no Part screen's File menu to use.
                  // A Part-anchored sketch has nothing here - its view options are under the Visibility button, top right.
                  if (widget.standalone)
                    Positioned(
                      top: 8,
                      left: 8,
                      child: SafeArea(
                        bottom: false,
                        child: FloatingActionButton.small(
                          key: const ValueKey('sketch-file-fab'),
                          heroTag: 'sketch-file-fab',
                          tooltip: 'File',
                          onPressed: () => setState(() {
                            _fileMenuOpen = !_fileMenuOpen;
                            _menuOpen = false;
                          }),
                          child: const Icon(Icons.folder_outlined),
                        ),
                      ),
                    ),
                  // Bug report 2026-11-18, part B: the Part's feature tree, opened from this button (only when the owner gave a
                  // builder). Rendered before the ribbon, like the File button, so the ribbon sits in front when it shows.
                  if (widget.featureTreeBuilder != null)
                    Positioned(
                      top: 8,
                      left: widget.standalone ? 56 : 8,
                      child: SafeArea(
                        bottom: false,
                        child: FloatingActionButton.small(
                          key: const ValueKey('sketch-tree-fab'),
                          heroTag: 'sketch-tree-fab',
                          tooltip: 'Feature tree',
                          backgroundColor: _treeOpen ? Theme.of(context).colorScheme.primary : null,
                          foregroundColor: _treeOpen ? Theme.of(context).colorScheme.onPrimary : null,
                          onPressed: () => setState(() => _treeOpen = !_treeOpen),
                          child: const SvgIcon('assets/icons/feature/feature_tree.svg'),
                        ),
                      ),
                    ),
                  Positioned.fill(child: SketchRibbon(controller: _controller)),
                  // 3D-viewport Text tool round
                  // (`docs/text-tool-3d-viewport-scope.md` §2.3): the Text
                  // tool's own configuring bar - see [TextValueBar]'s own
                  // doc comment for why it's independent of the mode-keyed
                  // `bar` switch below (Text editing happens in ordinary
                  // Select mode, not a dedicated [SketchMode]).
                  // `Positioned.fill` for the same reason [PatternValueBar]
                  // needs it - see the mode-keyed `bar` switch's own doc
                  // comment on `usesResizableToolPanel`.
                  Positioned.fill(child: TextValueBar(controller: _controller)),
                  // The phone's feature tree slides over the viewport; on the desktop it is a pane beside it (_buildScaffold).
                  if (_treeOpen && widget.featureTreeBuilder != null && !_desktopLayout)
                    Positioned.fill(
                      child: TweenAnimationBuilder<double>(
                        key: const ValueKey('sketch-tree-overlay'),
                        tween: Tween(begin: -1, end: 0),
                        duration: const Duration(milliseconds: 200),
                        curve: Curves.easeOut,
                        builder: (context, dx, child) => FractionalTranslation(translation: Offset(dx, 0), child: child),
                        child: _buildFeatureTree(context),
                      ),
                    ),
                  // Tap-outside barrier: while the FAB menu is open, any tap
                  // outside the FAB itself (which sits above this in the
                  // Stack, so remains tappable) closes the menu instead of
                  // reaching the canvas underneath.
                  AnimatedBuilder(
                    animation: _controller,
                    builder: (context, _) {
                      if (_controller.fabMenu == FabMenuState.closed) {
                        return const SizedBox.shrink();
                      }
                      return Positioned.fill(
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: _controller.closeFabMenu,
                          child: const SizedBox.expand(),
                        ),
                      );
                    },
                  ),
                  // Bottom-right: the draw/dimension tool speed dial -
                  // sketcher restructure Phase 2: shown in Orbit View too
                  // now that it's genuinely interactive; P20: every tool
                  // except Text now works there (see [SketchSpeedDial.
                  // restrictToEmbeddedTools]). The "Return to Default View"
                  // button that used to occupy this slot while look-only
                  // moved to the top-right FAB column, next to the
                  // orbit/cursor toggle.
                  Positioned(
                    right: 16,
                    bottom: 16,
                    // On-device feedback ("when using the text edit tool
                    // bar, the 'drag toggle' and 'new(+)' FABs should be
                    // hidden"): this FAB and the drag-mode toggle FAB below
                    // both hide while [TextValueBar] is open - picking a
                    // new draw tool or toggling drag mode mid-edit would
                    // abandon the bar's own context for no benefit, and the
                    // corner/center handles stay draggable throughout
                    // regardless (see [TextValueBar]'s own doc comment -
                    // dragging them was never gated on the bar being open
                    // in the first place, only on Select mode + drag mode,
                    // both still reachable with the handles themselves
                    // still visible).
                    child: AnimatedBuilder(
                      animation: _controller,
                      builder: (context, _) {
                        if (_controller.textBarTextId != null || _desktopLayout) return const SizedBox.shrink();
                        return SketchSpeedDial(controller: _controller, restrictToEmbeddedTools: _orbitViewActive);
                      },
                    ),
                  ),
                  // Drag-mode toggle FAB, bottom-left: replaces the old
                  // timing-based "double-tap/double-click to drag" gesture
                  // (too many false positives - a plain select-tap followed
                  // by an ordinary drag-intent tap was easily misread as the
                  // second half of a double-click). While toggled on, the
                  // canvas grabs whatever's under the cursor on the very
                  // next pointer-down instead of waiting for a second tap.
                  // Select-mode only, same gating as the "select all"
                  // button above - there's nothing draggable in draw/
                  // dimension mode.
                  //
                  // Bug-fix: bottom:16 used to sit directly on top of
                  // PlaneIndicator (SketchCanvas's own bottom-left plane/axis
                  // triad, also anchored bottom:8/left:8 - see
                  // sketch_canvas.dart's Positioned around its own Stack) -
                  // raised well above the triad's ~40px footprint to clear it.
                  Positioned(
                    left: 16,
                    bottom: 72,
                    child: AnimatedBuilder(
                      animation: _controller,
                      builder: (context, _) {
                        // P24 (2D-sketcher feature parity): reachable in
                        // Orbit View too now, but only in cursor sub-mode -
                        // orbit sub-mode has no cursor to grab with (see
                        // [_orbitCursorActive]'s own doc comment).
                        //
                        // On-device feedback ("when using the text edit
                        // tool bar, the 'drag toggle' ... FAB should be
                        // hidden. Dragging the centre and corner nodes
                        // can be done outside of the edit tool when they
                        // ... are visible"): also hidden while
                        // [TextValueBar] is open - see the speed-dial
                        // FAB's own identical gate above. Per that same
                        // feedback, the corner/center handles are meant
                        // to stay draggable *outside* the bar (before
                        // opening it, or after closing it via Done) -
                        // this only hides the *toggle*, not drag mode
                        // itself, so a drag already in progress or
                        // already-on drag mode from before opening the
                        // bar is unaffected; toggling it on fresh
                        // requires closing the bar first.
                        if (_desktopLayout ||
                            _controller.mode != SketchMode.select ||
                            (_orbitViewActive && !_orbitCursorActive) ||
                            _controller.textBarTextId != null) {
                          return const SizedBox.shrink();
                        }
                        final active = _controller.dragModeEnabled;
                        final theme = Theme.of(context);
                        return FloatingActionButton.small(
                          heroTag: 'drag-mode-fab',
                          tooltip: active ? 'Drag mode on - tap to turn off' : 'Drag mode off - tap to drag entities',
                          backgroundColor: active ? theme.colorScheme.primary : null,
                          foregroundColor: active ? theme.colorScheme.onPrimary : null,
                          onPressed: _controller.toggleDragMode,
                          child: SvgPicture.asset(
                            'assets/icons/sketchbar/sketchbar_drag_mode.svg',
                            width: 30,
                            height: 30,
                            colorFilter: ColorFilter.mode(
                              active ? theme.colorScheme.onPrimary : theme.colorScheme.onPrimaryContainer,
                              BlendMode.srcIn,
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                  // Session N (auto-constraint inference round): live
                  // inference suppression toggle. Product decision: this
                  // touch-first app has no keyboard modifier to hold for a
                  // one-placement suppress, so a sticky FAB toggle (same
                  // "stays on until tapped again" shape as
                  // [dragModeEnabled]) is the whole mechanism - suppresses
                  // every live auto-constraint kind while a sketch drawing
                  // tool is active, Horizontal/Vertical included (see
                  // [SketchController.inferenceSuppressed]'s own doc
                  // comment), not just the newer parallel/perpendicular/
                  // tangent/point-on-curve kinds.
                  //
                  // On-device feedback: was left:16/bottom:72 (sharing the
                  // drag-mode FAB's corner, mode-gated so the two never show
                  // at once) - partially hidden there. Moved to sit directly
                  // below SketchCanvas's own "Zoom to fit" IconButton
                  // (top:72/left:8 in sketch_canvas.dart) instead, same
                  // left:8/64px-increment stacking convention that corner
                  // already uses (see that button's own bug-fix comment for
                  // the "Menu" FAB it clears at top:8) - both Positioned in
                  // the same full-screen coordinate space, so top:136 here
                  // lands immediately underneath it.
                  Positioned(
                    left: 8,
                    top: 136,
                    child: AnimatedBuilder(
                      animation: _controller,
                      builder: (context, _) {
                        if (_desktopLayout || _controller.mode != SketchMode.draw) {
                          return const SizedBox.shrink();
                        }
                        final suppressed = _controller.inferenceSuppressed;
                        final theme = Theme.of(context);
                        return FloatingActionButton.small(
                          heroTag: 'inference-suppress-fab',
                          tooltip: suppressed
                              ? 'Auto-inference off - tap to re-enable'
                              : 'Auto-inference on - tap to suppress for this tool',
                          backgroundColor: suppressed ? theme.colorScheme.surfaceContainerHighest : theme.colorScheme.primary,
                          foregroundColor: suppressed ? theme.colorScheme.onSurfaceVariant : theme.colorScheme.onPrimary,
                          onPressed: _controller.toggleInferenceSuppressed,
                          child: Icon(suppressed ? Icons.link_off : Icons.link),
                        );
                      },
                    ),
                  ),
                  // Construction-method/dimension picker: flies up from the
                  // bottom whenever draw or dimension mode is active,
                  // non-modal so taps still reach the canvas underneath (see
                  // SketchConstructionMethodBar's own doc comment for why).
                  Positioned.fill(
                    child: AnimatedBuilder(
                      animation: _controller,
                      builder: (context, _) {
                        final mode = _controller.mode;
                        // Every tool gets a fly-up bar (with its own Exit
                        // button and contextual tooltip) while active -
                        // SketchTool.point has no construction-method
                        // choice, so SketchConstructionMethodBar shows a
                        // plain "Tap to place a point" message instead of
                        // chips, but the bar (and its Exit button) still
                        // appears. On-device feedback ("the tick/FAB confirm
                        // button should live in the flyup ribbon instead of
                        // a FAB, for every tool"): Trim/Extend and Convert
                        // Entities used to have no bar of their own at all
                        // (their only affordance was the FAB tick plus the
                        // mode-label pill this Stack used to also render) -
                        // both get one now, same as every other tool, so
                        // [visible] is simply "any mode but Select" and the
                        // old FAB tick is gone entirely (see
                        // sketch_speed_dial.dart).
                        //
                        // P26 (on-device feedback: "missing option to change
                        // number of sides of polygon", "missing finish
                        // button on tools"): now shown in Orbit View too -
                        // Polygon's side-count stepper/guide-circle toggle
                        // and every tool's own Exit button live only in this
                        // bar, and P20 already opened every one of these
                        // tools up to Orbit View without bringing this along.
                        // P38: Dimension mode's own bar shown in Orbit View
                        // too now - SketchDimensionBar has no ViewTransform/
                        // 2D-canvas dependency of its own (a plain
                        // screen-space overlay, same as SketchRibbon already
                        // is), so nothing here needed to change beyond
                        // dropping this gate.
                        final visible = mode != SketchMode.select;
                        // Bug fix (on-device feedback: "confirm selection >
                        // nothing happens, no toolbar appears"): this whole
                        // area used to be a shrink-wrapped `Positioned(left,
                        // right, bottom)` with no `top`, sized purely by its
                        // child's own intrinsic (content) height - fine for
                        // every other bar here (a plain fixed-height
                        // `SafeArea > Material` shell), but [PatternValueBar]
                        // was rebuilt on the shared [ResizableToolPanel]
                        // (see that class's own doc comment), which needs a
                        // genuinely *bounded* incoming height (a
                        // `LayoutBuilder` computing its own pull-to-resize
                        // fraction against it, then self-aligning to the
                        // bottom) - unbounded height there throws a layout
                        // exception, which silently aborted this whole
                        // subtree's build, so nothing at all appeared once
                        // picking finished and the value bar tried to show.
                        // Fixed by making the enclosing [Positioned] fill the
                        // whole body (see its own now-`Positioned.fill`
                        // above) and wrapping every *other* bar in its own
                        // bottom-`Align` here, to keep their previous
                        // shrink-wrapped-to-content sizing/positioning
                        // unchanged - only the [ResizableToolPanel]-based bar
                        // wants the full height, since it already aligns
                        // itself to the bottom internally.
                        final usesResizableToolPanel =
                            (mode == SketchMode.pattern && _controller.patternPreviewTargets != null) ||
                                mode == SketchMode.offset ||
                                mode == SketchMode.convert;
                        final bar = switch (mode) {
                          SketchMode.dimension => SketchDimensionBar(controller: _controller),
                          SketchMode.offset => _controller.offsetPreviewTargets != null
                              ? OffsetValueBar(controller: _controller)
                              : OffsetPickBar(controller: _controller),
                          SketchMode.pattern => usesResizableToolPanel
                              ? PatternValueBar(controller: _controller)
                              : PatternPickBar(controller: _controller),
                          SketchMode.trim => SketchTrimBar(controller: _controller),
                          SketchMode.convert => SketchConvertBar(controller: _controller),
                          _ => SketchConstructionMethodBar(controller: _controller),
                        };
                        final positionedBar =
                            usesResizableToolPanel ? bar : Align(alignment: Alignment.bottomCenter, child: bar);
                        return IgnorePointer(
                          ignoring: !visible,
                          child: AnimatedSlide(
                            duration: const Duration(milliseconds: 200),
                            curve: Curves.easeOut,
                            offset: visible ? Offset.zero : const Offset(0, 1),
                            child: AnimatedOpacity(
                              duration: const Duration(milliseconds: 200),
                              opacity: visible ? 1 : 0,
                              child: positionedBar,
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                  // Hamburger menu overlay - a scrim (tap to close) plus a
                  // bounded panel, anchored top-left below the AppBar/menu
                  // FAB. Deliberately *not* Scaffold's built-in [Drawer]:
                  // that widget is always full-screen height by
                  // construction (no `height`/bounding parameter exists),
                  // so a previous fix that only padded its *content* down
                  // still left the panel's own Material surface spanning
                  // the whole screen. Living inside this body Stack (which
                  // Scaffold already positions strictly below the AppBar)
                  // means the top can never cover the title bar/DIDSA logo
                  // without any padding hack, and the height cap below
                  // keeps the bottom well short of full-screen (around
                  // mid-screen at most, hugging its actually-short content
                  // in practice).
                  if (_menuOpen || _fileMenuOpen)
                    Positioned.fill(
                      child: Stack(
                        children: [
                          Positioned.fill(
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: () => setState(() {
                                _menuOpen = false;
                                _fileMenuOpen = false;
                              }),
                              child: Container(color: Colors.black45),
                            ),
                          ),
                          Positioned(
                            // Visibility: beside the top-right FAB column. File (standalone): under its top-left button.
                            top: _fileMenuOpen ? 56 : 8,
                            left: _fileMenuOpen ? 8 : null,
                            right: _fileMenuOpen ? null : 64,
                            child: ConstrainedBox(
                              constraints: BoxConstraints(
                                maxWidth: 220,
                                maxHeight: MediaQuery.of(context).size.height * 0.5,
                              ),
                              child: Material(
                                elevation: 8,
                                borderRadius: BorderRadius.circular(8),
                                clipBehavior: Clip.antiAlias,
                                child: _buildMenuPanel(context),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              )),
            ),
            if (_desktopLayout) _buildDesktopSketchStatusBar(),
          ],
        ),
      ),
    );
  }

  /// The Sketch plane this screen is editing, resolved to one of the three
  /// fixed [ReferencePlaneKind]s - null before `ensureSketch`/`adoptSketch`
  /// resolves, or for a custom-plane Sketch (no `orientationFacingPlane`
  /// equivalent yet for those).
  ReferencePlaneKind? get _planeKind => referencePlaneKindFromApiValue(_controller.plane);

  /// On-device feedback (bug fix): the basis Orbit View actually renders/
  /// animates against - prefers [SketchScreen.planeBasis] (correct for both
  /// a fixed and a custom plane), falling back to reconstructing a fixed
  /// plane's own oriented basis from [_planeKind] when it's null (isolated
  /// tests, or [PartScreen] couldn't resolve one) - null only when neither
  /// resolves, same "nothing to orbit toward" case [_planeKind] alone used
  /// to be the sole gate for.
  SketchPlaneBasis? get _effectiveOrbitBasis {
    final basis = widget.planeBasis;
    if (basis != null) return basis;
    final planeKind = _planeKind;
    if (planeKind == null) return null;
    return SketchPlaneBasis.oriented(
      planeKind,
      flip: _controller.flip,
      rotationQuarterTurns: _controller.rotationQuarterTurns,
    );
  }

  /// Phase 4.1/4.2, on-device feedback round: the Stack's base layer.
  ///
  /// While [_orbitViewActive]: a 3D [PartViewport] embedding [widget.bodies]
  /// (shaded, at [_orbitBodyOpacity]) alongside this Sketch's own geometry,
  /// reusing `viewport3d/sketch_geometry_3d.dart`'s existing projection -
  /// "so the user can see where they are sketching" relative to the real
  /// part, per the brief. Sketcher restructure Phase 2: genuinely
  /// interactive as of this phase (was read-only/look-only before - see
  /// git history for that era's doc comment); P16-P18 retrofitted drawing
  /// itself onto a cursor+ghost+commit model ([_orbitCursorActive]'s own
  /// doc comment), and P20 opened that model up to every draw tool except
  /// Text (see [SketchSpeedDial.restrictToEmbeddedTools]'s own doc comment
  /// for that era) - a genuine tap (not a cursor drag) commits via
  /// [_handleEmbeddedSketchTap]/[_handleDrawCursorMoved] either way.
  /// Select mode ([selectionMode]) is also supported here, gated the same
  /// way. 3D-viewport Text tool round
  /// (`docs/text-tool-3d-viewport-scope.md` §2.1): Text is no longer
  /// excluded - `sketchGeometry3DFrom` now has a real glyph-outline case
  /// (see [SketchGeometry3D.textPolygons]'s own doc comment), the actual
  /// gap [restrictToEmbeddedTools] used to exist to paper over.
  ///
  /// Otherwise: just the flat 2D [SketchCanvas] - no 3D body backdrop.
  /// On-device feedback: a body backdrop behind the flat canvas used to be
  /// shown here too, synced to the 2D canvas's own pan/zoom, but its camera
  /// was necessarily perspective (`flutter_scene` has no orthographic
  /// camera - `OrbitCamera.cameraFor` always returns a `PerspectiveCamera`,
  /// the `isPerspective` flag is a no-op) while the 2D canvas it sat behind
  /// is an inherently flat/orthographic projection - anything off the one
  /// depth plane the sync matched necessarily showed real perspective
  /// foreshortening the canvas couldn't, an unfixable mismatch rather than
  /// a bug to chase further. Removed outright rather than patched: the
  /// Sketch's own drawn geometry already shades its enclosed area via
  /// [SketchController.closedProfileFills] (unconditional, unrelated to
  /// this backdrop), and the real Body geometry stays reachable via Orbit
  /// View above, which was never affected by this mismatch (its own camera
  /// and the geometry it's comparing against are both genuinely 3D).
  Widget _buildBaseLayer() {
    final orbitBasis = _effectiveOrbitBasis;
    if (_orbitViewActive && orbitBasis != null) {
      return PartViewport(
        key: _orbitViewportKey,
        bodies: _bodies,
        // X8 (F2): the rest of the assembly, view only (faded, not pickable).
        assemblyGeometry: _contextHidden ? const [] : _contextGeometry,
        assemblyInstances: _contextHidden ? const [] : _contextInstances,
        focusedOccurrencePath: _contextFocusedPath,
        assemblyContextOnly: true,
        // On-device feedback ("Show reference body button in the sketcher
        // should now toggle visibility of all bodies on/off"): the same
        // toggle that used to only gate the 2D canvas's own projected
        // ghost overlay now also suppresses the real 3D body meshes.
        bodiesHidden: _referenceBodyHidden,
        selectedPlane: null,
        onPlaneTap: (_) {},
        onBackgroundTap: () {},
        sketchPlaneBasis: orbitBasis,
        onSketchPlaneTap: _handleEmbeddedSketchTap,
        // P18/P20: "sketching should always be done with the cursor, not
        // with taps" - covers every draw tool reachable while this
        // landing's SketchMode.draw is active (see [SketchSpeedDial.
        // restrictToEmbeddedTools] - everything except Text). Select stays
        // on the plain-tap `_handleTap`/`onSketchEntityTap` path in
        // `PartViewport` (not reached at all while `drawCursorMode` is
        // true), unaffected. Also gated on _orbitCursorActive (P19
        // on-device feedback: the orbit-view-toggle FAB now swaps between
        // this cursor model and plain camera orbiting with immediate
        // tap-to-place - see that field's own doc comment) - false reverts
        // a tap straight to the plain-tap path, exactly the pre-P16
        // behaviour.
        // P24: also covers drag mode ([_dragModeActiveInOrbitView]) -
        // dragging needs this same plane-raycast cursor, not Selection
        // mode's mesh-hover one (see that field's own doc comment). P30:
        // also covers Trim/Extend - [_handleEmbeddedDrawOrDragCommit]
        // already falls through to [_handleEmbeddedSketchTap] (->
        // handleCanvasTap -> the controller's own mode dispatch,
        // including _handleTrimTap) for any mode that isn't drag, so
        // widening this gate is the only plumbing Trim/Extend needs to get
        // the same "aim precisely, then tap to commit" cursor model every
        // other mode already has. P38 added Dimension mode to this same
        // gate for the same reason - but on-device feedback later showed
        // this comment's own claim above ("Dimension... stay on the
        // plain-tap... path") was **wrong**: once Dimension moved onto
        // *this* cursor-commit path, real-Body vertex/edge picking
        // (`PartViewport.preferEntityPick`/`onSketchEntityTap`, P10) - which
        // only `_handleTap` ever consulted - silently stopped firing for
        // every Dimension-mode tap, since `_handleTap` itself is
        // unreachable whenever `drawCursorMode` is true (see
        // `_onPointerEnd`). Fixed at the root - `PartViewport.
        // _commitDrawCursor` now also consults `preferEntityPick`/
        // `hitTestBodies`/`onSketchEntityTap` before falling back to its
        // own plane-point commit - not by excluding Dimension mode from
        // this gate again. Convert Entities/Offset (added since, same
        // reasoning as Trim/Extend - `_handleOffsetTap`/`pickConvertEntity*`
        // dispatch the same generic way) get this fix for free too, since
        // they share the exact same `preferEntityPick` mechanism.
        drawCursorMode: _orbitCursorActive &&
            (_controller.mode == SketchMode.draw ||
                _controller.mode == SketchMode.trim ||
                _controller.mode == SketchMode.dimension ||
                _controller.mode == SketchMode.convert ||
                _controller.mode == SketchMode.offset ||
                // Sketcher-roadmap Phase 7: Pattern/Mirror dispatches its
                // own taps the same generic way Convert Entities/Offset do
                // (see [SketchController._handlePatternTap]), so it gets
                // this same orbit-view fix for free too.
                _controller.mode == SketchMode.pattern ||
                _dragModeActiveInOrbitView),
        onDrawCursorMoved: _handleDrawCursorMoved,
        onDrawCursorCommit: _handleEmbeddedDrawOrDragCommit,
        // P30: mirrors sketch_canvas.dart's own cursor colour convention
        // (green only for SketchMode.draw, red for everything else it
        // ever tints - select and, now, trim) - drawCursorMode's own gate
        // just above no longer implies "actively drawing" by itself.
        drawCursorHoverColor:
            _controller.mode == SketchMode.draw || _dragModeActiveInOrbitView ? const Color(0xFF4CAF50) : Colors.red,
        // On-device feedback ("when I grab something to perform a drag,
        // the cursor should disappear... it should feel like I'm now
        // moving the entity around"): see PartViewport.suppressDrawCursor's
        // own doc comment.
        suppressDrawCursor: _dragModeActiveInOrbitView && _controller.isEntityGrabbed,
        drawGhostPolylines: _embeddedDrawGhostPolylines,
        drawGhostColor: _embeddedDrawGhostColor,
        drawGhostGuidePolylines: _embeddedDrawGhostGuidePolylines,
        drawAlignmentGuidePolylines: _embeddedAlignmentGuidePolylines,
        drawIndicatorMarkers: _embeddedDrawIndicatorMarkers,
        profileFillOutlines: _embeddedProfileFillOutlines,
        profileBranchMarkers: _embeddedProfileBranchMarkers,
        constraintOverlayItems: _embeddedConstraintOverlayItems,
        // Dimension mode only needs the overlay hit while a dropped dimension's value editor is open (a click away from it cancels the
        // edit); before that the dimension's "?" label sits at the cursor and must not catch the click that drops it.
        preferConstraintOverlayHitOnCommit:
            (_controller.mode == SketchMode.dimension && _controller.activeGhostKey != null) || _dragModeActiveInOrbitView,
        onConstraintOverlayItemTap: _handleEmbeddedConstraintOverlayTap,
        isDraggingConstraintLabel:
            _controller.draggingLabelId != null && !_controller.labelUsesPlacement(_controller.draggingLabelId!),
        onConstraintLabelDragDelta: _controller.updateLabelDrag,
        onSketchLabelGrabStart: _handleEmbeddedLabelGrabStart,
        activeConstraintOverlayItemId: _controller.activeGhostKey,
        activeConstraintOverlayItemBuilder: _buildActiveGhostValueEditor,
        sketchGeometries: _embeddedSketchGeometries,
        // Bug fix (on-device feedback: "when editing a sketch, the entities
        // in that sketch should be visible, selectable... it shouldn't be
        // obscured or restricted by bodies"): same Feature id
        // [_embeddedSketchGeometries] itself keys the active Sketch's own
        // entry under - see [PartViewport.activeSketchFeatureId]'s own doc
        // comment for what this unlocks.
        activeSketchFeatureId: _controller.sketchId ?? 'active-sketch',
        patternMirrorGhostSegments: _embeddedPatternMirrorGhostSegments,
        patternMirrorSketchFeatureId: _controller.sketchId ?? 'active-sketch',
        sketchEntityColors: _embeddedSketchEntityColors,
        // On-device feedback ("make the origin an asterisk... it should
        // look the same independent of the zoom level"): the origin's own
        // local sketch coordinates are always (0, 0) (see
        // SketchController.adoptSketch), so its world position is just
        // orbitBasis's own origin - no need to look it up via
        // _controller.points/originPointId here.
        originWorldPoint: orbitBasis.origin,
        hiddenReferencePlanes: kAllReferencePlanes,
        // Origin O3a: the sketcher draws its own origin; the part Origin's point and axes stay hidden too.
        hiddenOriginItems: const {'origin', 'x', 'y', 'z'},
        renderMode: _orbitRenderMode,
        bodyColourHex: _orbitBodyColourHex,
        bodyOpacity: _orbitBodyOpacity,
        bgColourHex: ViewPreferences.bgColourHex,
        sketchPlaneSurfaceColourHex: _orbitCanvasColourHex,
        sketchPlaneSurfaceOpacity: _orbitCanvasOpacity,
        sketchPlaneGridVisible: _orbitGridVisible,
        sketchMidpointPicking:
            _controller.mode == SketchMode.select || _controller.mode == SketchMode.dimension,
        preferEntityPick: _preferEntityPickOnTap,
        // On-device feedback ("selecting a face brings in all the face
        // edges as lines"): only Convert Entities ever wants a Face hit -
        // see PartViewport.preferEntityPickIncludesFace's own doc comment.
        preferEntityPickIncludesFace: _controller.mode == SketchMode.convert,
        preferEntityPickIncludesEdge: _preferEntityPickIncludesEdge,
        preferEntityPickIncludesVertex: _preferEntityPickIncludesVertex,
        // The drawn geometry of the other sketches: Convert Entities stages it, and Select, draw tools and Dimension take a reference to it.
        preferEntityPickIncludesOtherSketches: !_controller.isReattaching && _controller.mode != SketchMode.offset,
        preferEntityPickOtherSketchPointsOnly: _controller.mode == SketchMode.draw,
        onSketchEntityTap: _handleEmbeddedSketchEntityTap,
        hasEntityNearSketchTap: (x, y) => _controller.hasEntityNear(x, y, SketchController.snapRadius),
        // P19 on-device feedback: same _orbitCursorActive gating as
        // drawCursorMode above - orbit sub-mode reverts selection to plain
        // camera orbiting with no live hover/cursor either. P24: excludes
        // drag mode too - see [_dragModeActiveInOrbitView]'s own doc
        // comment for why that needs drawCursorMode's plane cursor instead.
        selectionMode: _orbitCursorActive && _controller.mode == SketchMode.select && !_dragModeActiveInOrbitView,
        selectionFilter: _embeddedCursorModeFilter,
        selectedEntities: _embeddedSelectedEntities,
        onSelectionToggle: _handleEmbeddedSelectionToggle,
        // Desktop input D2: the click rule for the pick that follows (see
        // SketchController.selectClick).
        onSelectClick: (click) => _controller.selectClick = click,
        // Desktop input D4: a right click without a drag.
        onContextMenuRequested: (hit, at) => unawaited(_onOrbitContextMenu(hit, at)),
        onConstraintOverlayContextMenu: _onOrbitLabelContextMenu,
        // Desktop input D5: a middle click ends the chain being drawn, as Enter does.
        onMouseMiddleClick: () {
          if (_controller.mode == SketchMode.draw) _controller.finishChain();
        },
        onClearSelection: _controller.closeRibbon,
        // P25 (2D-sketcher feature parity): feeds straight into
        // SketchController.selectInRect - the exact same method
        // sketch_canvas.dart's own marquee already uses.
        onMarqueeSelect: _controller.selectInRect,
        onSketchGrabStart: _handleEmbeddedGrabStart,
        onSketchGrabUpdate: _handleEmbeddedGrabUpdate,
        onSketchGrabEnd: _handleEmbeddedGrabEnd,
        initialViewBasis: orbitBasis,
        // This screen's own Return to Default View sits in the same corner.
        showResetViewButton: false,
      );
    }
    return SketchCanvas(
      key: _canvasKey,
      controller: _controller,
      referenceGhostSegments: widget.referenceGhostSegments,
      referenceGhostVertices: widget.referenceGhostVertices,
      referenceGhostEdges: widget.referenceGhostEdges,
      referenceBodyHidden: _referenceBodyHidden,
      constraintLabelsVisible: _constraintLabelsVisible,
      canvasColor: _canvasColor,
      // Desktop input D4: a right click opens the entity or canvas menu.
      onContextMenuRequested: (hit, at) {
        // A right click while a dimension is being placed cancels it (back one step) instead of opening a menu.
        if (_controller.cancelDimensionStep()) return;
        unawaited(
          hit == null
              ? showSketchBackgroundContextMenu(context, _controller, at: at, onZoomToFit: _canvasKey.currentState?.zoomToFit)
              : showSketchEntityContextMenu(context, _controller, at: at),
        );
      },
    );
  }

  /// Desktop input D4: a right click in Orbit View (the 3D view). A sketch
  /// entity under it is selected by the same rule as in the 2D canvas (a
  /// click replaces unless it is already selected) and gets the entity menu;
  /// anything else gets the empty-canvas menu with the 3D view's own fit.
  /// W1b review: a right click on a dimension's label in Orbit View selects that label (a linked offset's too) and opens the entity menu, where
  /// Delete and, for a linked offset, Dissolve offset are.
  /// False (a label that is not a dimension's: a relation glyph, a reference dimension) lets the viewport fall back to the geometry under the
  /// pointer ([_onOrbitContextMenu]), as before.
  bool _onOrbitLabelContextMenu(String labelId, Offset at) {
    // Outside Select (a dimension being placed, say) the right click keeps its old meaning there: [_onOrbitContextMenu] cancels the step.
    if (_controller.mode != SketchMode.select) return false;
    if (!_controller.selectLabelForContextMenu(labelId)) return false;
    unawaited(showSketchEntityContextMenu(context, _controller, at: at));
    return true;
  }

  Future<void> _onOrbitContextMenu(HoverHit? hit, Offset at) async {
    // A right click while a dimension is being placed cancels it (back one step) instead of opening a menu.
    if (_controller.cancelDimensionStep()) return;
    final entity = hit?.entity;
    // Another sketch's geometry has no menu here, and a right click makes no reference.
    if (entity != null && _isSketchEntityKind(entity.kind) && !_isOfAnotherSketch(entity)) {
      if (!_embeddedSelectedEntities.contains(entity)) {
        final savedClick = _controller.selectClick;
        _controller.selectClick = SelectClick.replace;
        _handleEmbeddedSelectionToggle(entity);
        _controller.selectClick = savedClick;
      }
      if (_controller.selectionSet.isNotEmpty) {
        await showSketchEntityContextMenu(context, _controller, at: at);
        return;
      }
    }
    if (!mounted) return;
    await showSketchBackgroundContextMenu(
      context,
      _controller,
      at: at,
      onZoomToFit: _orbitViewportKey.currentState?.zoomToFit,
    );
  }

  static bool _isSketchEntityKind(SelectionEntityKind kind) => switch (kind) {
        SelectionEntityKind.sketchPoint ||
        SelectionEntityKind.sketchLine ||
        SelectionEntityKind.sketchCircle ||
        SelectionEntityKind.sketchArc ||
        SelectionEntityKind.sketchEllipse ||
        SelectionEntityKind.sketchEllipseArc ||
        SelectionEntityKind.sketchSpline ||
        SelectionEntityKind.sketchText ||
        SelectionEntityKind.sketchPatternMirrorInstance =>
          true,
        _ => false,
      };

  /// P10: whether a tap in the embedded 3D view should prefer picking a
  /// real Body vertex/edge over placing new geometry on the plane - starts
  /// with Dimension mode, which already supports referencing real Body
  /// geometry on the flat 2D canvas (via ghost-pick - see
  /// [SketchController.pickReferenceGhostVertex]/[pickReferenceGhostEdge]'s
  /// own doc comments). P48/P50 (Sketcher-roadmap Phase 9 v1/v2): Convert
  /// Entities is exactly the "later mode" this getter's own doc comment
  /// anticipated - the one-line addition it predicted. On-device feedback
  /// (P52): Offset mode too - "select edges from other bodies to create
  /// sketch geometry offset from the body edges".
  ///
  /// Reference-identity overhaul: Select and every draw tool are implicit-
  /// reference modes now (the DIDSA-VR design table's rule) - aiming at a
  /// body corner (and, for Select, an edge) makes the pinned reference on
  /// demand and carries on as if the user had tapped a real Point / Line
  /// there ([_handleEmbeddedSketchEntityTap]), so nothing needs Convert mode
  /// first. A draw tool only snaps to corners ([_preferEntityPickIncludesEdge]):
  /// tapping near an edge while drawing must not litter the sketch with
  /// reference lines. While re-attaching a lost reference ([SketchController.
  /// isReattaching]) every tap is a corner pick, whatever the mode.
  bool get _preferEntityPickOnTap =>
      _controller.isReattaching ||
      _controller.mode == SketchMode.dimension ||
      _controller.mode == SketchMode.convert ||
      _controller.mode == SketchMode.offset ||
      _controller.mode == SketchMode.select ||
      _controller.mode == SketchMode.draw;

  /// Whether the 3D pick may land on a Body edge: everything but draw tools (corners only); while re-attaching, only for a circle's centre (a circular edge).
  bool get _preferEntityPickIncludesEdge =>
      _controller.isReattaching ? _controller.reattachWantsEdge : _controller.mode != SketchMode.draw;

  /// Whether the 3D pick may land on a Body vertex: always, except while re-attaching a circle's centre (that pick is an edge; a vertex next to it must not steal it).
  bool get _preferEntityPickIncludesVertex => !(_controller.isReattaching && _controller.reattachWantsEdge);

  /// P10: [PartViewport.onSketchEntityTap]'s handler - materializes a real
  /// Body vertex/edge as either a dimensionable Point/Line ([SketchMode.
  /// dimension], via the exact same [SketchController] methods the flat 2D
  /// canvas's own ghost-pick already uses) or a real, non-construction
  /// Point/Line ([SketchMode.convert], P48) - once materialized, a picked
  /// Body entity is indistinguishable from any other Point/Line, so every
  /// existing ghost-building/confirm/undo (dimension) or delete/edit
  /// (convert) path already works against it unmodified - see those
  /// methods' own doc comments for the full picture.
  ///
  /// On-device feedback (P52): [SketchMode.offset]'s own Body-edge pick -
  /// converts the edge (same mechanism as Convert Entities) then
  /// immediately offers the result up for offsetting via
  /// [SketchController.offsetPreviewTargets], rather than requiring two
  /// separate tool sessions. A Face hit only ever means anything in
  /// Convert Entities ("selecting a face brings in all the face edges as
  /// lines") - converts every one of the face's own boundary edges in one
  /// tap, reusing [_toggleFilletFaceEdges]'s own `faceEdgeIds` resolution
  /// pattern from `part_screen.dart`.
  void _handleEmbeddedSketchEntityTap(SelectionEntityRef entity) {
    final convert = _controller.mode == SketchMode.convert;
    final offset = _controller.mode == SketchMode.offset;
    // Reference-identity overhaul: re-attaching a lost reference - the pick IS the replacement corner (a tap on anything else does nothing).
    if (_controller.isReattaching) {
      final wanted = _controller.reattachWantsEdge ? SelectionEntityKind.edge : SelectionEntityKind.vertex;
      if (entity.kind == wanted) {
        unawaited(_controller.reattachTo(entity.bodyId, entity.id));
      }
      return;
    }
    // Another sketch's Point or curve, outside Convert: a pinned reference to it, then on as with one of this sketch's.
    if (!convert && !offset && _isOfAnotherSketch(entity)) {
      unawaited(_tapOnOtherSketchEntity(entity));
      return;
    }
    // Implicit referencing (the DIDSA-VR design table's rule): Select and draw tools aimed at a body corner / edge make the pinned reference on demand.
    if (_controller.mode == SketchMode.select || _controller.mode == SketchMode.draw) {
      unawaited(_tapOnBodyEntity(entity));
      return;
    }
    switch (entity.kind) {
      // Bug report 2026-11-18 part C3: another sketch's drawn entity (a Point, Line, Circle, Arc, Ellipse, elliptical Arc, Spline or Text) stages
      // that entity for Convert Entities. A sketch later in the tree is refused with a message.
      case SelectionEntityKind.sketchPoint ||
            SelectionEntityKind.sketchLine ||
            SelectionEntityKind.sketchCircle ||
            SelectionEntityKind.sketchArc ||
            SelectionEntityKind.sketchEllipse ||
            SelectionEntityKind.sketchEllipseArc ||
            SelectionEntityKind.sketchSpline ||
            SelectionEntityKind.sketchText:
        if (convert) _controller.stageConvertSketchEntity(entity.sketchFeatureId, entity.sketchEntityId);
      case SelectionEntityKind.vertex:
        if (convert) {
          _controller.stageConvertVertex(entity.bodyId, entity.id);
          return;
        }
        unawaited(_controller.pickReferenceGhostVertex(entity.bodyId, entity.id));
      case SelectionEntityKind.edge:
        if (offset) {
          unawaited(_controller.pickBodyEdgeForOffset(entity.bodyId, entity.id));
          return;
        }
        if (convert) {
          _controller.stageConvertEdge(entity.bodyId, entity.id);
          return;
        }
        unawaited(_controller.pickReferenceGhostEdge(entity.bodyId, entity.id));
      case SelectionEntityKind.face:
        if (convert) _convertFaceEdges(entity);
      default:
        break;
    }
  }

  /// Implicit referencing for [SketchMode.select] / [SketchMode.draw] in Orbit View (see [_preferEntityPickOnTap]): a body corner becomes (or reuses) the
  /// pinned reference Point ([SketchController.ensureReferencePoint]) and the tool carries on as if the user had tapped that real Point - draw tools snap to
  /// it, select picks it; a body edge (select only) becomes the pinned reference line (arc / circle) and is selected. Idempotent, no undo entry, no Convert
  /// mode, no Fix / Make Construction step.
  Future<void> _tapOnBodyEntity(SelectionEntityRef entity) async {
    switch (entity.kind) {
      case SelectionEntityKind.vertex:
        final pointId = await _controller.ensureReferencePoint(entity.bodyId, entity.id);
        final point = pointId == null ? null : _controller.points[pointId];
        if (point == null) return;
        if (_controller.mode == SketchMode.select) {
          _controller.selectEntity(SketchSelection(kind: SelectionKind.point, id: pointId!));
        } else {
          await _controller.handleCanvasTap(point.x, point.y, SketchController.snapRadius);
        }
      case SelectionEntityKind.edge:
        if (_controller.mode != SketchMode.select) return;
        final selection = await _controller.ensureReferenceEdge(entity.bodyId, entity.id);
        if (selection != null) _controller.selectEntity(selection);
      default:
        break;
    }
  }

  /// Whether [entity] is drawn geometry of a sketch that is not the one being edited (2D or 3D): its ids are not this sketch's.
  bool _isOfAnotherSketch(SelectionEntityRef entity) =>
      entity.kind != SelectionEntityKind.sketchPatternMirrorInstance &&
      _isSketchEntityKind(entity.kind) &&
      entity.sketchFeatureId.isNotEmpty &&
      entity.sketchFeatureId != (_controller.sketchId ?? 'active-sketch');

  /// [_tapOnBodyEntity] for another sketch's geometry: [SketchController.ensureReferenceSketchEntity] takes it into this sketch, and what that
  /// made is what the tool gets (Select selects it, a draw tool draws from its Point, Dimension measures to it).
  Future<void> _tapOnOtherSketchEntity(SelectionEntityRef entity) async {
    final selection = await _controller.ensureReferenceSketchEntity(entity.sketchFeatureId, entity.sketchEntityId);
    if (selection == null || !mounted) return;
    switch (_controller.mode) {
      case SketchMode.select:
        _controller.selectEntity(selection);
      case SketchMode.draw:
        final point = selection.kind == SelectionKind.point ? _controller.points[selection.id] : null;
        if (point != null) await _controller.handleCanvasTap(point.x, point.y, SketchController.snapRadius);
      case SketchMode.dimension:
        _controller.pickDimensionReference(selection);
      default:
        break;
    }
  }

  /// On-device feedback ("selecting a face brings in all the face edges as
  /// lines"): resolves [faceEntity]'s own boundary edge loop from the
  /// already-fetched mesh data (same `BodyMeshDto.mesh.faceEdgeIds`
  /// `part_screen.dart`'s `_toggleFilletFaceEdges` already resolves against
  /// - a stale hit against mesh data that's since changed, or a face
  /// bordering no edges at all, is a silent no-op, same as that method),
  /// then stages every edge (see [SketchController.stageConvertFaceEdges])
  /// rather than converting them immediately - the ribbon Tick
  /// ([SketchController.confirmConvertSelection]) still converts the whole
  /// loop sequentially, preserving the original shared-vertex-reuse
  /// ordering this doc comment used to describe happening here directly.
  void _convertFaceEdges(SelectionEntityRef faceEntity) {
    BodyMeshDto? body;
    for (final candidate in _bodies) {
      if (candidate.bodyId == faceEntity.bodyId) {
        body = candidate;
        break;
      }
    }
    final faceEdgeIds = body?.mesh.faceEdgeIds;
    if (faceEdgeIds == null || faceEntity.id < 0 || faceEntity.id >= faceEdgeIds.length) return;
    _controller.stageConvertFaceEdges(faceEntity.bodyId, faceEdgeIds[faceEntity.id]);
  }

  /// P12/P33: every real Sketch-entity kind is selectable in this cursor
  /// mode (Point/Line/Circle/Arc/Ellipse/Spline). Body vertex/edge/face
  /// picking used to be permanently off here - this getter's own doc
  /// comment used to claim that was fine because "P10's own
  /// `preferEntityPick` already owns [it] for Dimension mode specifically"
  /// - true for the *tap* path (`_handleTap`/`_commitDrawCursor` build
  /// their own bespoke [SelectionFilterState] locally, keyed off
  /// [_preferEntityPickOnTap]/[preferEntityPickIncludesFace], never off
  /// this field), but this field alone drives [PartViewport]'s *hover*
  /// highlight (`_recomputeHover`'s own `filter: widget.selectionFilter`) -
  /// so a permanently-off body vertex/edge/face here meant Dimension/
  /// Convert Entities/Offset could always be *tapped* against real Body
  /// geometry, but never showed any hover feedback first (on-device
  /// feedback: "when in selecting edges, vertices, faces to convert or
  /// offset, there should be dynamic highlight so the user knows what
  /// will need selected"). Now mirrors the tap path's own logic exactly,
  /// so whatever's tappable is also the thing that lights up first.
  SelectionFilterState get _embeddedCursorModeFilter {
    // Choosing the curves of a Text looks past everything else, as it does in 2D.
    final choosesCurves = _controller.isPickingTextPath;
    final targetsBodyGeometry = _preferEntityPickOnTap && !choosesCurves;
    return SelectionFilterState(
      vertex: targetsBodyGeometry && _preferEntityPickIncludesVertex,
      edge: targetsBodyGeometry && _preferEntityPickIncludesEdge,
      face: _controller.mode == SketchMode.convert,
      body: false,
      sketchPoint: !choosesCurves,
      sketchLine: true,
      sketchCircle: true,
      sketchArc: true,
      sketchEllipse: true,
      sketchEllipseArc: true,
      sketchSpline: true,
      sketchText: !choosesCurves,
      plane: false,
      // On-device feedback ("the patterned circle under the cursor is not
      // highlighted and will not select"): Select-mode only, mirroring
      // [SketchController._patternMirrorEntityAt]'s own mode gate exactly -
      // a synthetic copy is never a valid pick target for Dimension/
      // Convert/Offset/Pattern's own picking phase, unlike every other
      // `sketchXxx` flag above (which stay on across every mode, since
      // real geometry genuinely is a valid target for those).
      sketchPatternMirrorInstance: _controller.mode == SketchMode.select && !choosesCurves,
    );
  }

  /// P13: [PartViewport.onSelectionToggle]'s handler - converts the
  /// resolved [SelectionEntityRef] (3D ray-hit vocabulary) into the matching
  /// [SketchSelection] (2D/[SketchController] vocabulary) and applies it via
  /// [SketchController.selectEntity] - the exact same add-to-selection-vs-
  /// replace rule [selectConstraint] already uses, so every existing ribbon
  /// action (Delete, constraints, Length, ...) already works against a
  /// 3D-selected entity unmodified.
  void _handleEmbeddedSelectionToggle(SelectionEntityRef entity) {
    // On-device feedback ("the patterned circle under the cursor is not
    // highlighted and will not select"): unlike every other case below,
    // `sketchPatternMirrorInstance`'s own target `SelectionKind` isn't a
    // pure per-kind mapping - `entity.sketchEntityId` is a Pattern/Mirror
    // instance's own id, and only checking which of
    // [SketchController.patternInstances]/[mirrorInstances] actually
    // contains it says which of [SelectionKind.patternInstance]/
    // [.mirrorInstance] this is (mirrors `SketchController._patternMirrorEntityAt`'s
    // own resolution, just working from an id instead of a hit-test).
    if (entity.kind == SelectionEntityKind.sketchPatternMirrorInstance) {
      final isMirror = _controller.mirrorInstances.containsKey(entity.sketchEntityId);
      if (!isMirror && !_controller.patternInstances.containsKey(entity.sketchEntityId)) return;
      _controller.selectEntity(SketchSelection(
        kind: isMirror ? SelectionKind.mirrorInstance : SelectionKind.patternInstance,
        id: entity.sketchEntityId,
      ));
      return;
    }
    // Another sketch's geometry is never selected by its own id: this sketch has no such thing (the server answered 404 to a constraint on it).
    if (_isOfAnotherSketch(entity)) {
      _handleEmbeddedSketchEntityTap(entity);
      return;
    }
    // Reference-identity overhaul: Select aimed at a body corner / edge (enabled by [_embeddedCursorModeFilter]) makes the pinned reference and picks it.
    if (entity.kind == SelectionEntityKind.vertex || entity.kind == SelectionEntityKind.edge) {
      _handleEmbeddedSketchEntityTap(entity);
      return;
    }
    final kind = switch (entity.kind) {
      SelectionEntityKind.sketchPoint => SelectionKind.point,
      SelectionEntityKind.sketchLine => SelectionKind.line,
      SelectionEntityKind.sketchCircle => SelectionKind.circle,
      SelectionEntityKind.sketchArc => SelectionKind.arc,
      SelectionEntityKind.sketchEllipse => SelectionKind.ellipse,
      SelectionEntityKind.sketchEllipseArc => SelectionKind.ellipseArc,
      SelectionEntityKind.sketchSpline => SelectionKind.spline,
      // 3D-viewport Text tool round: closes the gap that left Text only
      // selectable via box-select/"select all" in the embedded 3D
      // sketcher - see SelectionEntityKind.sketchText's own doc comment.
      SelectionEntityKind.sketchText => SelectionKind.text,
      _ => null,
    };
    if (kind == null) return;
    // A line-midpoint hit ('mid:<lineId>') names no stored Point yet: materialize it, then select it.
    if (entity.kind == SelectionEntityKind.sketchPoint && entity.sketchEntityId.startsWith(kSketchMidpointIdPrefix)) {
      unawaited(_controller.selectLineMidpoint(entity.sketchEntityId.substring(kSketchMidpointIdPrefix.length)));
      return;
    }
    _controller.selectEntity(SketchSelection(kind: kind, id: entity.sketchEntityId));
  }

  /// P13: the reverse of [_handleEmbeddedSelectionToggle] - lets the
  /// embedded 3D view's own persistent-selection highlight reflect
  /// [SketchController.selectionSet], the same way `sketchGeometries` above
  /// is already rebuilt from controller state on every build.
  Set<SelectionEntityRef> get _embeddedSelectedEntities {
    final featureId = _controller.sketchId ?? 'active-sketch';
    final refs = <SelectionEntityRef>{};
    for (final selection in _controller.selectionSet) {
      // On-device feedback: a selected Constraint used to contribute nothing
      // here (see _embeddedSelectionEntityKind's null case below) - expand
      // it into the Point/Line ids it actually references instead, plus any
      // Circle/Arc whose center/radius Point is among them, so the embedded
      // 3D view highlights the same geometry the 2D canvas now does (see
      // sketch_canvas.dart's own constraint-highlight fix).
      if (selection.kind == SelectionKind.constraint) {
        final referenced = _controller.entitiesReferencedByConstraint(selection.id);
        for (final pointId in referenced.pointIds) {
          refs.add(SelectionEntityRef(
            kind: SelectionEntityKind.sketchPoint,
            sketchFeatureId: featureId,
            sketchEntityId: pointId,
          ));
        }
        for (final lineId in referenced.lineIds) {
          refs.add(SelectionEntityRef(
            kind: SelectionEntityKind.sketchLine,
            sketchFeatureId: featureId,
            sketchEntityId: lineId,
          ));
        }
        for (final circle in _controller.circles.values) {
          if (referenced.pointIds.contains(circle.centerPointId) ||
              referenced.pointIds.contains(circle.radiusPointId)) {
            refs.add(SelectionEntityRef(
              kind: SelectionEntityKind.sketchCircle,
              sketchFeatureId: featureId,
              sketchEntityId: circle.id,
            ));
          }
        }
        for (final arc in _controller.arcs.values) {
          if (referenced.pointIds.contains(arc.centerPointId) ||
              referenced.pointIds.contains(arc.startPointId) ||
              referenced.pointIds.contains(arc.endPointId)) {
            refs.add(SelectionEntityRef(
              kind: SelectionEntityKind.sketchArc,
              sketchFeatureId: featureId,
              sketchEntityId: arc.id,
            ));
          }
        }
        continue;
      }
      if (_embeddedSelectionEntityKind(selection.kind) case final kind?) {
        refs.add(SelectionEntityRef(
          kind: kind,
          sketchFeatureId: featureId,
          sketchEntityId: selection.id,
        ));
      }
    }
    // Convert Entities' own staged-but-not-yet-converted picks - reuses
    // PartViewport's ordinary [SelectionEntityRef]-keyed highlight (the
    // exact same mechanism fillet/chamfer's own multi-edge face picking
    // already relies on) so a staged vertex/edge lights up here with zero
    // extra rendering machinery, the same purple every other "picked"
    // highlight in this app already uses.
    if (_controller.mode == SketchMode.convert) {
      for (final (bodyId, vertexIndex) in _controller.pendingConvertVertices) {
        refs.add(SelectionEntityRef(kind: SelectionEntityKind.vertex, bodyId: bodyId, id: vertexIndex));
      }
      for (final (bodyId, edgeIndex) in _controller.pendingConvertEdges) {
        refs.add(SelectionEntityRef(kind: SelectionEntityKind.edge, bodyId: bodyId, id: edgeIndex));
      }
    }
    return refs;
  }

  /// P33: [SelectionKind] -> [SelectionEntityKind] for every real Sketch
  /// entity kind the 3D cursor mode can select (see
  /// [_embeddedCursorModeFilter]/[_handleEmbeddedSelectionToggle]'s own
  /// inverse of this mapping) - null for [SelectionKind.constraint], which
  /// has no [SelectionEntityKind] counterpart (a Constraint has no 3D
  /// hit-test of its own yet - see [_embeddedSelectedEntities]'s own
  /// expand-to-referenced-Points/Lines workaround for that). 3D-viewport
  /// Text tool round: `.text` used to fall into this same null case ("Text
  /// isn't drawable in Orbit View at all") - now maps to
  /// [SelectionEntityKind.sketchText] like every other real entity kind
  /// above, once Text actually was drawable/hit-testable there.
  SelectionEntityKind? _embeddedSelectionEntityKind(SelectionKind kind) => switch (kind) {
        SelectionKind.point => SelectionEntityKind.sketchPoint,
        SelectionKind.line => SelectionEntityKind.sketchLine,
        SelectionKind.circle => SelectionEntityKind.sketchCircle,
        SelectionKind.arc => SelectionEntityKind.sketchArc,
        SelectionKind.ellipse => SelectionEntityKind.sketchEllipse,
        // Pattern/Mirror roadmap follow-up: now has a real 3D hit-test of
        // its own (`selection_hit_test.dart`'s `hitTestSketchEllipseArcs`/
        // `SelectionFilterState.sketchEllipseArc`), closing the gap this
        // case's own doc comment used to describe - mirrors how Text itself
        // wasn't pickable from Orbit View until a later, dedicated round.
        SelectionKind.ellipseArc => SelectionEntityKind.sketchEllipseArc,
        SelectionKind.spline => SelectionEntityKind.sketchSpline,
        SelectionKind.text => SelectionEntityKind.sketchText,
        SelectionKind.constraint => null,
        // On-device feedback ("the patterned circle under the cursor is not
        // highlighted and will not select"): now has a real 3D hit-test/
        // highlight of its own (see [_embeddedPatternMirrorGhostSegments]/
        // [_handleEmbeddedSelectionToggle]'s own inverse of this exact
        // mapping) - both Pattern and Mirror resolve to the one shared
        // [SelectionEntityKind.sketchPatternMirrorInstance], since that
        // side only ever needs the instance's own id back (the kind is
        // re-derived from which map contains it, not carried on the ref).
        SelectionKind.patternInstance || SelectionKind.mirrorInstance =>
          SelectionEntityKind.sketchPatternMirrorInstance,
      };

  /// Sketcher restructure Phase 2: [PartViewport.onSketchPlaneTap]'s
  /// handler - converts the resolved world-space hit point back to this
  /// Sketch's own local (x, y) via the same [worldPointToSketch] every
  /// other 3D-sketch-geometry consumer already uses, then feeds it straight
  /// into [SketchController.handleCanvasTap] - the exact same entry point
  /// every 2D-canvas tap already funnels through (`sketch_canvas.dart`'s
  /// own `_dispatchTap`), so every tool's own tap-handling logic (chain
  /// state, construction-method dispatch, ...) is reused completely
  /// unchanged. Not awaited here (matches `_dispatchTap`'s own
  /// fire-and-forget convention) - [SketchController] is a [ChangeNotifier]
  /// and drives its own UI updates once the call resolves.
  void _handleEmbeddedSketchTap(vm.Vector3 worldPoint, double? localPixelsPerUnit) {
    final basis = _effectiveOrbitBasis;
    if (basis == null) return;
    final (x, y) = worldPointToSketch(basis, worldPoint);
    if (localPixelsPerUnit != null) _controller.reportPixelsPerUnit(localPixelsPerUnit);
    // Bug fix (on-device feedback: "the hit radius for selecting an entity
    // should match the hit radius for dynamic highlight - it occurred when
    // selecting entities after starting the dimension tool"): this used to
    // call [SketchController.handleCanvasTap] with no radius at all, which
    // silently falls back to that method's own tiny, un-zoom-scaled
    // [SketchController.snapRadius] - completely different from (and
    // usually much smaller than) the properly screen-scaled radius the
    // mesh-hover-driven "dynamic highlight" the user sees while aiming
    // actually uses, so a tap could visibly miss whatever was just
    // highlighted. [localPixelsPerUnit] (resolved by [PartViewport] itself,
    // the one place with the camera/viewport context needed - see
    // [PartViewport.onDrawCursorCommit]'s own doc comment) converts through
    // the exact same [SketchController.hitRadiusForPixelsPerUnit] the flat
    // 2D canvas's own tap dispatch already uses.
    final hitRadius = localPixelsPerUnit == null ? null : _controller.hitRadiusForPixelsPerUnit(localPixelsPerUnit);
    unawaited(_controller.handleCanvasTap(x, y, hitRadius));
  }

  /// P24 (2D-sketcher feature parity): true while Select mode's drag-mode
  /// toggle is on. [_handleDrawCursorMoved]/[_handleEmbeddedDrawOrDragCommit]
  /// branch on this to repurpose the plane-raycast cursor P16-P18 built for
  /// drawing as the 3D-embedded counterpart of `sketch_canvas.dart`'s own
  /// tap-to-grab/tap-to-drop drag gesture, instead of placing new geometry -
  /// dragging fundamentally needs "where on the sketch plane is the
  /// cursor", exactly what that mechanism already resolves, so this reuses
  /// it rather than building a second parallel cursor system. Also flips
  /// [_buildBaseLayer]'s own `selectionMode`/`drawCursorMode` gating so the
  /// two never both apply at once - drag mode needs the plane cursor, not
  /// Selection mode's mesh-hover one.
  ///
  /// Not with a mouse: a mouse drags an entity by pressing on it and moving ([_handleEmbeddedGrabStart]), so the
  /// toggle's click-move-click is not used and the viewport stays in selection mode.
  bool get _dragModeActiveInOrbitView =>
      _controller.mode == SketchMode.select &&
      _controller.dragModeEnabled &&
      (!_controller.isPickingTextPath || _controller.isEntityGrabbed) &&
      !LayoutModeScope.mouseActiveOf(context);

  /// A mouse press-and-drag on a sketch entity in Orbit View ([PartViewport.onSketchGrabStart]): picks up the Point,
  /// Line or Text resize handle under the press. A dimension label under the press is handled by [_handleEmbeddedLabelGrabStart] first.
  bool _handleEmbeddedGrabStart(vm.Vector3 worldPoint, double? localPixelsPerUnit) {
    if (_controller.mode != SketchMode.select || _controller.isEntityGrabbed || _controller.busy) return false;
    return _grabEmbeddedEntityAt(worldPoint, localPixelsPerUnit);
  }

  void _handleEmbeddedGrabUpdate(vm.Vector3 worldPoint) {
    final basis = _effectiveOrbitBasis;
    if (basis == null || !_controller.isEntityGrabbed) return;
    final (x, y) = worldPointToSketch(basis, worldPoint);
    unawaited(_controller.updateGrabbedPosition(x, y));
  }

  void _handleEmbeddedGrabEnd() {
    if (_controller.isEntityGrabbed) unawaited(_controller.dropGrabbedEntity());
  }

  /// P18: [PartViewport.onDrawCursorMoved]'s handler - the "always sketching
  /// should be done with the cursor" retrofit's move-side counterpart to
  /// [_handleEmbeddedSketchTap]'s commit-side one. Converts the resolved
  /// world-space hit point back to sketch-local (x, y) the same way, but
  /// feeds [SketchController.moveCursorToSketchPoint] (no tap dispatch)
  /// instead of [SketchController.handleCanvasTap] - this fires on every
  /// cursor move, not just on a genuine tap, so [_controller.activeDrawGhost]
  /// (read by [_embeddedDrawGhostPolylines] below) stays live while aiming.
  ///
  /// P24: while [_dragModeActiveInOrbitView], feeds
  /// [SketchController.updateGrabbedPosition] instead - a no-op unless
  /// something is actually grabbed (mirrors that method's own doc comment).
  void _handleDrawCursorMoved(vm.Vector3 worldPoint, double? localPixelsPerUnit) {
    final basis = _effectiveOrbitBasis;
    if (basis == null) return;
    final (x, y) = worldPointToSketch(basis, worldPoint);
    if (_dragModeActiveInOrbitView) {
      if (_controller.isEntityGrabbed) {
        unawaited(_controller.updateGrabbedPosition(x, y));
      }
      return;
    }
    _controller.moveCursorToSketchPoint(x, y, pixelsPerUnit: localPixelsPerUnit);
  }

  /// P24: [PartViewport.onDrawCursorCommit]'s handler while
  /// [_dragModeActiveInOrbitView] - mirrors `sketch_canvas.dart`'s own
  /// `_handleDragModeTap` exactly (drop if already grabbed, otherwise try to
  /// grab whatever [SketchController.dragGrabTargetAt] resolves to at the
  /// tap), falling through to the ordinary [_handleEmbeddedSketchTap] commit
  /// (place-geometry/select-toggle) whenever drag mode isn't active - the
  /// same "drag-mode branch checked first, ordinary tap handling otherwise"
  /// priority `_handleDragModeTap`'s own doc comment describes.
  void _handleEmbeddedDrawOrDragCommit(vm.Vector3 worldPoint, double? localPixelsPerUnit) {
    if (!_dragModeActiveInOrbitView) {
      _handleEmbeddedSketchTap(worldPoint, localPixelsPerUnit);
      return;
    }
    final basis = _effectiveOrbitBasis;
    if (basis == null) return;
    if (_controller.isEntityGrabbed) {
      unawaited(_controller.dropGrabbedEntity());
      return;
    }
    _grabEmbeddedEntityAt(worldPoint, localPixelsPerUnit);
  }

  /// A mouse press-and-drag on a dimension label in Orbit View ([PartViewport.onSketchLabelGrabStart]).
  bool _handleEmbeddedLabelGrabStart(String constraintId, vm.Vector3 pressPoint, vm.Vector3? labelPoint) {
    if (_controller.mode != SketchMode.select || _controller.isEntityGrabbed || _controller.busy) return false;
    if (!_controller.constraints.containsKey(constraintId)) return false;
    final basis = _effectiveOrbitBasis;
    if (basis == null) return false;
    return _beginEmbeddedLabelDrag(constraintId, pressPoint, labelPoint);
  }

  /// Grabs [constraintId]'s label with the pointer at [pointerPoint] on the sketch plane; [labelPoint] is where the label is drawn,
  /// so the label keeps its place under the pointer instead of jumping to it. Without both, the offset is zero.
  bool _beginEmbeddedLabelDrag(String constraintId, vm.Vector3? pointerPoint, vm.Vector3? labelPoint) {
    final basis = _effectiveOrbitBasis;
    (double, double)? grabOffset;
    if (basis != null && pointerPoint != null && labelPoint != null) {
      grabOffset = embeddedLabelGrabOffset(basis, pointerPoint, labelPoint);
    }
    return _controller.beginLabelDrag(constraintId, grabOffset: grabOffset);
  }

  /// Picks up whatever draggable sketch entity is at [worldPoint] - the grab half of the drag-mode tap and of a mouse
  /// press-drag. True when something was picked up.
  bool _grabEmbeddedEntityAt(vm.Vector3 worldPoint, double? localPixelsPerUnit) {
    final basis = _effectiveOrbitBasis;
    if (basis == null) return false;
    final (x, y) = worldPointToSketch(basis, worldPoint);
    // Bug fix (on-device feedback: "the hit radius for selecting an entity
    // should match the hit radius for dynamic highlight") - same fix as
    // [_handleEmbeddedSketchTap]'s own doc comment, for grabbing an entity
    // to drag it rather than tapping to select it.
    final grabRadius =
        localPixelsPerUnit == null ? SketchController.snapRadius : _controller.hitRadiusForPixelsPerUnit(localPixelsPerUnit);
    // Checked before the general [dragGrabTargetAt] resolution below -
    // mirrors sketch_canvas.dart's own drag-mode tap dispatch (see
    // [SketchController.textResizeHandleGrabTargetAt]'s own doc comment
    // for why this needs to run first, not as a case inside the switch
    // below).
    final resizeTextId = _controller.textResizeHandleGrabTargetAt(x, y, grabRadius);
    if (resizeTextId != null) return _controller.beginTextResizeDrag(resizeTextId, x, y);
    final target = _controller.dragGrabTargetAt(x, y, grabRadius);
    if (target == null) return false;
    switch (target.kind) {
      case SelectionKind.point:
        return _controller.beginPointDrag(target.id, originX: x, originY: y);
      case SelectionKind.line:
        return _controller.beginLineDrag(target.id, originX: x, originY: y);
      default:
        return false;
    }
  }

  /// P41 (on-device feedback: "I can't grab them or pick a ghost
  /// dimension"): [PartViewport.onConstraintOverlayItemTap]'s handler -
  /// mirrors `sketch_canvas.dart`'s own `_dispatchTap` (Dimension-mode
  /// ghost-tap branch) and `_handleDragModeTap` (constraint-label-drag
  /// branch) exactly, just re-derived from a resolved hit id instead of
  /// re-walking the geometry itself (already done once, in
  /// [PartViewport]'s own `_commitDrawCursor`, via [constraintOverlayItemAt]).
  ///
  /// [hitId] is deliberately untyped (could be a ghost's own key or a real
  /// Constraint's own id, or neither) - this checks *actual current
  /// membership* in [SketchController.ghosts]/`.constraints` before acting
  /// on it, rather than trusting the caller's context alone, so a tap that
  /// happens to land near an unrelated confirmed dimension while in
  /// Dimension mode (no ghost there) is correctly treated as a miss, not a
  /// wrong-mode action - see [PartViewport.preferConstraintOverlayHitOnCommit]'s
  /// own doc comment for why *whether this fires at all* is still mode-
  /// gated one level up from this.
  bool _handleEmbeddedConstraintOverlayTap(String? hitId, vm.Vector3? labelPoint, vm.Vector3? cursorPoint) {
    if (_controller.mode == SketchMode.dimension) {
      if (_controller.activeGhostKey != null) {
        // Mirrors _dispatchTap exactly: any tap while an edit is open
        // either confirms staying on the same ghost (no-op, handled by the
        // caller's own value-entry bar) or cancels it - never falls
        // through to placing/picking anything else, matching "tap away to
        // cancel" being unconditional here.
        if (hitId != _controller.activeGhostKey) _controller.cancelGhostEdit();
        return true;
      }
      // No editor open: the previewed dimension is dropped by an ordinary commit (SketchController.handleCanvasTap), which also lets a
      // click on another entity change the pick.
      return false;
    }
    if (_dragModeActiveInOrbitView) {
      // P43 bug fix (on-device feedback: "drag glyphs/dimensions doesn't
      // work" - a label could be grabbed, but never actually dropped):
      // mirrors `_handleDragModeTap`'s own top-priority check exactly -
      // *something already grabbed* always means "drop it", checked before
      // ever looking at what's under the cursor. Without this, dropping a
      // label by tapping back down near wherever it was just dragged to
      // (the overwhelmingly common case - that's the whole point of a
      // drag) hit this same label again and silently re-grabbed it via
      // [SketchController.beginLabelDrag] instead (that method's own guard
      // only checks a grabbed Point/Line, never an already-grabbed label),
      // so the label could start moving but never stop. Returning false
      // here (not consumed) correctly falls through to
      // [_handleEmbeddedDrawOrDragCommit]'s own existing drag-mode branch,
      // which already drops whatever is grabbed unconditionally.
      if (_controller.isEntityGrabbed) return false;
      if (hitId != null && _controller.constraints.containsKey(hitId)) {
        // Not `_controller.cursorX/Y`: in Orbit View drag mode the controller's cursor is never moved (see
        // [_handleDrawCursorMoved]), so it holds a stale point from some earlier tool or canvas.
        return _beginEmbeddedLabelDrag(hitId, cursorPoint, labelPoint);
      }
      return false;
    }
    // P44e bug fix (on-device feedback: "I can't select a dimension,
    // clicking the dimension does nothing" / "I can't select a constraint
    // by clicking its glyph"): a plain Select-mode tap (not drag mode, not
    // Dimension mode - both already handled above) never checked for a
    // constraint hit at all, so a real, confirmed dimension/glyph could
    // never be selected in Orbit View - only Points/Lines/Circles/etc via
    // the ordinary mesh hit-test. Mirrors `sketch_canvas.dart`'s own
    // `_dispatchTap`, which always checks `_constraintIdAt` first while
    // `mode == SketchMode.select`, ahead of its own ordinary entity pick.
    // W1: a linked offset's dimension label carries its group's id; it selects (and so edits, in the ribbon) like any other dimension.
    if (_controller.mode == SketchMode.select &&
        hitId != null &&
        (_controller.constraints.containsKey(hitId) || _controller.isOffsetGroupId(hitId))) {
      _controller.selectConstraint(hitId);
      return true;
    }
    return false;
  }

  /// P44b: [PartViewport.activeConstraintOverlayItemBuilder] - the embedded
  /// view's own [GhostValueEditor] (the same widget `sketch_canvas.dart`'s
  /// flat 2D view already renders), anchored wherever [PartViewport] itself
  /// resolved the active ghost's current on-screen label position to. Only
  /// ever invoked while [PartViewport.activeConstraintOverlayItemId] is
  /// non-null (see that field's own doc comment), but still defensively
  /// re-checks [SketchController.activeGhostKey]/[SketchController.ghosts]
  /// membership itself - the two widgets rebuild from independent
  /// `AnimatedBuilder`s, so a ghost cancelled/confirmed one frame earlier
  /// could otherwise still be looked up here on a stale frame.
  Widget _buildActiveGhostValueEditor(Offset anchor) {
    final key = _controller.activeGhostKey;
    if (key == null) return const SizedBox.shrink();
    DimensionGhost? ghost;
    for (final candidate in _controller.ghosts) {
      if (candidate.key == key) {
        ghost = candidate;
        break;
      }
    }
    if (ghost == null) return const SizedBox.shrink();
    return GhostValueEditor(key: ValueKey(key), controller: _controller, ghost: ghost, anchor: anchor);
  }

  /// P18: [PartViewport.drawGhostPolylines]' data source - tessellates
  /// [SketchController.activeDrawGhost] (already live from
  /// [_handleDrawCursorMoved] above) via [ghostPolylines] into sketch-local
  /// polylines, then maps each point into world space via
  /// [sketchPointToWorld], mirroring exactly how [_buildBaseLayer]'s own
  /// `sketchGeometries` map already embeds this Sketch's *committed*
  /// geometry onto the same [_effectiveOrbitBasis]. Empty (not just null)
  /// when there's no active ghost, matching [PartViewport.drawGhostPolylines]'s
  /// own default.
  List<List<vm.Vector3>> get _embeddedDrawGhostPolylines {
    final basis = _effectiveOrbitBasis;
    if (basis == null) return const [];
    final ghost = _controller.activeDrawGhost;
    final modeGhosts = ghost != null
        ? [ghost]
        : [
            // On-device feedback ("in the offset tool, a ghost preview should
            // be shown so the user knows which is positive and negative"):
            // [SketchController.activeDrawGhost] is always null in
            // [SketchMode.offset] (only Draw mode ever sets it) - reusing
            // this same prop for [SketchController.offsetPreviewGhosts]
            // instead of adding a parallel one costs nothing (the two are
            // mutually exclusive by mode) and gets the offset preview the
            // exact same rendering this draw-tool ghost already has.
            ..._controller.offsetPreviewGhosts,
          ];
    // Sketcher-roadmap Phase 7 (2D Pattern/Mirror): unlike [activeDrawGhost]/
    // [offsetPreviewGhosts] (mode-exclusive, at most one in-progress tool's
    // own ghosts at a time), [patternMirrorGhosts] always renders - it
    // covers every already-committed Pattern/Mirror instance's own derived
    // geometry too, not just a live in-progress one, so it's additive
    // rather than another branch of the same either/or.
    return [
      for (final drawGhost in [...modeGhosts, ..._controller.patternMirrorGhosts])
        for (final polyline in ghostPolylines(drawGhost))
          [for (final (x, y) in polyline) sketchPointToWorld(basis, x, y)],
    ];
  }

  /// P20 follow-up: [PartViewport.drawGhostColor]'s data source - now keyed
  /// off [SketchController.activeLineInference] (Session N: the superset
  /// that also covers parallel/perpendicular/tangent/point-on-curve/
  /// collinear, not just [SketchController.activeLineSnapAxis]'s H/V) so
  /// this embedded 3D preview gets the same live "this tap will auto-add a
  /// relation" recolor `sketch_canvas.dart`'s 2D painter already gives the
  /// flat view. Null (the default colour) for every other tool/state.
  vm.Vector4? get _embeddedDrawGhostColor => _controller.activeDrawGhost is LineGhost
      ? _lineInferenceGhostColor(_controller.activeLineInference?.kind)
      : null;

  /// [vm.Vector4] equivalent of `sketch_canvas.dart`'s `_lineInferenceColors`
  /// map - kept as its own switch here (not a shared table) since
  /// `sketch_geometry_3d.dart` has no dependency on `sketch_controller.dart`'s
  /// [LineInferenceKind] and the two files' colour types don't unify without
  /// a runtime conversion neither side otherwise needs.
  vm.Vector4? _lineInferenceGhostColor(LineInferenceKind? kind) => switch (kind) {
        null => null,
        LineInferenceKind.horizontal || LineInferenceKind.vertical => sketchGhostSnapColor,
        LineInferenceKind.parallel || LineInferenceKind.collinear => sketchGhostParallelColor,
        LineInferenceKind.perpendicular => sketchGhostPerpendicularColor,
        LineInferenceKind.tangent => sketchGhostTangentColor,
        LineInferenceKind.pointOnCurve => sketchGhostPointOnCurveColor,
      };

  /// Indicator-marker counterpart of [_lineInferenceGhostColor] - same
  /// per-kind colours, just at [sketchIndicatorSnapColor]'s full 1.0 alpha
  /// instead of the ghost line's 0.85, mirroring the ghost/marker alpha
  /// split every other embedded-indicator colour in this file already uses.
  vm.Vector4 _lineInferenceIndicatorColor(LineInferenceKind kind) => switch (kind) {
        LineInferenceKind.horizontal || LineInferenceKind.vertical => sketchIndicatorSnapColor,
        LineInferenceKind.parallel || LineInferenceKind.collinear => sketchIndicatorParallelColor,
        LineInferenceKind.perpendicular => sketchIndicatorPerpendicularColor,
        LineInferenceKind.tangent => sketchIndicatorTangentColor,
        LineInferenceKind.pointOnCurve => sketchIndicatorPointOnCurveColor,
      };

  /// P20 follow-up: [PartViewport.drawGhostGuidePolylines]' data source -
  /// mirrors [_embeddedDrawGhostPolylines] exactly, just through
  /// [ghostGuidePolylines] instead of [ghostPolylines] (currently only ever
  /// non-empty for Polygon's own guide circles).
  List<List<vm.Vector3>> get _embeddedDrawGhostGuidePolylines {
    final basis = _effectiveOrbitBasis;
    final ghost = _controller.activeDrawGhost;
    if (basis == null || ghost == null) return const [];
    return [
      for (final polyline in ghostGuidePolylines(ghost))
        [for (final (x, y) in polyline) sketchPointToWorld(basis, x, y)],
    ];
  }

  /// [PartViewport.drawAlignmentGuidePolylines]' data source: the controller's alignment guides cut into dashes at the zoom Orbit View
  /// last reported (so a dash stays about the same size on screen).
  List<List<vm.Vector3>> get _embeddedAlignmentGuidePolylines {
    final basis = _effectiveOrbitBasis;
    if (basis == null || _controller.mode != SketchMode.draw) return const [];
    final guides = _controller.activeAlignmentGuides;
    if (guides.isEmpty) return const [];
    final pixelsPerUnit = _controller.reportedPixelsPerUnit ?? 20.0;
    return [
      for (final guide in guides)
        for (final dash in alignmentGuideDashes(guide, pixelsPerUnit))
          [for (final (x, y) in dash) sketchPointToWorld(basis, x, y)],
    ];
  }

  /// P20 follow-up: [PartViewport.drawIndicatorMarkers]' data source - the
  /// 3D-embedded counterpart to `sketch_canvas.dart`'s in-progress-anchor/
  /// snap-candidate/midpoint point emphasis (see [DrawIndicatorMarker]'s own
  /// doc comment). Draw-mode only - outside it, [SketchController.
  /// isHoveringOrigin]/[hoveredLineMidpoint] would still resolve non-null
  /// from a stale cursor position, but Select mode already has its own,
  /// unrelated hover-highlight system ([PartViewport.selectedEntities]/
  /// `_hoverHit`) - showing this too would be redundant/conflicting.
  List<DrawIndicatorMarker> get _embeddedDrawIndicatorMarkers {
    final basis = _effectiveOrbitBasis;
    if (basis == null) return const [];
    if (_controller.mode != SketchMode.draw) {
      // Select mode has its own hover system; the one thing shown here is the Point Merge will keep.
      final keep = _controller.mergeKeepPointId;
      final keepPoint = keep == null ? null : _controller.points[keep];
      if (keepPoint == null) return const [];
      return [
        DrawIndicatorMarker(
          point: sketchPointToWorld(basis, keepPoint.x, keepPoint.y),
          color: sketchIndicatorCandidateColor,
          width: sketchIndicatorCandidateWidth,
        ),
      ];
    }

    vm.Vector3? worldOfPoint(String? pointId) {
      if (pointId == null) return null;
      final point = _controller.points[pointId];
      if (point == null) return null;
      return sketchPointToWorld(basis, point.x, point.y);
    }

    final markers = <DrawIndicatorMarker>[];

    void addAnchor(String? pointId) {
      final world = worldOfPoint(pointId);
      if (world != null) {
        markers.add(DrawIndicatorMarker(
          point: world,
          color: sketchIndicatorAnchorColor,
          width: sketchIndicatorAnchorWidth,
        ));
      }
    }

    // In-progress anchor Points driving whichever multi-tap shape is
    // currently being placed - mirrors sketch_canvas.dart's own deepOrange
    // emphasis markers exactly.
    if (_controller.circleInProgress) addAnchor(_controller.circleCenterPointId);
    if (_controller.arcInProgress) {
      addAnchor(_controller.arcCenterPointId);
      addAnchor(_controller.arcStartPointId);
    }
    if (_controller.polygonInProgress) addAnchor(_controller.polygonCenterPointId);
    if (_controller.slotInProgress) {
      addAnchor(_controller.slotCenter1PointId);
      addAnchor(_controller.slotCenter2PointId);
    }
    if (_controller.ellipseInProgress) {
      addAnchor(_controller.ellipseCenterPointId);
      addAnchor(_controller.ellipseMajorPointId);
    }
    if (_controller.splineInProgress) {
      for (final pointId in _controller.splineThroughPointIds) {
        addAnchor(pointId);
      }
    }

    // Line's chain-start Point - green (about to close the loop) or plain
    // anchor emphasis otherwise, mirroring sketch_canvas.dart's own
    // isChainStart branch exactly.
    if (_controller.chainInProgress) {
      final chainStartWorld = worldOfPoint(_controller.currentChainStartPointId);
      if (chainStartWorld != null) {
        final snapping = _controller.isHoveringChainStart;
        markers.add(DrawIndicatorMarker(
          point: chainStartWorld,
          color: snapping ? sketchIndicatorSnapColor : sketchIndicatorAnchorColor,
          width: snapping ? sketchIndicatorSnapWidth : sketchIndicatorAnchorWidth,
        ));
      }
    }

    // The origin, about to be snapped onto.
    if (_controller.isHoveringOrigin) {
      final originWorld = worldOfPoint(_controller.originPointId);
      if (originWorld != null) {
        markers.add(DrawIndicatorMarker(
          point: originWorld,
          color: sketchIndicatorSnapColor,
          width: sketchIndicatorSnapWidth,
        ));
      }
    }

    // An existing Point the cursor is hovering near (pre-tap candidate) or
    // that the most recent tap just auto-linked onto (post-tap
    // confirmation) - same cyan visual for both, mirroring
    // sketch_canvas.dart's own single _snapCandidateColor for both triggers.
    final candidateWorld = worldOfPoint(_controller.snapCandidatePointId) ??
        worldOfPoint(_controller.autoCoincidentIndicatorPointId);
    if (candidateWorld != null) {
      markers.add(DrawIndicatorMarker(
        point: candidateWorld,
        color: sketchIndicatorCandidateColor,
        width: sketchIndicatorCandidateWidth,
      ));
    }

    // A Line's own (otherwise invisible) midpoint, while the cursor hovers
    // near enough that a tap would snap onto it.
    final midpoint = _controller.hoveredLineMidpoint;
    if (midpoint != null) {
      markers.add(DrawIndicatorMarker(
        point: sketchPointToWorld(basis, midpoint.$1, midpoint.$2),
        color: sketchIndicatorMidpointColor,
        width: sketchIndicatorMidpointWidth,
      ));
    }

    // Session N follow-up: the embedded-view counterpart to
    // `sketch_canvas.dart`'s `_paintLineInferenceMarker` - a ring at the
    // live parallel/perpendicular/tangent/point-on-curve/collinear
    // candidate's marker point, colored to match the recolored ghost line
    // above (see [_lineInferenceIndicatorColor]). Horizontal/Vertical get no
    // marker here either, matching 2D exactly - the ghost recolor alone is
    // their entire cue.
    final inference = _controller.activeLineInference;
    if (inference != null &&
        inference.kind != LineInferenceKind.horizontal &&
        inference.kind != LineInferenceKind.vertical) {
      markers.add(DrawIndicatorMarker(
        point: sketchPointToWorld(basis, inference.markerX, inference.markerY),
        color: _lineInferenceIndicatorColor(inference.kind),
        width: sketchIndicatorInferenceWidth,
      ));
    }

    return markers;
  }

  /// P31 (2D-sketcher feature parity): [PartViewport.profileFillOutlines]'
  /// data source - every one of [SketchController.closedProfileFills]'s
  /// outer loops, tessellated via [SketchController.profileLoopOutline].
  /// Mode-independent (unlike [_embeddedDrawIndicatorMarkers], not gated on
  /// [SketchController.mode]), same as `sketch_canvas.dart`'s own
  /// `_paintClosedProfileFill`.
  ///
  /// Cached and content-compared up front (see [_embeddedSketchGeometries]'s
  /// own doc comment for why this discipline is applied to every
  /// [PartViewport] prop from the start now, not retrofitted after an
  /// on-device freeze) - a fresh `List` on every [SketchController]
  /// notification would otherwise force [PartViewport] to rebuild the fill
  /// mesh (a real, if smaller, GPU cost) every tick even when the profile
  /// hasn't changed.
  List<List<(double, double)>> _cachedProfileFillOutlines = const [];

  List<List<(double, double)>> get _embeddedProfileFillOutlines {
    final fresh = <List<(double, double)>>[
      for (final loop in _controller.closedProfileFills)
        if (_controller.profileLoopOutlineWithHoles(loop) case final outline?)
          if (outline.length >= 3) outline,
    ];
    final cached = _cachedProfileFillOutlines;
    if (_profileOutlinesEqual(fresh, cached)) return cached;
    _cachedProfileFillOutlines = fresh;
    return fresh;
  }

  bool _profileOutlinesEqual(List<List<(double, double)>> a, List<List<(double, double)>> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!listEquals(a[i], b[i])) return false;
    }
    return true;
  }

  /// P31: [PartViewport.profileBranchMarkers]' data source - one red marker
  /// per [SketchController.profileBranchPointIds] entry, mirroring
  /// `sketch_canvas.dart`'s own `_paintProfileBranchPoints`. Mode-independent,
  /// same reasoning as [_embeddedProfileFillOutlines] above. Cached the same
  /// way for the same reason.
  List<DrawIndicatorMarker> _cachedProfileBranchMarkers = const [];

  List<DrawIndicatorMarker> get _embeddedProfileBranchMarkers {
    final basis = _effectiveOrbitBasis;
    if (basis == null) return const [];
    final fresh = <DrawIndicatorMarker>[
      for (final pointId in _controller.profileBranchPointIds)
        if (_controller.points[pointId] case final point?)
          DrawIndicatorMarker(
            point: sketchPointToWorld(basis, point.x, point.y),
            color: sketchProfileBranchMarkerColor,
            width: sketchProfileBranchMarkerWidth,
          ),
    ];
    final cached = _cachedProfileBranchMarkers;
    if (_indicatorMarkersEqual(fresh, cached)) return cached;
    _cachedProfileBranchMarkers = fresh;
    return fresh;
  }

  bool _indicatorMarkersEqual(List<DrawIndicatorMarker> a, List<DrawIndicatorMarker> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].point != b[i].point || a[i].color != b[i].color || a[i].width != b[i].width) return false;
    }
    return true;
  }

  /// P32 (2D-sketcher feature parity): [PartViewport.constraintOverlayItems]'
  /// data source. Mode-independent, same as `sketch_canvas.dart`'s own
  /// `_paintDimensionOverlays` (constraints stay visible in every mode, not
  /// just while editing). Cached and content-compared, same reasoning as
  /// [_embeddedProfileFillOutlines] - a fresh `List` every notification
  /// would otherwise force an unconditional overlay repaint on every tick
  /// even when nothing constraint-related changed. [ConstraintOverlayItem]'s
  /// own `==`/`hashCode` (see its doc comment) make [listEquals] a true deep
  /// comparison here, not a reference check.
  List<ConstraintOverlayItem> _cachedConstraintOverlayItems = const [];

  /// P39: [_embeddedConstraintOverlayItems] combines every confirmed
  /// constraint's own overlay with [SketchController.dimensionGhostOverlayItems]'
  /// live, in-progress preview - the exact same two-source combination
  /// `sketch_canvas.dart`'s own paint order already has (`_paintDimensionOverlays`
  /// then `_paintGhosts`), just merged into one list here since
  /// [ConstraintOverlay] takes a single flat list rather than layering two
  /// separate painters.
  List<ConstraintOverlayItem> get _embeddedConstraintOverlayItems {
    // On-device feedback ("show/hide constraint labels option is missing
    // from 3D sketch view options"): mirrors [SketchCanvas.labelsVisible]'s
    // own gate in `sketch_canvas.dart` (`if (labelsVisible)
    // _paintDimensionOverlays(canvas)`) - only the already-confirmed
    // constraint overlays are hidden; a live, in-progress dimension ghost
    // (still being placed) stays visible regardless, same as 2D.
    final fresh = [
      if (_constraintLabelsVisible) ..._controller.constraintOverlayItems(),
      ..._controller.dimensionGhostOverlayItems(),
    ];
    final cached = _cachedConstraintOverlayItems;
    if (listEquals(fresh, cached)) return cached;
    _cachedConstraintOverlayItems = fresh;
    return fresh;
  }

  /// P27 bug fix (on-device feedback: Rectangle placement still froze/ANR'd
  /// after the P23 colour-map caching fix below): [PartViewport.
  /// sketchGeometries]' data source used to be built inline, fresh, on
  /// every single call - the *other* half of the exact same "unstable Map
  /// reference forces a full GPU rebuild every frame" bug class the colour
  /// cache below fixes for `sketchEntityColors`, still present here and
  /// apparently still enough on its own to explain the continued freeze
  /// (`PartViewport._syncSketchNodes()`'s own trigger condition ORs
  /// *both* fields together - fixing only one left the other still firing
  /// every rebuild). See [sketchGeometry3DEquals]'s own doc comment for why
  /// a deep content comparison (not `!=`) is required here.
  Map<String, SketchGeometry3D> _cachedEmbeddedSketchGeometries = const {};

  Map<String, SketchGeometry3D> get _embeddedSketchGeometries {
    final basis = _effectiveOrbitBasis;
    if (basis == null) return const {};
    final geometry = sketchGeometry3DFrom(
      basis: basis,
      points: _pointDtosFrom(_controller),
      lines: _lineDtosFrom(_controller),
      circles: _circleDtosFrom(_controller),
      arcs: _arcDtosFrom(_controller),
      ellipses: _ellipseDtosFrom(_controller),
      ellipseArcs: _ellipseArcDtosFrom(_controller),
      splines: _splineDtosFrom(_controller),
      texts: _textDtosFrom(_controller),
      textContours: _textContoursFrom(_controller),
      textBoxes: _textBoxesFrom(_controller),
      selectedTextId:
          _controller.selection?.kind == SelectionKind.text ? _controller.selection!.id : null,
      hiddenPointIds: _hiddenPointIdsFrom(_controller),
      originPointId: _controller.originPointId,
    );
    final key = _controller.sketchId ?? 'active-sketch';
    // On-device feedback: other sketches share the Body hide/show toggle
    // (see [SketchScreen.otherSketchGeometries]'s own doc comment) - hidden
    // exactly like [widget.bodies] is via `bodiesHidden` a few lines below.
    final others = _referenceBodyHidden ? const <String, SketchGeometry3D>{} : _otherSketchGeometries;
    final cached = _cachedEmbeddedSketchGeometries;
    final cachedGeometry = cached[key];
    if (cached.length == others.length + 1 &&
        cachedGeometry != null &&
        sketchGeometry3DEquals(geometry, cachedGeometry) &&
        others.entries.every(
          (e) => cached.containsKey(e.key) && sketchGeometry3DEquals(cached[e.key]!, e.value),
        )) {
      return cached;
    }
    final fresh = {key: geometry, ...others};
    _cachedEmbeddedSketchGeometries = fresh;
    return fresh;
  }

  /// On-device feedback ("the patterned circle under the cursor is not
  /// highlighted and will not select" - reported against this file's own
  /// embedded 3D (Orbit View) sketch editor, a separate rendering/hit-test
  /// pipeline from `sketch_canvas.dart`'s own flat 2D canvas, which had
  /// already been fixed for the identical complaint there): every
  /// committed Pattern/Mirror instance's own derived (ghost) geometry,
  /// resolved into world-space segments and keyed by *owning instance* id -
  /// [PartViewport.patternMirrorGhostSegments]' own data source, feeding
  /// `selection_hit_test.dart`'s `hitTestSketchPatternMirrorInstances` and
  /// the matching hover/selected-highlight lookups in `part_viewport.dart`.
  ///
  /// Deliberately built from [SketchController.patternMirrorGhostsForInstance]
  /// (an id-scoped query) rather than the flat [SketchController.
  /// patternMirrorGhosts] list [_embeddedDrawGhostPolylines] already uses
  /// for plain rendering - that list carries no id at all to key a
  /// per-instance hit-test/highlight off (see that getter's own doc
  /// comment). [ghostPolylines] tessellates each ghost the identical way
  /// `_embeddedDrawGhostPolylines` already does (so hit-testing always
  /// matches what's actually drawn); each resulting polyline is then split
  /// into individual consecutive-pair segments (mirroring `part_viewport.
  /// dart`'s own private `_polygonSegments`, duplicated here rather than
  /// exposed across the `viewport3d`/`sketch` package boundary for a single
  /// small helper) since [PartViewport.patternMirrorGhostSegments] is
  /// segment-shaped, not polyline-shaped - see that field's own doc comment
  /// for why.
  Map<String, List<(vm.Vector3, vm.Vector3)>> get _embeddedPatternMirrorGhostSegments {
    final basis = _effectiveOrbitBasis;
    if (basis == null) return const {};
    final result = <String, List<(vm.Vector3, vm.Vector3)>>{};
    for (final id in [..._controller.patternInstances.keys, ..._controller.mirrorInstances.keys]) {
      final segments = <(vm.Vector3, vm.Vector3)>[];
      for (final ghost in _controller.patternMirrorGhostsForInstance(id)) {
        for (final polyline in ghostPolylines(ghost)) {
          final worldPolyline = [for (final (x, y) in polyline) sketchPointToWorld(basis, x, y)];
          for (var i = 0; i < worldPolyline.length - 1; i++) {
            segments.add((worldPolyline[i], worldPolyline[i + 1]));
          }
        }
      }
      if (segments.isNotEmpty) result[id] = segments;
    }
    return result;
  }

  /// P26 bug fix (on-device feedback: "placing the second point in a
  /// rectangle caused a freeze, then app crash"): [_embeddedSketchEntityColors]
  /// used to build and return a brand-new `Map` instance on every single
  /// call, and `PartViewport`'s own `didUpdateWidget` compares
  /// `sketchEntityColors` by plain `!=` (reference equality - the same
  /// documented contract `sketchGeometries` itself already relies on: "only
  /// build a new Map instance when the content actually changes"). A fresh
  /// instance every rebuild meant *every* `SketchController` notification -
  /// including a plain cursor move that changes no entity's constraint
  /// status at all - looked like a genuine content change, forcing
  /// `_syncSketchNodes()` (a full GPU teardown-and-rebuild of every Line/
  /// Circle/Arc/Ellipse/Spline/Point primitive in the whole Sketch, not
  /// just the entities whose colour actually changed) on every single
  /// frame. Rectangle's own `_buildRectangle` creates ~12 entities
  /// (6 Lines, 4 constraints, a diagonal midpoint constraint, a centre
  /// Point) across a burst of sequential awaited network calls, each
  /// notifying listeners - compounding a full-scene GPU rebuild, on a
  /// rapidly growing entity count, many times in a tight window, which is
  /// almost certainly what actually froze then crashed the app (not a bug
  /// in `_buildRectangle` itself, which is unmodified, shared 2D/3D logic).
  /// Fixed by caching the last-returned `Map` and reusing that exact
  /// reference whenever the freshly-computed content is equal to it -
  /// `PartViewport` then correctly sees "no change" on the (very common)
  /// case where a notification didn't affect anyone's constraint status.
  Map<String, vm.Vector4> _cachedEmbeddedSketchEntityColors = const {};

  /// [PartViewport.sketchEntityColors]' data source - the constraint-status
  /// colour coding `sketch_canvas.dart` has always had, computed the exact
  /// same way (same priority chain, same `SketchController.isEntityFullyConstrained`/
  /// `isPointForcedOverConstrained` reads) but without
  /// that painter's own selected/hovered/grabbed overrides - Orbit View's
  /// selection highlight is a completely separate overlay system
  /// ([PartViewport.selectedEntities]/its own hover node), layered on top
  /// of this base colour by [PartViewport] itself, so duplicating those
  /// three states here would be redundant. Keyed by entity id (Point/Line/
  /// Circle/Arc/Ellipse/Spline all share one id space), matching
  /// [PartViewport.sketchEntityColors]'s own contract. See
  /// [_cachedEmbeddedSketchEntityColors]'s own doc comment for why this
  /// wraps [_computeEmbeddedSketchEntityColors] in a reference-stabilising
  /// cache rather than returning its result directly.
  Map<String, vm.Vector4> get _embeddedSketchEntityColors {
    final colors = _computeEmbeddedSketchEntityColors();
    if (_sketchEntityColorsEqual(colors, _cachedEmbeddedSketchEntityColors)) {
      return _cachedEmbeddedSketchEntityColors;
    }
    _cachedEmbeddedSketchEntityColors = colors;
    return colors;
  }

  bool _sketchEntityColorsEqual(Map<String, vm.Vector4> a, Map<String, vm.Vector4> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (b[entry.key] != entry.value) return false;
    }
    return true;
  }

  Map<String, vm.Vector4> _computeEmbeddedSketchEntityColors() {
    final colors = <String, vm.Vector4>{};
    // A Point shared by several entities (e.g. every corner of a
    // Rectangle) would otherwise re-run `isPointForcedOverConstrained`
    // (itself non-trivial - see its own doc comment) once per entity
    // touching it.
    final overConstrainedCache = <String, bool>{};
    bool pointOverConstrained(String pointId) =>
        overConstrainedCache.putIfAbsent(pointId, () => _controller.isPointForcedOverConstrained(pointId));

    // On-device feedback ("lines in sketcher need to be darker - link their
    // colour to the background colour"): [sketchLineColor] is a fixed
    // light-gray constant, low-contrast against some background choices -
    // same bug class the flat 2D canvas's `_unconstrainedColor` had, fixed
    // the same way here: derived from the 3D viewport's own real,
    // user-configurable background ([ViewPreferences.bgColourHex]) via the
    // same light/dark threshold Flutter's `ThemeData` uses for
    // on-primary-color text, rather than a fixed mid-tone that can wash out
    // against either a light or dark background.
    final embeddedBackground = colorFromHex(ViewPreferences.bgColourHex);
    final embeddedUnconstrainedColor =
        ThemeData.estimateBrightnessForColor(embeddedBackground) == Brightness.light
            ? vm.Vector4(0, 0, 0, 1)
            : vm.Vector4(1, 1, 1, 1);

    vm.Vector4 statusColor({required bool overConstrained, required bool construction, required bool fullyConstrained}) {
      if (overConstrained) return sketchOverConstrainedColor;
      if (construction) return sketchConstructionColor;
      if (fullyConstrained) return sketchFullyConstrainedColor;
      return embeddedUnconstrainedColor;
    }

    for (final line in _controller.lines.values) {
      final overConstrained = pointOverConstrained(line.startPointId) || pointOverConstrained(line.endPointId);
      final fullyConstrained = _controller.isEntityFullyConstrained([line.startPointId, line.endPointId]);
      colors[line.id] =
          statusColor(overConstrained: overConstrained, construction: line.construction, fullyConstrained: fullyConstrained);
    }

    for (final circle in _controller.circles.values) {
      final overConstrained = pointOverConstrained(circle.centerPointId) || pointOverConstrained(circle.radiusPointId);
      final fullyConstrained = _controller.isEntityFullyConstrained([circle.centerPointId, circle.radiusPointId]);
      colors[circle.id] = statusColor(
          overConstrained: overConstrained, construction: circle.construction, fullyConstrained: fullyConstrained);
    }

    for (final arc in _controller.arcs.values) {
      final overConstrained = pointOverConstrained(arc.centerPointId) ||
          pointOverConstrained(arc.startPointId) ||
          pointOverConstrained(arc.endPointId);
      final fullyConstrained = _controller.isEntityFullyConstrained([arc.centerPointId, arc.startPointId, arc.endPointId]);
      colors[arc.id] =
          statusColor(overConstrained: overConstrained, construction: arc.construction, fullyConstrained: fullyConstrained);
    }

    for (final ellipse in _controller.ellipses.values) {
      final overConstrained = pointOverConstrained(ellipse.centerPointId) ||
          pointOverConstrained(ellipse.majorPointId) ||
          pointOverConstrained(ellipse.minorPointId);
      final fullyConstrained = _controller
          .isEntityFullyConstrained([ellipse.centerPointId, ellipse.majorPointId, ellipse.minorPointId]);
      colors[ellipse.id] = statusColor(
          overConstrained: overConstrained, construction: ellipse.construction, fullyConstrained: fullyConstrained);
    }

    for (final spline in _controller.splines.values) {
      final overConstrained = spline.throughPointIds.any(pointOverConstrained);
      final fullyConstrained = _controller.isEntityFullyConstrained(spline.throughPointIds);
      colors[spline.id] = statusColor(
          overConstrained: overConstrained, construction: spline.construction, fullyConstrained: fullyConstrained);
    }

    // Points don't carry their own construction/over-constrained state
    // beyond what SketchController.isPointForcedOverConstrained/
    // isPointFullyConstrained already report per-id - mirrors sketch_canvas.dart's own point loop,
    // minus the origin, which never participates in the green/red/blue
    // status scheme (mirrors 2D's own dedicated origin marker, which is
    // always the same colour regardless of constraint status).
    for (final point in _controller.points.values) {
      if (_controller.originGeometryPointIds.contains(point.id)) continue;
      colors[point.id] = statusColor(
        overConstrained: pointOverConstrained(point.id),
        construction: false,
        fullyConstrained: _controller.isPointFullyConstrained(point.id),
      );
    }
    // P24: the currently-grabbed Point/Line (see [_dragModeActiveInOrbitView])
    // wins over every status colour above - applied last, mirrors 2D's own
    // grabbed > selected > hovered > over-constrained > ... priority chain
    // (Orbit View's selected/hover highlight is a separate overlay layered
    // on top by PartViewport itself, so only "grabbed" needs replicating
    // here).
    // Reference-identity overhaul: a flagged reference Point (lost: red, potentially moved: orange) and anything that ends on it wins over the status
    // colours - the problem must be visible on the sketch itself, not only in the banner / feature tree - but not over a grabbed entity.
    if (_controller.hasFlaggedReferences) {
      final lost = _controller.lostReferencePointIds;
      final moved = _controller.movedReferencePointIds;
      vm.Vector4? flagColor(Iterable<String> pointIds) {
        if (pointIds.any(lost.contains)) return sketchLostReferenceColor;
        if (pointIds.any(moved.contains)) return sketchMovedReferenceColor;
        return null;
      }

      for (final pointId in [...lost, ...moved]) {
        colors[pointId] = lost.contains(pointId) ? sketchLostReferenceColor : sketchMovedReferenceColor;
      }
      for (final line in _controller.lines.values) {
        final color = flagColor([line.startPointId, line.endPointId]);
        if (color != null) colors[line.id] = color;
      }
      for (final arc in _controller.arcs.values) {
        final color = flagColor([arc.centerPointId, arc.startPointId, arc.endPointId]);
        if (color != null) colors[arc.id] = color;
      }
      for (final circle in _controller.circles.values) {
        final color = flagColor([circle.centerPointId]);
        if (color != null) colors[circle.id] = color;
      }
    }
    final draggingPointId = _controller.draggingPointId;
    if (draggingPointId != null) colors[draggingPointId] = sketchGrabbedColor;
    final draggingLineId = _controller.draggingLineId;
    if (draggingLineId != null) colors[draggingLineId] = sketchGrabbedColor;

    return colors;
  }

  /// The "Return to Default View" FAB's action - re-orients the embedded
  /// [PartViewport]'s camera to look straight at the Sketch's own plane,
  /// animated, reusing [PartViewportState.animateToBasis] exactly as the 3D
  /// viewport already does for its camera-into-sketch transition (fixed or
  /// custom plane alike - see [_effectiveOrbitBasis]). Stays in Orbit View
  /// rather than exiting it - leaving is the toggle FAB's job.
  void _returnOrbitToDefaultView() {
    final orbitBasis = _effectiveOrbitBasis;
    if (orbitBasis == null) return;
    _orbitViewportKey.currentState?.animateToBasis(orbitBasis);
  }

  /// On-device feedback: entering Orbit View should always start at [kSketchEntryBodyOpacity]
  /// ~25% transparent default, not whatever [_orbitBodyOpacity] was left at
  /// from a previous Orbit View session on this same Sketch - each entry is
  /// a fresh, predictable "temporary inspection mode" (see
  /// [_buildBaseLayer]'s doc comment), not one that carries state forward.
  ///
  /// On-device feedback ("point tool shouldn't start when opening a
  /// sketch"): resets to Select mode, not a specific draw tool - every
  /// draw tool `SketchSpeedDial.restrictToEmbeddedTools` allows now (P20)
  /// works fine in Orbit View, so there's no longer a "guarantee some tool
  /// that actually works here" reason to force one; Select mode is itself
  /// fully supported (P16) and is the more natural "just opened, haven't
  /// chosen anything yet" starting point. Still guards against a stale
  /// Dimension/Trim mode carried over on a reused, externally-injected
  /// controller (see this class's own `dispose` doc comment for when that
  /// applies) - both are still 2D-only, so Orbit View must never start in
  /// either.
  void _enterOrbitView() {
    if (_controller.mode != SketchMode.select) {
      _controller.exitToSelectMode();
    }
    setState(() {
      _orbitViewActive = true;
      _orbitBodyOpacity = kSketchEntryBodyOpacity;
      // P19 on-device feedback: "Cursor-first" - every fresh entry starts
      // ready to draw/select precisely, not in plain-orbit sub-mode.
      _orbitCursorActive = true;
    });
  }

  /// Stage 23f: the menu panel's content. Opened from the Visibility button
  /// (bug report 2026-11-18, it was a top-left hamburger): a View submenu for
  /// the constraint-label-visibility toggle and the canvas colour/transparency
  /// controls. Opened from the standalone 2D Drawing's File button
  /// ([_fileMenuOpen]): Save/Open/Exit - see [_buildStandaloneFileMenu]. An embedded (Part-anchored) Sketch's
  /// Exit lives in its own dedicated FAB (top-right of the canvas) instead,
  /// so it isn't repeated here for that case.
  ///
  /// `shrinkWrap: true` so this sizes to its own (short) content within
  /// whatever [ConstrainedBox] the caller (the menu overlay above) wraps it
  /// in, rather than trying to fill it - the previous [Drawer]-based
  /// version couldn't do this at all, since a [Drawer] forces its content
  /// to the full screen height regardless.
  Widget _buildMenuPanel(BuildContext context) {
    const density = VisualDensity(horizontal: -4, vertical: -4);
    const titleStyle = TextStyle(fontSize: 13);
    return ListView(
      shrinkWrap: true,
      padding: EdgeInsets.zero,
      children: [
        if (_fileMenuOpen)
          _buildStandaloneFileMenu(context, density, titleStyle)
        else if (_orbitViewActive)
          _build3DViewMenu(context, density, titleStyle, showBodyTransparency: true)
        else
          _build2DViewMenu(context, density, titleStyle),
        // Desktop input D5: the Controls settings (mouse bindings, wheel, orbit speed, shortcut list).
        ListTile(
          dense: true,
          visualDensity: density,
          leading: const Icon(Icons.mouse_outlined, size: 20),
          title: Text('Controls', style: titleStyle),
          onTap: () => unawaited(Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => const ControlsSettingsScreen()),
          )),
        ),
      ],
    );
  }

  /// The standalone "2D Drawing" tool's own File section - Save/Open for
  /// this Sketch's own local file, in place of the Part-level native file
  /// format a Part-anchored Sketch relies on (`part_screen.dart`'s own File
  /// menu) - see [SketchScreen.standalone]'s own doc comment.
  Widget _buildStandaloneFileMenu(BuildContext context, VisualDensity density, TextStyle titleStyle) {
    return ExpansionTile(
      dense: true,
      visualDensity: density,
      leading: const Icon(Icons.folder_outlined, size: 20),
      title: Text('File', style: titleStyle),
      initiallyExpanded: true,
      children: [
        ListTile(
          dense: true,
          visualDensity: density,
          leading: const Icon(Icons.save_outlined, size: 20),
          title: Text('Save', style: titleStyle),
          onTap: _saveStandaloneSketch,
        ),
        ListTile(
          dense: true,
          visualDensity: density,
          leading: const Icon(Icons.folder_open_outlined, size: 20),
          title: Text('Open', style: titleStyle),
          onTap: _openStandaloneSketch,
        ),
        ListTile(
          dense: true,
          visualDensity: density,
          leading: const Icon(Icons.exit_to_app, size: 20),
          title: Text('Exit', style: titleStyle),
          onTap: _exitStandaloneSketch,
        ),
      ],
    );
  }

  Widget _build2DViewMenu(BuildContext context, VisualDensity density, TextStyle titleStyle) {
    return ExpansionTile(
      dense: true,
      visualDensity: density,
      leading: const Icon(Icons.visibility_outlined, size: 20),
      title: Text('View', style: titleStyle),
      initiallyExpanded: true,
      children: [
        SwitchListTile(
          dense: true,
          visualDensity: density,
          title: Text('Constraint Labels', style: titleStyle),
          value: _constraintLabelsVisible,
          onChanged: (value) => setState(() => _constraintLabelsVisible = value),
        ),
        ListTile(
          dense: true,
          visualDensity: density,
          // On-device feedback: used to tint this glyph to match the
          // selected canvas colour, which made it disappear entirely
          // against a similarly-light background (e.g. the default white/
          // near-white swatches) - a fixed colour, matching every other
          // menu row's icon here, keeps it always legible regardless of
          // what's currently selected.
          leading: const Icon(Icons.palette_outlined, size: 20),
          title: Text('Canvas Colour', style: titleStyle),
          onTap: () => _pickCanvasColor(context),
        ),
      ],
    );
  }

  /// Orbit View's own View submenu - on-device feedback: "view options
  /// should be available as in the 3D viewport [...] body colour,
  /// transparency, edges, shaded, wireframe", mirroring
  /// `PartToolbar._buildViewMenu`'s render-mode list and Body Colour/
  /// Transparency entries exactly (reusing the same [showColourSwatchSheet]/
  /// [showBodyOpacitySheet] helpers), scoped down to just what applies to a
  /// read-only embedded viewport - no far clip/perspective/background
  /// colour/scene lighting controls, since those aren't part of the ask and
  /// Orbit View has no persisted preferences of its own to expose them via.
  Widget _build3DViewMenu(
    BuildContext context,
    VisualDensity density,
    TextStyle titleStyle, {
    required bool showBodyTransparency,
  }) {
    return ExpansionTile(
      dense: true,
      visualDensity: density,
      leading: const Icon(Icons.view_in_ar, size: 20),
      title: Text('3D View', style: titleStyle),
      initiallyExpanded: true,
      children: [
        if (_contextInstances.isNotEmpty)
          SwitchListTile(
            key: const ValueKey('sketch-context-components-switch'),
            dense: true,
            visualDensity: density,
            title: Text('Other components', style: titleStyle),
            value: !_contextHidden,
            onChanged: (value) => setState(() => _contextHidden = !value),
          ),
        for (final mode in ViewportRenderMode.values)
          ListTile(
            dense: true,
            visualDensity: density,
            leading: SvgIcon(mode.svgAsset, size: 26),
            title: Text(mode.label, style: titleStyle),
            trailing: mode == _orbitRenderMode ? const Icon(Icons.check, size: 18) : null,
            onTap: () => setState(() => _orbitRenderMode = mode),
          ),
        ListTile(
          dense: true,
          visualDensity: density,
          // A fixed multi-colour glyph, not tinted via ColorFilter like
          // every other icon here - deliberately picked over the
          // tintable/live-color-swatch alternatives so the icon always
          // reads as "colour picker" at a glance; the current selection
          // itself is only ever shown in the picker sheet this opens, not
          // baked into this leading icon.
          leading: SvgPicture.asset(
            'assets/icons/sketchbar/sketchbar_body_colour_cube.svg',
            width: 26,
            height: 26,
          ),
          title: Text('Body Colour', style: titleStyle),
          onTap: () async {
            final hex = await showColourSwatchSheet(
              context,
              title: 'Body Colour',
              swatches: bodyColourSwatches,
              selectedHex: _orbitBodyColourHex,
            );
            if (hex != null) setState(() => _orbitBodyColourHex = hex);
          },
        ),
        if (showBodyTransparency)
          ListTile(
            dense: true,
            visualDensity: density,
            leading: SvgPicture.asset(
              'assets/icons/sketchbar/sketchbar_body_transparency.svg',
              width: 26,
              height: 26,
              colorFilter: ColorFilter.mode(
                Theme.of(context).colorScheme.onSurface,
                BlendMode.srcIn,
              ),
            ),
            title: Text('Body Transparency', style: titleStyle),
            onTap: () async {
              final opacity = await showBodyOpacitySheet(context, initialOpacity: _orbitBodyOpacity);
              if (opacity != null) setState(() => _orbitBodyOpacity = opacity);
            },
          ),
        ListTile(
          dense: true,
          visualDensity: density,
          leading: const Icon(Icons.palette_outlined, size: 20),
          title: Text('Canvas Colour', style: titleStyle),
          onTap: () async {
            final hex = await showColourSwatchSheet(
              context,
              title: 'Canvas Colour',
              swatches: backgroundColourSwatches,
              selectedHex: _orbitCanvasColourHex,
            );
            if (hex != null) setState(() => _orbitCanvasColourHex = hex);
          },
        ),
        ListTile(
          dense: true,
          visualDensity: density,
          leading: const Icon(Icons.opacity, size: 20),
          title: Text('Canvas Transparency', style: titleStyle),
          onTap: () async {
            final opacity = await showBodyOpacitySheet(context, initialOpacity: _orbitCanvasOpacity);
            if (opacity != null) setState(() => _orbitCanvasOpacity = opacity);
          },
        ),
        SwitchListTile(
          dense: true,
          visualDensity: density,
          title: Text('Grid', style: titleStyle),
          value: _orbitGridVisible,
          onChanged: (value) => setState(() => _orbitGridVisible = value),
        ),
        // On-device feedback: this option existed in the flat 2D canvas's
        // own View menu (see [_build2DViewMenu]) but was dropped when Orbit
        // View got its own dedicated menu - re-added here, wired the same
        // way into [_embeddedConstraintOverlayItems].
        SwitchListTile(
          dense: true,
          visualDensity: density,
          title: Text('Constraint Labels', style: titleStyle),
          value: _constraintLabelsVisible,
          onChanged: (value) => setState(() => _constraintLabelsVisible = value),
        ),
      ],
    );
  }

  static const List<Color> _canvasColorSwatches = [
    SketchCanvas.defaultColor,
    Color(0xFFFFFFFF),
    Color(0xFFE8F0FE),
    Color(0xFF2C2C2C),
    Color(0xFF1E1E2E),
  ];

  Future<void> _pickCanvasColor(BuildContext context) async {
    final chosen = await showAdaptiveSheet<Color>(
      context: context,
      builder: (sheetContext) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Wrap(
            spacing: 20,
            runSpacing: 16,
            children: [
              for (final color in _canvasColorSwatches)
                _CanvasColorSwatch(
                  color: color,
                  selected: color == _canvasColor,
                  onTap: () => Navigator.of(sheetContext).pop(color),
                ),
            ],
          ),
        ),
      ),
    );
    if (chosen != null) setState(() => _canvasColor = chosen);
  }

  /// The standalone "2D Drawing" tool's own Save - see [SketchScreen.
  /// standalone]'s own doc comment for why a bare Sketch needs a local
  /// file at all (it has no Part to be saved as part of, unlike every
  /// other Sketch in this app). Mirrors `part_screen.dart`'s
  /// `_exportAndSaveNativeFile` shape exactly (export -> JSON-encode ->
  /// `FilePicker.saveFile`), just calling `SketchApiClient.
  /// exportSketch` instead of the Part-level native-file export.
  String? _lastSavedSketchFileName;

  Future<void> _saveStandaloneSketch() async {
    setState(() {
      _menuOpen = false;
      _fileMenuOpen = false;
    });
    final sketchId = _controller.sketchId;
    if (sketchId == null) return;
    try {
      final data = await _controller.api.exportSketch(sketchId);
      final bytes = Uint8List.fromList(utf8.encode(jsonEncode(data)));
      final saved = await FilePicker.saveFile(
        dialogTitle: 'Save Drawing',
        fileName: _lastSavedSketchFileName ?? 'drawing.DIDSAsketch',
        bytes: bytes,
      );
      if (saved != null) {
        // On Android the last segment of a content:// URI can be a document id, not a name:
        // keep the previous name unless this one looks like a drawing file.
        final name = savedFileNameFromUri(saved);
        if (name != null && name.toLowerCase().endsWith('.didsasketch')) _lastSavedSketchFileName = name;
      }
    } on ApiException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Save failed: ${e.message}')));
    }
  }

  /// [_saveStandaloneSketch]'s inverse - reads a local file the user picks
  /// and imports it as a brand-new Sketch (`SketchApiClient.importSketch`,
  /// always a fresh id server-side - see that method's own doc comment),
  /// then pushes a fresh, standalone [SketchScreen] adopting it. Pushing a
  /// new screen rather than reloading this one in place mirrors
  /// `part_screen.dart`'s own `_openNativeFile`/`PartScreen.initialPartId`
  /// precedent for the identical reason - a clean, fully-reset State for
  /// the newly opened content, not a partially-reused one.
  Future<void> _openStandaloneSketch() async {
    setState(() {
      _menuOpen = false;
      _fileMenuOpen = false;
    });
    final picked = await FilePicker.pickFile(type: FileType.any);
    if (picked == null || !mounted) return;
    final bytes = await picked.readAsBytes();

    Map<String, dynamic> decoded;
    try {
      decoded = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    } catch (_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Not a valid drawing file')));
      return;
    }

    SketchDto? imported;
    try {
      imported = await _controller.api.importSketch(decoded);
    } on ApiException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Open failed: ${e.message}')));
      return;
    }
    if (!mounted) return;

    await Navigator.of(context).pushReplacement(
      MaterialPageRoute(builder: (context) => SketchScreen(adoptSketchId: imported!.id, standalone: true)),
    );
  }

  /// The standalone "2D Drawing" tool's own File > Exit - the embedded
  /// (Part-anchored) case gets an equivalent top-right FAB instead (see its
  /// own comment); a bare, Part-less Sketch has only this File menu entry,
  /// since it's reached via `Navigator.push` from `ToolChooserScreen` and
  /// so always has a route underneath for `.pop()` to return to.
  void _exitStandaloneSketch() {
    setState(() {
      _menuOpen = false;
      _fileMenuOpen = false;
    });
    Navigator.of(context).pop();
  }
}

/// One tappable swatch in [_SketchScreenState._pickCanvasColor]'s sheet -
/// mirrors `viewport3d/view_prefs_sheets.dart`'s `_SwatchTile`, but plain
/// [Color] rather than a persisted `"#RRGGBB"` string, since this is
/// session-only.
class _CanvasColorSwatch extends StatelessWidget {
  final Color color;
  final bool selected;
  final VoidCallback onTap;

  const _CanvasColorSwatch({required this.color, required this.selected, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 48,
        height: 48,
        decoration: BoxDecoration(
          color: color,
          shape: BoxShape.circle,
          border: Border.all(
            color: selected ? Theme.of(context).colorScheme.primary : Colors.grey,
            width: selected ? 3 : 1,
          ),
        ),
        child: selected ? const Icon(Icons.check) : null,
      ),
    );
  }
}



/// Reference-identity overhaul (`docs/reference-identity-design.md`): the strip under the app bar that makes a lost / potentially-moved reference
/// impossible to miss while sketching, and offers the way out - tap Fix to pick the replacement corner for the first lost reference ([SketchController.
/// beginReattach]), or Keep all to accept the ones the backend re-bound on weaker evidence. While re-attaching it tells the user what to tap.
/// Renders nothing for a healthy sketch (the common case).
class _ReferenceHealthBanner extends StatelessWidget {
  final SketchController controller;

  const _ReferenceHealthBanner({required this.controller});

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: controller,
      builder: (context, _) {
        if (controller.isReattaching) {
          final pointId = controller.reattachPointId!;
          return _strip(
            color: Colors.amber.shade100,
            textColor: Colors.amber.shade900,
            icon: Icons.ads_click,
            message: '${controller.describeReferenceProblem(pointId)} '
                '${controller.reattachWantsEdge ? 'Tap the replacement circular edge on the body.' : 'Tap the replacement corner on the body.'}',
            actionLabel: 'Cancel',
            onAction: controller.cancelReattach,
          );
        }
        if (!controller.hasFlaggedReferences) return const SizedBox.shrink();
        final lost = controller.lostReferencePointIds;
        final moved = controller.movedReferencePointIds;
        if (lost.isNotEmpty) {
          return _strip(
            color: Colors.red.shade100,
            textColor: Colors.red.shade900,
            icon: Icons.link_off,
            message: lost.length == 1
                ? 'A reference to the part is lost. ${controller.describeReferenceProblem(lost.first)}'
                : '${lost.length} references to the part are lost.',
            actionLabel: 'Fix',
            onAction: controller.busy ? null : () => controller.beginReattach(lost.first),
          );
        }
        return _strip(
          color: Colors.orange.shade100,
          textColor: Colors.orange.shade900,
          icon: Icons.warning_amber_rounded,
          message: moved.length == 1
              ? 'A reference may have moved. ${controller.describeReferenceProblem(moved.first)}'
              : '${moved.length} references may have moved - check them.',
          actionLabel: 'Keep all',
          onAction: controller.busy
              ? null
              : () async {
                  for (final id in moved) {
                    await controller.confirmReference(id);
                  }
                },
        );
      },
    );
  }

  Widget _strip({
    required Color color,
    required Color textColor,
    required IconData icon,
    required String message,
    required String actionLabel,
    required VoidCallback? onAction,
  }) {
    return Container(
      key: const ValueKey('reference-health-banner'),
      width: double.infinity,
      color: color,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: Row(
        children: [
          Icon(icon, size: 18, color: textColor),
          const SizedBox(width: 8),
          Expanded(child: Text(message, style: TextStyle(color: textColor, fontSize: 13))),
          TextButton(onPressed: onAction, child: Text(actionLabel)),
        ],
      ),
    );
  }
}
