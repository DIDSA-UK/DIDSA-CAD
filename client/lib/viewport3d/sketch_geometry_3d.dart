import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals, setEquals;
import 'package:flutter_scene/scene.dart';
import 'package:vector_math/vector_math.dart' as vm;

import '../api/document_api_client.dart' show MeshDto;
import '../api/sketch_api_client.dart';
import '../sketch/pattern_mirror_expansion.dart';
import 'mesh_geometry.dart' show AlwaysOnTopMaterial, NormalDepthUnlitMaterial, vertexMarkerSegments;
import 'reference_planes.dart';
import 'view_preferences.dart' show ViewPreferences;

/// C3: a Sketch's local-(x, y) -> world embedding basis - either one of the
/// three fixed [ReferencePlaneKind]s ([SketchPlaneBasis.fixed]) or (new in
/// C3) an arbitrary `CreatePlaneFeature`'s own resolved orthonormal basis
/// ([SketchPlaneBasis.custom], built from the backend's `FeatureDto.origin`/
/// `xAxis`/`yAxis`/`normal` - see the backend's `ResolvedPlane`). Generalizes
/// what used to be a bare [ReferencePlaneKind] parameter throughout this
/// file, so a Sketch anchored to a custom plane renders/hit-tests exactly
/// like one on a fixed plane, just with a different (still orthonormal)
/// basis.
class SketchPlaneBasis {
  final vm.Vector3 origin;
  final vm.Vector3 xAxis;
  final vm.Vector3 yAxis;
  final vm.Vector3 normal;

  const SketchPlaneBasis({
    required this.origin,
    required this.xAxis,
    required this.yAxis,
    required this.normal,
  });

  /// The exact basis a fixed [ReferencePlaneKind] already implies - matches
  /// the backend's `app.document.plane_geometry._PLANE_BASIS` table (and so
  /// this class's [fixed] factory reproduces the same world points the old
  /// bare-[ReferencePlaneKind] switch statements below used to, for every
  /// pre-C3 fixed-plane Sketch).
  ///
  /// XZ's `xAxis` is `(-1, 0, 0)`, not `(1, 0, 0)` - confirmed as a real bug,
  /// not a pre-existing convention to preserve: `xAxis cross yAxis` must
  /// equal `normal` for a right-handed basis, and only `(-1,0,0)` satisfies
  /// that given `yAxis=(0,0,1)`/`normal=(0,1,0)` - `(1,0,0)` gave `xAxis
  /// cross yAxis = (0,-1,0) = -normal`, a left-handed basis unique to this
  /// one plane among the three. Every Sketch on the XZ plane was being built
  /// with inverted chirality as a result - see
  /// `backend/app/document/plane_geometry.py`'s own `_PLANE_BASIS` doc
  /// comment for the full derivation and the on-device report that surfaced
  /// it. `yAxis` was kept fixed deliberately: it means a Sketch's own local
  /// +Y ("up" on the 2D sketch canvas) still maps to world +Z on this plane,
  /// so the fix only flips the *horizontal* (local X) direction, not which
  /// way "up" points.
  factory SketchPlaneBasis.fixed(ReferencePlaneKind plane) => switch (plane) {
        ReferencePlaneKind.xy => SketchPlaneBasis(
            origin: vm.Vector3.zero(),
            xAxis: vm.Vector3(1, 0, 0),
            yAxis: vm.Vector3(0, 1, 0),
            normal: vm.Vector3(0, 0, 1),
          ),
        ReferencePlaneKind.xz => SketchPlaneBasis(
            origin: vm.Vector3.zero(),
            xAxis: vm.Vector3(-1, 0, 0),
            yAxis: vm.Vector3(0, 0, 1),
            normal: vm.Vector3(0, 1, 0),
          ),
        ReferencePlaneKind.yz => SketchPlaneBasis(
            origin: vm.Vector3.zero(),
            xAxis: vm.Vector3(0, 1, 0),
            yAxis: vm.Vector3(0, 0, 1),
            normal: vm.Vector3(1, 0, 0),
          ),
      };

  /// Sketcher-roadmap Phase 5: [fixed]'s own xAxis/yAxis, with a Sketch's
  /// own `flip`/`rotationQuarterTurns` (see [SketchDto.flip]/
  /// [SketchDto.rotationQuarterTurns]) applied on top - mirrors the
  /// backend's `app.document.plane_geometry.oriented_basis_for_plane`
  /// exactly (same flip-then-rotate order, same "a 90-degree CCW turn maps
  /// xAxis -> yAxis, yAxis -> -xAxis" formula), so a Sketch's rendered
  /// geometry always lines up with where its Extrude actually builds
  /// material once the orientation is anything other than the default.
  factory SketchPlaneBasis.oriented(
    ReferencePlaneKind plane, {
    required bool flip,
    required int rotationQuarterTurns,
  }) =>
      SketchPlaneBasis.fixed(plane).withOrientation(flip: flip, rotationQuarterTurns: rotationQuarterTurns);

  /// This basis with its origin moved to [newOrigin] (a Sketch's own origin: a Body vertex, a Sketch Point or a circle's centre, already projected onto the plane by
  /// the backend - `FeatureDto.resolvedSketchOrigin`). The axes and the normal stay the plane's. Null = no change (the plane's own origin).
  SketchPlaneBasis withOrigin(vm.Vector3? newOrigin) =>
      newOrigin == null ? this : SketchPlaneBasis(origin: newOrigin, xAxis: xAxis, yAxis: yAxis, normal: normal);

  /// [oriented]'s own flip-then-rotate transform, generalized to start from
  /// any orthonormal basis rather than only [fixed]'s three fixed planes -
  /// a custom (`create_plane`) plane's own resolved basis is exactly as
  /// valid a starting point (still just `origin`/`xAxis`/`yAxis`/`normal`),
  /// so a Sketch anchored to one can support the same flip/rotate
  /// orientation controls a fixed-plane Sketch already does. Bug fix: the
  /// orientation confirm step never triggered for a custom-plane Sketch at
  /// all - see `part_screen.dart`'s `_addSketchFeature`.
  SketchPlaneBasis withOrientation({required bool flip, required int rotationQuarterTurns}) {
    var xAxis = flip ? -this.xAxis : this.xAxis;
    var yAxis = this.yAxis;
    for (var i = 0; i < rotationQuarterTurns % 4; i++) {
      final nextX = yAxis;
      final nextY = -xAxis;
      xAxis = nextX;
      yAxis = nextY;
    }
    return SketchPlaneBasis(origin: origin, xAxis: xAxis, yAxis: yAxis, normal: normal);
  }
}

/// Maps a Sketch-local 2D point onto its [basis] in 3D world space, for
/// rendering a Sketch's Lines/Circles in the 3D viewport - `origin + x *
/// xAxis + y * yAxis`, the same formula the backend's `ResolvedPlane`-based
/// embedding (`app.document.extrude.basis_point_to_world`) uses, so a
/// Sketch's own rendered geometry always lines up with where its Extrude
/// actually builds material.
vm.Vector3 sketchPointToWorld(SketchPlaneBasis basis, double x, double y) =>
    basis.origin + basis.xAxis * x + basis.yAxis * y;

/// The inverse of [sketchPointToWorld]: projects [point] onto [basis]'s
/// local 2D coordinates. Used for Stage 12's ghost wireframe overlay (see
/// [projectMeshEdgesOntoPlane]) - a plain dot-product projection against
/// [basis]'s own axes is exact (not an approximation) because [basis]'s
/// `xAxis`/`yAxis` are always orthonormal (guaranteed by the backend's
/// `ResolvedPlane`, fixed or custom alike).
(double, double) worldPointToSketch(SketchPlaneBasis basis, vm.Vector3 point) {
  final local = point - basis.origin;
  return (local.dot(basis.xAxis), local.dot(basis.yAxis));
}

/// Where a dimension label sits relative to the pointer that grabbed it, in sketch units: [labelWorld] is the label
/// on the sketch plane, [cursorWorld] the plane point under the pointer. Handed to `beginLabelDrag` so the label keeps
/// its place under the pointer instead of jumping to it on the first move.
(double, double) embeddedLabelGrabOffset(SketchPlaneBasis basis, vm.Vector3 cursorWorld, vm.Vector3 labelWorld) {
  final (cursorX, cursorY) = worldPointToSketch(basis, cursorWorld);
  final (labelX, labelY) = worldPointToSketch(basis, labelWorld);
  return (labelX - cursorX, labelY - cursorY);
}

/// Projects every mesh-edge [segments] pair (see [edgeSegmentsFromMesh] in
/// mesh_geometry.dart) onto [basis] via [worldPointToSketch] - the existing
/// solid's edges, flattened into the active Sketch's own 2D coordinate
/// space, ready for [SketchCanvas]'s ghost-overlay painter (Stage 12 item
/// 9). Plain `(double, double)` tuples rather than a Sketch-package type,
/// so this stays in viewport3d and the 2D sketch package doesn't need to
/// depend on it.
List<((double, double), (double, double))> projectMeshEdgesOntoPlane(
  SketchPlaneBasis basis,
  List<(vm.Vector3, vm.Vector3)> segments,
) =>
    [
      for (final segment in segments)
        (worldPointToSketch(basis, segment.$1), worldPointToSketch(basis, segment.$2)),
    ];

/// Sketcher-roadmap Phase 4.3 v1: the per-point analogue of
/// [projectMeshEdgesOntoPlane] - projects a Body's real B-rep vertices
/// (`MeshDto.topologyVertices`/`topologyVertexIds`, already computed
/// server-side independently of the triangle mesh - see
/// `backend/app/document/mesh.py`'s `_extract_topology_vertices`) onto
/// [basis], ready for [SketchCanvas]'s ghost-overlay pick targets. [bodyId]
/// is threaded through unchanged (not itself projected) so a picked ghost
/// vertex round-trips into a real `SubShapeRef`/materialize-a-Point call -
/// see [SketchController.pickReferenceGhostVertex].
List<(String, int, double, double)> projectMeshVerticesOntoPlane(
  SketchPlaneBasis basis,
  String bodyId,
  MeshDto mesh,
) {
  final result = <(String, int, double, double)>[];
  for (var i = 0; i < mesh.topologyVertices.length; i++) {
    final v = mesh.topologyVertices[i];
    final (x, y) = worldPointToSketch(basis, vm.Vector3(v[0], v[1], v[2]));
    result.add((bodyId, mesh.topologyVertexIds[i], x, y));
  }
  return result;
}

/// Sketcher-roadmap Phase 4.3 v2: the per-edge analogue of
/// [projectMeshVerticesOntoPlane] - projects a Body's real edge polylines
/// (`MeshDto.edges`/`edgeIds`, the same dense per-segment id
/// `SelectionEntityRef`'s own edge picking in the 3D viewport already
/// trusts as a `SubShapeRef.index` for Fillet/Chamfer - see
/// `selection_hit_test.dart`) onto [basis], ready for [SketchCanvas]'s
/// ghost-overlay pick targets. [bodyId]/edge id are threaded through
/// unchanged (not projected) so a picked ghost edge round-trips into a
/// real `SubShapeRef`/materialize-an-edge call - see
/// [SketchController.pickReferenceGhostEdge]. A curved edge's several
/// consecutive mesh segments all carry that edge's *same* id, exactly
/// like [edgeSegmentsFromMesh] (mesh_geometry.dart) already assumes for
/// rendering - deliberately a separate list from that one rather than
/// adding ids onto it, since [edgeSegmentsFromMesh]'s own id-less
/// segments still drive the unrelated Phase 4.1 ghost wireframe render
/// unchanged.
List<(String, int, (double, double), (double, double))> projectMeshEdgesOntoPlaneWithIds(
  SketchPlaneBasis basis,
  String bodyId,
  MeshDto mesh,
) {
  final result = <(String, int, (double, double), (double, double))>[];
  var segmentIndex = 0;
  for (var i = 0; i + 5 < mesh.edges.length; i += 6) {
    final start = worldPointToSketch(basis, vm.Vector3(mesh.edges[i], mesh.edges[i + 1], mesh.edges[i + 2]));
    final end =
        worldPointToSketch(basis, vm.Vector3(mesh.edges[i + 3], mesh.edges[i + 4], mesh.edges[i + 5]));
    result.add((bodyId, mesh.edgeIds[segmentIndex], start, end));
    segmentIndex++;
  }
  return result;
}

/// Segments approximating a rendered Circle/Ellipse outline - high enough to
/// read as round at [referencePlaneSize]-ish scales without costing much per
/// circle.
const int circleSegments3D = 32;

/// Segments approximating a rendered Arc outline - fewer than a full circle
/// since an Arc is only ever a partial sweep, not a full turn.
const int arcSegments3D = 24;

/// Segments approximating one cubic-Bezier Spline segment's curve.
const int splineSegmentSteps3D = 16;

/// Pure, GPU-independent description of one Sketch's Points/Lines/Circles/
/// Arcs/Ellipses/Splines already projected into 3D world space via
/// [sketchPointToWorld] - the testable counterpart to
/// [buildSketchGeometryNode] below.
///
/// Prompt C1: [points]/[pointIds] and [lineIds] (parallel to [lineSegments])
/// were added so the 3D viewport's hit-testing can resolve a ray hit back to
/// a real backend `Point`/Line id (see `selection_hit_test.dart`'s
/// `hitTestBodies`) - before this prompt, this type only carried enough
/// data to *draw* a Sketch's geometry, never enough to select any of it.
/// On-device feedback: Circles originally had no parallel id array (C1's
/// scope was Point/Line picking only), but a Circle can be its own closed
/// Profile (see `app.sketch.profile._circle_profile`) just as much as a
/// Line-chain loop can, and Prompt G's profile picker needs to let a user
/// tap one to pick it - [circleIds] (parallel to [circlePolygons]) closes
/// that gap, mirroring [lineIds] exactly.
///
/// Bug fix (on-device feedback): Arc/Ellipse/Spline never had any 3D
/// representation at all - [sketchGeometry3DFrom] only ever converted
/// Points/Lines/Circles, so a Sketch containing any of the three (or a
/// Slot/Text, both built from them - see that function's own doc comment)
/// silently drew nothing for those entities in the main 3D Part viewport,
/// even though the same Sketch rendered correctly on its own 2D canvas.
/// [arcPolylines]/[ellipsePolygons]/[splinePolylines] (each with a parallel
/// id array, mirroring [circlePolygons]/[circleIds]) close that gap -
/// hit-testing/selection for these three isn't wired up here (out of scope
/// for this fix, matching how Circle's own [circleIds] long predates any
/// Arc/Ellipse/Spline selection support), only rendering.
class SketchGeometry3D {
  final List<(vm.Vector3, vm.Vector3)> lineSegments;
  final List<String> lineIds;

  /// Lines of a 3D sketch that end in a bend, by id: how they are drawn, from start to end, with half of the arc at that end. [lineSegments]
  /// still has them from corner to corner.
  final Map<String, List<vm.Vector3>> lineCurves;
  final List<vm.Vector3> points;
  final List<String> pointIds;
  final List<List<vm.Vector3>> circlePolygons;
  final List<String> circleIds;
  final List<List<vm.Vector3>> arcPolylines;
  final List<String> arcIds;
  final List<List<vm.Vector3>> ellipsePolygons;
  final List<String> ellipseIds;

  /// EllipseArc's own [arcPolylines]-shaped sibling - a partial ellipse
  /// tessellated as an open polyline (no closing point, mirroring
  /// [arcPolylines]'s own "already open" note), swept in the ellipse's own
  /// parametric frame (see `SketchController._ellipseParametricAngle`) from
  /// its start Point to its end Point, CCW - the same convention
  /// [sketchGeometry3DFrom] uses to build it.
  final List<List<vm.Vector3>> ellipseArcPolylines;
  final List<String> ellipseArcIds;
  final List<List<vm.Vector3>> splinePolylines;
  final List<String> splineIds;

  /// 3D-viewport Text tool round (`docs/text-tool-3d-viewport-scope.md`
  /// §2.1): one loop per glyph contour's outer boundary *or* one of its
  /// own holes (an "o" contributes two entries here - an outer ring and
  /// an inner counter - each independently closed, exactly the shape
  /// `app.sketch.text_geometry.text_to_polygons`/`_text_profile` already
  /// produce server-side; see [buildSketchGeometryNode]'s own comment for
  /// why this file draws Text as outline loops only, the same as every
  /// other curved entity here, rather than a filled/holed fill the way
  /// the 2D canvas does), each closed (first point repeated as the last -
  /// unlike [circlePolygons]'s own generation loop, these come from
  /// already-tessellated server data with no such implicit repeat baked
  /// in, so [sketchGeometry3DFrom] adds it explicitly). [textIds]
  /// (parallel, one owning Text entity id per loop - never unique, since
  /// one multi-glyph Text contributes many loops) mirrors [circleIds]'s
  /// own role.
  final List<List<vm.Vector3>> textPolygons;
  final List<String> textIds;

  /// The middle of the box round everything drawn; null for an empty Sketch.
  vm.Vector3? get middle {
    vm.Aabb3? box;
    void add(vm.Vector3 p) => box == null ? box = vm.Aabb3.minMax(p, p) : box!.hullPoint(p);
    for (final (a, b) in lineSegments) {
      add(a);
      add(b);
    }
    for (final curves in [circlePolygons, arcPolylines, ellipsePolygons, ellipseArcPolylines, splinePolylines, textPolygons]) {
      for (final curve in curves) {
        curve.forEach(add);
      }
    }
    return box?.center;
  }

  /// §2.3's own resize/position handles' construction-line bounding box +
  /// center lines, in world space - at most 4 (box edges) + 2 (center
  /// lines) segments, always dashed (see [buildSketchGeometryNode]'s own
  /// rendering - unlike every other dashed thing here, this never checks
  /// [constructionIds], since it's not a real sketch entity at all, just
  /// paint-time chrome). Empty unless [sketchGeometry3DFrom]'s own
  /// `selectedTextId` names a Text with a box (`textBoxes`) - mirrors
  /// `sketch_canvas.dart`'s own "only the currently selected Text" gate,
  /// so this file's own doc comment on [SketchController.textBox]
  /// applies equally here.
  final List<(vm.Vector3, vm.Vector3)> textHandleLines;

  /// The same two handles `sketch_canvas.dart` draws (center, then
  /// corner, in that order - exactly 0 or 2 entries) - rendered as small
  /// marker primitives, the 3D-embedded counterpart of that file's own
  /// diamond/square paint calls.
  final List<vm.Vector3> textHandleMarkers;

  /// P26 (2D-sketcher feature parity): the subset of [lineIds]/[circleIds]/
  /// [arcIds]/[ellipseIds]/[splineIds] flagged `construction` on their own
  /// DTO - [buildSketchGeometryNode] dashes exactly these, mirroring
  /// `sketch_canvas.dart`'s own dashed-stroke look for construction
  /// geometry. Points have no construction flag of their own (a Point is
  /// never itself "construction", only the Line/Circle/etc. built from it
  /// can be), so this only ever contains entries from those five id lists.
  final Set<String> constructionIds;

  /// On-device feedback (bug fix: a Circle's own outline vanishing
  /// entirely - fill still showing - whenever its centre Point was hidden
  /// by the hover-reveal feature): [points]/[pointIds] must stay the
  /// *complete* set every entity here resolves its own defining Points
  /// against (`sketchGeometry3DFrom`'s own `pointsById` lookups silently
  /// `continue`, dropping the whole entity, the moment one of its Points
  /// is missing) - so "hide this Point's marker until hover-revealed" can
  /// never be implemented by omitting it from that list, unlike
  /// `sketch_canvas.dart`'s own equivalent (which only ever gates its
  /// *drawing* loop, never touches the underlying Point map other
  /// entities resolve against). This is the 3D-embedded counterpart of
  /// that same gate instead: [buildSketchGeometryNode] skips creating a
  /// marker primitive for any id in here, while every entity referencing
  /// it still resolves normally.
  final Set<String> hiddenPointIds;

  /// On-device feedback ("make the origin an asterisk... it should look the
  /// same independent of the zoom level"): which of [pointIds] (if any) is
  /// the Sketch's own origin - [buildSketchGeometryNode] skips this one
  /// point's marker entirely (like [hiddenPointIds], but permanently rather
  /// than for hover-reveal), since the origin gets its own dedicated,
  /// genuinely constant-screen-size marker instead - a plain screen-space
  /// overlay (`PartViewport`'s `_OriginMarkerPainter`), not real 3D-embedded
  /// geometry the way every other marker here is (which is why a world-space
  /// asterisk built from real geometry could never be made to look the same
  /// at every zoom level - real geometry, by definition, doesn't). Null (the
  /// default) for every caller except `sketch_screen.dart`'s actively-edited
  /// Sketch - a reference Sketch drawn for context (`part_screen.dart`, or
  /// this Sketch's own `otherSketchGeometries` siblings) has no live
  /// `SketchController` to ask, and isn't the thing being edited anyway, so
  /// its origin (if any) just renders as an ordinary point.
  final String? originPointId;

  const SketchGeometry3D({
    required this.lineSegments,
    required this.lineIds,
    this.lineCurves = const {},
    required this.points,
    required this.pointIds,
    required this.circlePolygons,
    required this.circleIds,
    this.arcPolylines = const [],
    this.arcIds = const [],
    this.ellipsePolygons = const [],
    this.ellipseIds = const [],
    this.ellipseArcPolylines = const [],
    this.ellipseArcIds = const [],
    this.splinePolylines = const [],
    this.splineIds = const [],
    this.textPolygons = const [],
    this.textIds = const [],
    this.textHandleLines = const [],
    this.textHandleMarkers = const [],
    this.constructionIds = const <String>{},
    this.hiddenPointIds = const <String>{},
    this.originPointId,
  });

  static const empty = SketchGeometry3D(
    lineSegments: [],
    lineIds: [],
    points: [],
    pointIds: [],
    circlePolygons: [],
    circleIds: [],
  );

  /// Line [i] as it is drawn.
  List<(vm.Vector3, vm.Vector3)> drawnLine(int i) => switch (lineCurves[lineIds[i]]) {
        final curve? => [for (var n = 1; n < curve.length; n++) (curve[n - 1], curve[n])],
        _ => [lineSegments[i]],
      };

  bool get isEmpty =>
      lineSegments.isEmpty &&
      points.isEmpty &&
      circlePolygons.isEmpty &&
      arcPolylines.isEmpty &&
      ellipsePolygons.isEmpty &&
      ellipseArcPolylines.isEmpty &&
      splinePolylines.isEmpty &&
      textPolygons.isEmpty;
}

/// P27 bug fix (on-device feedback: Rectangle placement still froze/ANR'd
/// after the P23 colour-map caching fix): deep content equality for two
/// [SketchGeometry3D] instances - `sketch_screen.dart` builds a fresh
/// [SketchGeometry3D] (via [sketchGeometry3DFrom]) on every single
/// `SketchController` notification and needs this to decide whether the
/// result actually differs from what it built last time, exactly the same
/// "only build a new instance when content genuinely changed" contract
/// [PartViewport.sketchGeometries] itself already documents - a fresh
/// instance every rebuild, even with byte-for-byte identical content, was
/// forcing `PartViewport._syncSketchNodes()` (a full GPU teardown-and-
/// rebuild of every entity's `Node`/`MeshPrimitive`/`PolylineGeometry` in
/// the whole Sketch) on every rebuild - the other half of the same class of
/// bug the P23 colour-map fix addressed for `sketchEntityColors`, still
/// present here and apparently still enough on its own to explain the
/// continued freeze. [listEquals]/[setEquals] handle the flat `List`/`Set`
/// fields directly (a record like `(vm.Vector3, vm.Vector3)` and
/// `vm.Vector3`/`vm.Vector4` themselves already have proper structural
/// `==`); the four `List<List<vm.Vector3>>` fields need one extra level of
/// [listEquals] per element, since a plain `List`'s own `==` is identity-
/// based, not deep.
bool sketchGeometry3DEquals(SketchGeometry3D a, SketchGeometry3D b) {
  if (identical(a, b)) return true;
  bool nestedListEquals(List<List<vm.Vector3>> x, List<List<vm.Vector3>> y) {
    if (x.length != y.length) return false;
    for (var i = 0; i < x.length; i++) {
      if (!listEquals(x[i], y[i])) return false;
    }
    return true;
  }

  return listEquals(a.lineSegments, b.lineSegments) &&
      listEquals(a.lineIds, b.lineIds) &&
      a.lineCurves.length == b.lineCurves.length &&
      a.lineCurves.entries.every((e) => listEquals(e.value, b.lineCurves[e.key])) &&
      listEquals(a.points, b.points) &&
      listEquals(a.pointIds, b.pointIds) &&
      nestedListEquals(a.circlePolygons, b.circlePolygons) &&
      listEquals(a.circleIds, b.circleIds) &&
      nestedListEquals(a.arcPolylines, b.arcPolylines) &&
      listEquals(a.arcIds, b.arcIds) &&
      nestedListEquals(a.ellipsePolygons, b.ellipsePolygons) &&
      listEquals(a.ellipseIds, b.ellipseIds) &&
      nestedListEquals(a.ellipseArcPolylines, b.ellipseArcPolylines) &&
      listEquals(a.ellipseArcIds, b.ellipseArcIds) &&
      nestedListEquals(a.splinePolylines, b.splinePolylines) &&
      listEquals(a.splineIds, b.splineIds) &&
      nestedListEquals(a.textPolygons, b.textPolygons) &&
      listEquals(a.textIds, b.textIds) &&
      listEquals(a.textHandleLines, b.textHandleLines) &&
      listEquals(a.textHandleMarkers, b.textHandleMarkers) &&
      setEquals(a.constructionIds, b.constructionIds) &&
      setEquals(a.hiddenPointIds, b.hiddenPointIds) &&
      a.originPointId == b.originPointId;
}

/// On-device feedback ("the patterned entity is not visible in the sketch
/// when viewed in the 3d viewport"): [points]/[lines]/[circles]/[arcs],
/// each with every one of [patternInstances]'/[mirrorInstances]' own
/// derived (synthetic-id) copies appended - shares `pattern_mirror_
/// expansion.dart`'s id/point/welding scheme with the 2D sketcher's own
/// consumers (`SketchController.committedPatternMirrorExpansion`,
/// `sketch_canvas.dart`'s `_addLoopBoundary`), just working off the raw
/// API DTOs `part_screen.dart`'s `_refreshSketchGeometries` already has on
/// hand instead of a live `SketchController`'s state. A no-op (returns the
/// inputs unchanged) when both instance lists are empty, the overwhelmingly
/// common case - no reason to allocate new lists for every Sketch that has
/// no Pattern/Mirror at all.
///
/// Ellipse/EllipseArc are valid Pattern/Mirror sources too (client-side:
/// `pattern_mirror_expansion.dart`'s `PatternMirrorEntityKind.ellipse`/
/// `.ellipseArc`) - [ellipses]/[ellipseArcs] are fed into the expansion the
/// same way [lines]/[circles]/[arcs] are, and the returned lists carry
/// their own derived copies too; [splines] alone passes straight through
/// untouched (never a valid source), and callers still merge it into
/// [sketchGeometry3DFrom] directly.
(List<PointDto>, List<LineDto>, List<CircleDto>, List<ArcDto>, List<EllipseDto>, List<EllipseArcDto>)
    expandPatternMirrorDtos({
  required List<PointDto> points,
  required List<LineDto> lines,
  required List<CircleDto> circles,
  required List<ArcDto> arcs,
  List<EllipseDto> ellipses = const [],
  List<EllipseArcDto> ellipseArcs = const [],
  required List<SketchPatternInstanceDto> patternInstances,
  required List<SketchMirrorInstanceDto> mirrorInstances,
}) {
  if (patternInstances.isEmpty && mirrorInstances.isEmpty) {
    return (points, lines, circles, arcs, ellipses, ellipseArcs);
  }

  final pointsMap = <String, (double, double)>{for (final p in points) p.id: (p.x, p.y)};
  final entitiesMap = <String, PatternMirrorSourceEntity>{
    for (final line in lines)
      line.id: PatternMirrorSourceEntity(
        id: line.id,
        kind: PatternMirrorEntityKind.line,
        construction: line.construction,
        startPointId: line.startPointId,
        endPointId: line.endPointId,
      ),
    for (final circle in circles)
      circle.id: PatternMirrorSourceEntity(
        id: circle.id,
        kind: PatternMirrorEntityKind.circle,
        construction: circle.construction,
        centerPointId: circle.centerPointId,
        startPointId: circle.radiusPointId,
      ),
    for (final arc in arcs)
      arc.id: PatternMirrorSourceEntity(
        id: arc.id,
        kind: PatternMirrorEntityKind.arc,
        construction: arc.construction,
        centerPointId: arc.centerPointId,
        startPointId: arc.startPointId,
        endPointId: arc.endPointId,
      ),
    for (final ellipse in ellipses)
      ellipse.id: PatternMirrorSourceEntity(
        id: ellipse.id,
        kind: PatternMirrorEntityKind.ellipse,
        construction: ellipse.construction,
        startPointId: '',
        majorPointId: ellipse.majorPointId,
        minorPointId: ellipse.minorPointId,
        majorPointNegId: ellipse.majorPointNegId,
        minorPointNegId: ellipse.minorPointNegId,
        centerPointId: ellipse.centerPointId,
      ),
    for (final ellipseArc in ellipseArcs)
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

  PatternMirrorDirection toDirection(SketchPatternDirectionDto dto) =>
      PatternMirrorDirection(lineId: dto.lineId, fixedAxis: dto.fixedAxis);
  PatternMirrorDirection? toDirectionOrNull(SketchPatternDirectionDto? dto) => dto == null ? null : toDirection(dto);

  final expansion = expandPatternAndMirrorInstances(
    points: pointsMap,
    entities: entitiesMap,
    patternInstances: [
      for (final dto in patternInstances)
        PatternMirrorPatternInstance(
          id: dto.id,
          sourceEntityIds: dto.sourceEntityIds,
          direction1: toDirection(dto.direction1),
          count1: dto.count1,
          spacing1: dto.spacing1,
          reverse1: dto.reverse1,
          direction2: toDirectionOrNull(dto.direction2),
          count2: dto.count2,
          spacing2: dto.spacing2,
          reverse2: dto.reverse2,
        ),
    ],
    mirrorInstances: [
      for (final dto in mirrorInstances)
        PatternMirrorMirrorInstance(id: dto.id, sourceEntityIds: dto.sourceEntityIds, mirrorLineId: dto.mirrorLineId),
    ],
  );
  if (expansion.isEmpty) return (points, lines, circles, arcs, ellipses, ellipseArcs);

  (double, double)? resolvePoint(String id) => pointsMap[id] ?? expansion.points[id];

  final mergedPoints = [
    ...points,
    for (final entry in expansion.points.entries) PointDto(id: entry.key, x: entry.value.$1, y: entry.value.$2),
  ];
  final mergedLines = [...lines];
  final mergedCircles = [...circles];
  final mergedArcs = [...arcs];
  final mergedEllipses = [...ellipses];
  final mergedEllipseArcs = [...ellipseArcs];

  for (final entity in expansion.entities) {
    switch (entity.kind) {
      case PatternMirrorEntityKind.line:
        final start = resolvePoint(entity.startPointId);
        final end = resolvePoint(entity.endPointId);
        if (start == null || end == null) continue;
        final dx = end.$1 - start.$1;
        final dy = end.$2 - start.$2;
        mergedLines.add(LineDto(
          id: entity.id,
          startPointId: entity.startPointId,
          endPointId: entity.endPointId,
          length: math.sqrt(dx * dx + dy * dy),
          construction: entity.construction,
        ));
      case PatternMirrorEntityKind.circle:
        final center = resolvePoint(entity.centerPointId!);
        final edge = resolvePoint(entity.startPointId);
        if (center == null || edge == null) continue;
        final dx = edge.$1 - center.$1;
        final dy = edge.$2 - center.$2;
        mergedCircles.add(CircleDto(
          id: entity.id,
          centerPointId: entity.centerPointId!,
          radiusPointId: entity.startPointId,
          radius: math.sqrt(dx * dx + dy * dy),
          construction: entity.construction,
        ));
      case PatternMirrorEntityKind.arc:
        final center = resolvePoint(entity.centerPointId!);
        final start = resolvePoint(entity.startPointId);
        if (center == null || start == null) continue;
        final dx = start.$1 - center.$1;
        final dy = start.$2 - center.$2;
        mergedArcs.add(ArcDto(
          id: entity.id,
          centerPointId: entity.centerPointId!,
          startPointId: entity.startPointId,
          endPointId: entity.endPointId,
          radius: math.sqrt(dx * dx + dy * dy),
          construction: entity.construction,
        ));
      case PatternMirrorEntityKind.ellipse:
        final center = resolvePoint(entity.centerPointId!);
        final major = resolvePoint(entity.majorPointId!);
        final minor = resolvePoint(entity.minorPointId!);
        if (center == null || major == null || minor == null) continue;
        final majorDx = major.$1 - center.$1, majorDy = major.$2 - center.$2;
        final minorDx = minor.$1 - center.$1, minorDy = minor.$2 - center.$2;
        mergedEllipses.add(EllipseDto(
          id: entity.id,
          centerPointId: entity.centerPointId!,
          majorPointId: entity.majorPointId!,
          majorPointNegId: entity.majorPointNegId!,
          minorPointId: entity.minorPointId!,
          minorPointNegId: entity.minorPointNegId!,
          majorAxisLineId: '',
          minorAxisLineId: '',
          majorRadius: math.sqrt(majorDx * majorDx + majorDy * majorDy),
          minorRadius: math.sqrt(minorDx * minorDx + minorDy * minorDy),
          rotation: math.atan2(majorDy, majorDx),
          construction: entity.construction,
        ));
      case PatternMirrorEntityKind.ellipseArc:
        final center = resolvePoint(entity.centerPointId!);
        final major = resolvePoint(entity.majorPointId!);
        final minor = resolvePoint(entity.minorPointId!);
        if (center == null || major == null || minor == null) continue;
        final majorDx = major.$1 - center.$1, majorDy = major.$2 - center.$2;
        final minorDx = minor.$1 - center.$1, minorDy = minor.$2 - center.$2;
        mergedEllipseArcs.add(EllipseArcDto(
          id: entity.id,
          centerPointId: entity.centerPointId!,
          majorPointId: entity.majorPointId!,
          minorPointId: entity.minorPointId!,
          startPointId: entity.startPointId,
          endPointId: entity.endPointId,
          majorAxisLineId: '',
          minorAxisLineId: '',
          majorRadius: math.sqrt(majorDx * majorDx + majorDy * majorDy),
          minorRadius: math.sqrt(minorDx * minorDx + minorDy * minorDy),
          rotation: math.atan2(majorDy, majorDx),
          construction: entity.construction,
        ));
    }
  }

  return (mergedPoints, mergedLines, mergedCircles, mergedArcs, mergedEllipses, mergedEllipseArcs);
}

/// Builds [SketchGeometry3D] from a Sketch's raw DTOs - resolving each
/// Line's/Circle's/Arc's/Ellipse's/Spline's point references against
/// [points] and silently skipping any that reference a missing point id
/// (rather than throwing), since a transient inconsistency here should
/// degrade to "one entity missing", not break the whole 3D viewport.
///
/// [arcs]/[ellipses]/[splines] default to empty so every existing call site
/// (and every existing test constructing this) keeps compiling unchanged -
/// callers that actually want these rendered (currently only
/// `part_screen.dart`'s `_refreshSketchGeometries`) opt in explicitly. Slot
/// (two Arcs + two tangent Lines) and Polygon (only Lines) need no entry of
/// their own here - they're already covered once their component
/// Arc/Line entities are. Text is *not* covered (its own glyph outlines
/// come from a dedicated preview endpoint, not a Point/Line/Circle/Arc/
/// Ellipse/Spline entity) - a separate, larger piece of work, out of scope
/// for this fix.
SketchGeometry3D sketchGeometry3DFrom({
  required SketchPlaneBasis basis,
  required List<PointDto> points,
  required List<LineDto> lines,
  required List<CircleDto> circles,
  List<ArcDto> arcs = const [],
  List<EllipseDto> ellipses = const [],
  List<EllipseArcDto> ellipseArcs = const [],
  List<SplineDto> splines = const [],
  List<TextDto> texts = const [],
  // 3D-viewport Text tool round: already-absolute (anchor + rotation
  // baked in - see [TextContourDto]'s own doc comment), sketch-local
  // contours per Text id - this function has no OCCT/font access of its
  // own, so unlike every other entity here (built purely from
  // [points]/[lines]/etc.), the actual glyph shape has to be resolved by
  // the caller (either `SketchController.textAbsoluteContours` for the
  // actively-edited Sketch, or a direct `GET .../texts/{id}/preview` call
  // for a read-only reference Sketch - see `sketch_screen.dart`'s
  // `_textContoursFrom`/`part_screen.dart`'s own equivalent) and handed
  // in here already resolved. A Text id missing from this map (a preview
  // fetch still in flight, or one that failed) simply contributes no
  // loops - same "silently draw nothing yet, not an error" tolerance
  // [_pointDtosFrom]'s own callers already extend to a missing Point.
  Map<String, List<TextContourDto>> textContours = const {},
  // Each Text's box corners in sketch space, as `TextPreviewDto.box`; only the selected one's is drawn.
  Map<String, List<(double, double)>> textBoxes = const {},
  // §2.3: mirrors `sketch_canvas.dart`'s own "only the currently selected
  // Text gets a bounding box/handles" gate - see [textHandleLines]'s own
  // doc comment.
  String? selectedTextId,
  Set<String> hiddenPointIds = const <String>{},
  String? originPointId,
}) {
  final pointsById = {for (final p in points) p.id: p};
  final constructionIds = <String>{};

  final lineSegments = <(vm.Vector3, vm.Vector3)>[];
  final lineIds = <String>[];
  for (final line in lines) {
    final start = pointsById[line.startPointId];
    final end = pointsById[line.endPointId];
    if (start == null || end == null) continue;
    lineSegments.add((
      sketchPointToWorld(basis, start.x, start.y),
      sketchPointToWorld(basis, end.x, end.y),
    ));
    lineIds.add(line.id);
    if (line.construction) constructionIds.add(line.id);
  }

  final worldPoints = [for (final p in points) sketchPointToWorld(basis, p.x, p.y)];
  final pointIds = [for (final p in points) p.id];

  final circlePolygons = <List<vm.Vector3>>[];
  final circleIds = <String>[];
  for (final circle in circles) {
    final center = pointsById[circle.centerPointId];
    if (center == null) continue;
    final polygon = <vm.Vector3>[];
    for (var i = 0; i <= circleSegments3D; i++) {
      final angle = 2 * math.pi * i / circleSegments3D;
      final x = center.x + circle.radius * math.cos(angle);
      final y = center.y + circle.radius * math.sin(angle);
      polygon.add(sketchPointToWorld(basis, x, y));
    }
    circlePolygons.add(polygon);
    circleIds.add(circle.id);
    if (circle.construction) constructionIds.add(circle.id);
  }

  // Bug fix: Arc/Ellipse/Spline previously had no 3D representation at all
  // - see this function's own doc comment.
  final arcPolylines = <List<vm.Vector3>>[];
  final arcIds = <String>[];
  for (final arc in arcs) {
    final center = pointsById[arc.centerPointId];
    final start = pointsById[arc.startPointId];
    final end = pointsById[arc.endPointId];
    if (center == null || start == null || end == null) continue;
    // Same CCW-from-start-to-end convention as `sketch_canvas.dart`'s own
    // `_arcScreenAngles`/`angleWithinArcSweep` (see the latter's own doc
    // comment) - the only difference is this operates in local sketch (x,
    // y) coordinates directly, with no screen-space Y-flip to undo.
    final startAngle = math.atan2(start.y - center.y, start.x - center.x);
    final endAngle = math.atan2(end.y - center.y, end.x - center.x);
    final sweep = _normalizeAngle(endAngle - startAngle);
    final polyline = <vm.Vector3>[];
    for (var i = 0; i <= arcSegments3D; i++) {
      final angle = startAngle + sweep * i / arcSegments3D;
      final x = center.x + arc.radius * math.cos(angle);
      final y = center.y + arc.radius * math.sin(angle);
      polyline.add(sketchPointToWorld(basis, x, y));
    }
    arcPolylines.add(polyline);
    arcIds.add(arc.id);
    if (arc.construction) constructionIds.add(arc.id);
  }

  final ellipsePolygons = <List<vm.Vector3>>[];
  final ellipseIds = <String>[];
  for (final ellipse in ellipses) {
    final center = pointsById[ellipse.centerPointId];
    if (center == null) continue;
    final majorRadius = ellipse.majorRadius;
    final minorRadius = ellipse.minorRadius;
    final cosR = math.cos(ellipse.rotation);
    final sinR = math.sin(ellipse.rotation);
    final polygon = <vm.Vector3>[];
    for (var i = 0; i <= circleSegments3D; i++) {
      final t = 2 * math.pi * i / circleSegments3D;
      final localX = majorRadius * math.cos(t);
      final localY = minorRadius * math.sin(t);
      final x = center.x + localX * cosR - localY * sinR;
      final y = center.y + localX * sinR + localY * cosR;
      polygon.add(sketchPointToWorld(basis, x, y));
    }
    ellipsePolygons.add(polygon);
    ellipseIds.add(ellipse.id);
    if (ellipse.construction) constructionIds.add(ellipse.id);
  }

  // EllipseArc: [arcPolylines]'s open-sweep shape, laid onto [ellipsePolygons]'s
  // rotated-axis math - the ellipse's own parametric angle (0 at the major
  // axis, CCW; matches the backend's `EllipseArc.local_angle` and
  // `SketchController._ellipseParametricAngle`), not a plain polar `atan2`,
  // for the same reason [_ellipseParametricAngle]'s own doc comment gives:
  // off the 4 axis points, the two differ.
  final ellipseArcPolylines = <List<vm.Vector3>>[];
  final ellipseArcIds = <String>[];
  for (final ellipseArc in ellipseArcs) {
    final center = pointsById[ellipseArc.centerPointId];
    final start = pointsById[ellipseArc.startPointId];
    final end = pointsById[ellipseArc.endPointId];
    if (center == null || start == null || end == null) continue;
    final majorRadius = ellipseArc.majorRadius;
    final minorRadius = ellipseArc.minorRadius;
    if (majorRadius <= 0 || minorRadius <= 0) continue;
    final cosR = math.cos(ellipseArc.rotation);
    final sinR = math.sin(ellipseArc.rotation);
    double localAngle(PointDto p) {
      final dx = p.x - center.x, dy = p.y - center.y;
      final u = dx * cosR + dy * sinR;
      final v = -dx * sinR + dy * cosR;
      return math.atan2(v / minorRadius, u / majorRadius);
    }

    final startAngle = localAngle(start);
    final endAngle = localAngle(end);
    final sweep = _normalizeAngle(endAngle - startAngle);
    final polyline = <vm.Vector3>[];
    for (var i = 0; i <= arcSegments3D; i++) {
      final t = startAngle + sweep * i / arcSegments3D;
      final localX = majorRadius * math.cos(t);
      final localY = minorRadius * math.sin(t);
      final x = center.x + localX * cosR - localY * sinR;
      final y = center.y + localX * sinR + localY * cosR;
      polyline.add(sketchPointToWorld(basis, x, y));
    }
    ellipseArcPolylines.add(polyline);
    ellipseArcIds.add(ellipseArc.id);
    if (ellipseArc.construction) constructionIds.add(ellipseArc.id);
  }

  final splinePolylines = <List<vm.Vector3>>[];
  final splineIds = <String>[];
  for (final spline in splines) {
    final polyline = <vm.Vector3>[];
    var complete = true;
    for (var i = 0; i < spline.throughPointIds.length - 1; i++) {
      final p0 = pointsById[spline.throughPointIds[i]];
      final p1 = pointsById[spline.controlPointIds[2 * i]];
      final p2 = pointsById[spline.controlPointIds[2 * i + 1]];
      final p3 = pointsById[spline.throughPointIds[i + 1]];
      if (p0 == null || p1 == null || p2 == null || p3 == null) {
        complete = false;
        break;
      }
      final startStep = i == 0 ? 0 : 1; // Shares its start point with the previous segment's end.
      for (var step = startStep; step <= splineSegmentSteps3D; step++) {
        final t = step / splineSegmentSteps3D;
        final mt = 1 - t;
        final x = mt * mt * mt * p0.x +
            3 * mt * mt * t * p1.x +
            3 * mt * t * t * p2.x +
            t * t * t * p3.x;
        final y = mt * mt * mt * p0.y +
            3 * mt * mt * t * p1.y +
            3 * mt * t * t * p2.y +
            t * t * t * p3.y;
        polyline.add(sketchPointToWorld(basis, x, y));
      }
    }
    if (!complete || polyline.isEmpty) continue;
    splinePolylines.add(polyline);
    splineIds.add(spline.id);
    if (spline.construction) constructionIds.add(spline.id);
  }

  // 3D-viewport Text tool round - see this function's own [textContours]
  // parameter doc comment for why these arrive pre-resolved rather than
  // being derived from [points] the way every other entity above is.
  final textPolygons = <List<vm.Vector3>>[];
  final textIds = <String>[];
  for (final text in texts) {
    final contours = textContours[text.id];
    if (contours == null) continue;
    for (final contour in contours) {
      void addLoop(List<(double, double)> loop) {
        if (loop.isEmpty) return;
        final worldLoop = [for (final p in loop) sketchPointToWorld(basis, p.$1, p.$2)];
        // Explicitly closes the loop (repeats the first vertex as the
        // last) - unlike [circlePolygons]'s own generation loop above,
        // this data comes from already-tessellated server-side wires
        // with no such implicit repeat, and [PolylineGeometry] is a
        // plain line strip with no separate "close the path" concept.
        worldLoop.add(worldLoop.first);
        textPolygons.add(worldLoop);
        textIds.add(text.id);
      }

      addLoop(contour.outer);
      for (final hole in contour.holes) {
        addLoop(hole);
      }
    }
    if (text.construction) constructionIds.add(text.id);
  }

  // §2.3's own bounding-box/handle overlay - see [textHandleLines]'s own
  // doc comment for why this only ever considers [selectedTextId].
  final textHandleLines = <(vm.Vector3, vm.Vector3)>[];
  final textHandleMarkers = <vm.Vector3>[];
  final box = selectedTextId == null ? null : textBoxes[selectedTextId];
  if (box != null && box.length == 4) {
    // Turned with the text: bottom left, bottom right, top right, top left as it reads.
    final [bottomLeft, bottomRight, topRight, topLeft] = [for (final p in box) sketchPointToWorld(basis, p.$1, p.$2)];
    textHandleLines.addAll([
      (topLeft, topRight),
      (topRight, bottomRight),
      (bottomRight, bottomLeft),
      (bottomLeft, topLeft),
      ((topLeft + bottomLeft) * 0.5, (topRight + bottomRight) * 0.5),
      ((topLeft + topRight) * 0.5, (bottomLeft + bottomRight) * 0.5),
    ]);
    textHandleMarkers.addAll([(bottomLeft + topRight) * 0.5, topRight]);
  }

  return SketchGeometry3D(
    lineSegments: lineSegments,
    lineIds: lineIds,
    points: worldPoints,
    pointIds: pointIds,
    circlePolygons: circlePolygons,
    circleIds: circleIds,
    arcPolylines: arcPolylines,
    arcIds: arcIds,
    ellipsePolygons: ellipsePolygons,
    ellipseIds: ellipseIds,
    ellipseArcPolylines: ellipseArcPolylines,
    ellipseArcIds: ellipseArcIds,
    splinePolylines: splinePolylines,
    splineIds: splineIds,
    textPolygons: textPolygons,
    textIds: textIds,
    textHandleLines: textHandleLines,
    textHandleMarkers: textHandleMarkers,
    constructionIds: constructionIds,
    hiddenPointIds: hiddenPointIds,
    originPointId: originPointId,
  );
}

/// Normalizes [angle] (radians) into `[0, 2*pi)` - a local copy of
/// `sketch_controller.dart`'s `normalizeSketchAngle` (that file isn't
/// importable here without pulling the whole 2D sketch controller into the
/// 3D viewport's dependency graph, and this is a two-line pure function).
double _normalizeAngle(double angle) {
  const twoPi = 2 * math.pi;
  final wrapped = angle % twoPi;
  return wrapped < 0 ? wrapped + twoPi : wrapped;
}

/// Neutral (non-axis-tinted) color for rendered Sketch geometry, fully
/// opaque - deliberately distinct from the reference planes' tints so a
/// Sketch's real Lines/Circles always read clearly against its plane.
final vm.Vector4 sketchLineColor = vm.Vector4(0.85, 0.85, 0.85, 1.0);
// P19 on-device feedback: thinner than the original 2.0/8.0 - both read as
// too thick once real geometry (not just the grid/plane backdrop) was
// visible to compare against. Later on-device feedback ("make sketch
// lines more visible, increase the thickness slightly") nudged this back
// up a bit from that pass's `1.2`.
const double sketchLineWidth = 1.5;

/// Colour of the thin dark edge drawn under every sketch line. [sketchLineColor] is a light grey so it reads on the
/// dark default background, but on a light or see-through body it has almost no contrast, and no single colour reads
/// on both. A light line with a dark edge reads on either (the same trick map labels use).
final vm.Vector4 sketchOutlineColor = vm.Vector4(0.08, 0.08, 0.08, 1.0);

/// How far, in screen pixels, the dark edge sticks out on each side of a sketch line (was 1.25, narrowed on the owner's say-so) (`PolylineGeometry` widths are
/// screen pixels by default, `PolylineWidthMode.screenPixels`). The outline is drawn this much wider on both sides.
const double sketchOutlinePixels = 0.75;

/// One sketch polyline primitive, described as plain data so the core and outline primitives are built from the same
/// list and cannot drift apart, and so tests can check them without a GPU. [cap] null means `PolylineGeometry`'s own
/// default cap.
class SketchLineSpec {
  final List<vm.Vector3> points;
  final double width;
  final PolylineCap? cap;
  final vm.Vector4 color;

  const SketchLineSpec({required this.points, required this.width, this.cap, required this.color});

  /// The dark outline twin of this primitive: same points and cap, [sketchOutlinePixels] wider on each side.
  SketchLineSpec outlined() => SketchLineSpec(
        points: points,
        width: width + 2 * sketchOutlinePixels,
        cap: cap,
        color: sketchOutlineColor,
      );
}

/// The outline twin of every spec in [specs], in the same order (so the two lists are always the same length).
List<SketchLineSpec> sketchOutlineSpecsFor(List<SketchLineSpec> specs) => [for (final s in specs) s.outlined()];

/// P19 on-device feedback: deliberately its own constant, not
/// [kVertexMarkerWidth] (`mesh_geometry.dart`'s shared default) - that
/// constant also sizes Selection mode's own selected-vertex highlight
/// markers ([buildVertexMarkersNode] call sites in `part_viewport.dart`),
/// which weren't part of this feedback and shouldn't shrink alongside a
/// Sketch's own drawn points. On-device feedback ("Points should be
/// visible with a diameter slightly larger than the sketch line width"):
/// derived from [sketchLineWidth] - earlier passes (1.3x, then 2.2x, then a
/// bare 9.0 while root-causing a real *invisibility* bug, see
/// [buildSketchGeometryNode]'s own doc comment on the round-cap culling fix)
/// kept getting bumped chasing what turned out to be a separate,
/// now-fixed rendering bug, not an actual sizing problem - once markers
/// were genuinely rendering again, on-device feedback was that 9.0 read as
/// oversized, then settled at 1.5x; later on-device feedback asked for
/// markers 3x line thickness instead.
const double sketchPointMarkerWidth = sketchLineWidth * 3.0;

/// P23 (2D-sketcher feature parity): green, mirrors `sketch_canvas.dart`'s
/// own `_fullyConstrainedColor` (`0xFF2E7D32`) - an entity whose defining
/// Points are all fully constrained (see [SketchController.isEntityFullyConstrained]).
final vm.Vector4 sketchFullyConstrainedColor = vm.Vector4(0.180, 0.490, 0.196, 1.0);

/// P23: red, mirrors `sketch_canvas.dart`'s own `_overConstrainedColor`
/// (`0xFFB71C1C`) - an entity implicated by a solver failure or a degenerate Constraint pair (see
/// [SketchController.isPointForcedOverConstrained]).
final vm.Vector4 sketchOverConstrainedColor = vm.Vector4(0.718, 0.109, 0.109, 1.0);

/// P23: blue, mirrors `sketch_canvas.dart`'s own `_constructionColor`
/// (`0xFF4A90D9`) - a Line/Circle/Arc/Ellipse/Spline flagged `construction`
/// (reference geometry only, never sent to Extrude/other Features).
final vm.Vector4 sketchConstructionColor = vm.Vector4(0.290, 0.565, 0.851, 1.0);

/// P24 (2D-sketcher feature parity): orangeAccent, mirrors
/// `sketch_canvas.dart`'s own `_grabbedColor` - the Point/Line currently
/// grabbed by [SketchController.draggingPointId]/[draggingLineId]. Highest
/// priority in `sketch_screen.dart`'s own `_embeddedSketchEntityColors`
/// (same as 2D's own priority chain), since a grabbed entity is actively
/// being manipulated right now.
final vm.Vector4 sketchGrabbedColor = vm.Vector4(1.0, 0.671, 0.251, 1.0);

/// Reference-identity overhaul (`docs/reference-identity-design.md`): a reference Point (and the Lines / Arcs / Circles that end on it) whose Body corner is
/// lost (red, same hue as the lost-reference banner) or was re-bound on weaker evidence ("potentially moved", orange).
final vm.Vector4 sketchLostReferenceColor = vm.Vector4(0.827, 0.184, 0.184, 1.0);
final vm.Vector4 sketchMovedReferenceColor = vm.Vector4(0.961, 0.486, 0.0, 1.0);

/// P26 (on-device feedback: "make construction lines dashed"): world-space
/// dash/gap length for construction geometry - mirrors `sketch_canvas.dart`'s
/// own dashed-stroke look, but at a fixed *sketch-unit* cadence rather than
/// that painter's fixed *screen-pixel* one (`_drawDashedLine`/
/// `_drawDashedCircle`/etc.) - committed 3D geometry has no meaningful
/// "screen pixel" scale of its own (camera distance varies continuously),
/// so a world-space dash length is the only cadence that stays a genuine
/// dash regardless of zoom.
const double sketchConstructionDashLength = 0.6;
const double sketchConstructionGapLength = 0.4;

/// P27 safety net: a hard ceiling on how many dash primitives a single
/// entity's [dashedSegments] call ever produces, regardless of its actual
/// world-space length - guards against an unexpectedly large piece of
/// construction geometry (or any future change to this cadence) turning
/// into hundreds of tiny [PolylineGeometry] primitives created
/// synchronously on the main isolate, which - independent of whatever
/// else was involved in the on-device "Rectangle placement froze/crashed"
/// report - is exactly the shape of thing worth bounding defensively.
const int sketchConstructionMaxDashes = 120;

/// Walks [polyline] (a connected chain of straight segments - two points
/// for a Line, many for a tessellated Circle/Arc/Ellipse/Spline) and
/// returns only the "on" pieces of a dash pattern along its own cumulative
/// arc length, each as its own `(start, end)` segment ready for its own
/// [PolylineGeometry] primitive - there's no dashed-stroke primitive here,
/// so each dash is its own tiny polyline, the same "just build more,
/// shorter primitives" approach [buildSketchGridNode]'s own fade already
/// uses. Pure/testable - [buildSketchGeometryNode] is its GPU-facing
/// caller. Scales [dashLength]/[gapLength] up together (preserving their
/// ratio, so the dash-to-gap look stays the same, just coarser) whenever
/// the naive dash count would exceed [sketchConstructionMaxDashes].
///
/// Bug fix (on-device: "crashing when trying to create a construction
/// line" - confirmed via ANR trace as a genuine main-thread hang, right
/// where this function was introduced): an earlier version of this walked
/// each segment with a `while (traveled < segmentLength)` loop advancing by
/// `step = min(remainingInPhase, segmentLength - traveled)`, where
/// `remainingInPhase` came from `distanceIntoPattern % period`. Floating-
/// point rounding in that repeated modulo can, for some inputs, land
/// `phase` exactly on a dash/gap boundary such that `remainingInPhase`
/// rounds to precisely `0.0` - `step` then stays `0.0` forever (neither
/// `traveled` nor `distanceIntoPattern` ever advances, so the *next*
/// iteration recomputes the exact same `phase`/`step` again), an infinite
/// loop with no escape once triggered. Rewritten to walk dash boundaries by
/// integer index instead (`dashIndex * period`, `dashIndex` incrementing by
/// exactly `1` every iteration) - provably terminates after a bounded
/// number of iterations regardless of floating-point rounding, since
/// nothing here depends on a computed remainder ever being nonzero.
List<(vm.Vector3, vm.Vector3)> dashedSegments(
  List<vm.Vector3> polyline, {
  double dashLength = sketchConstructionDashLength,
  double gapLength = sketchConstructionGapLength,
}) {
  var totalLength = 0.0;
  for (var i = 0; i < polyline.length - 1; i++) {
    totalLength += (polyline[i + 1] - polyline[i]).length;
  }
  final naivePeriod = dashLength + gapLength;
  if (naivePeriod > 1e-9 && totalLength / naivePeriod > sketchConstructionMaxDashes) {
    final scale = (totalLength / naivePeriod) / sketchConstructionMaxDashes;
    dashLength *= scale;
    gapLength *= scale;
  }

  final period = dashLength + gapLength;
  if (period < 1e-9) return const [];

  final result = <(vm.Vector3, vm.Vector3)>[];
  var distanceIntoPattern = 0.0;
  for (var i = 0; i < polyline.length - 1; i++) {
    final segmentStart = polyline[i];
    final segmentEnd = polyline[i + 1];
    final segmentLength = (segmentEnd - segmentStart).length;
    if (segmentLength < 1e-9) continue;
    final direction = (segmentEnd - segmentStart) / segmentLength;
    final segmentEndDistance = distanceIntoPattern + segmentLength;

    var dashIndex = (distanceIntoPattern / period).floor();
    while (dashIndex * period < segmentEndDistance) {
      final dashStart = math.max(distanceIntoPattern, dashIndex * period);
      final dashEnd = math.min(segmentEndDistance, dashIndex * period + dashLength);
      if (dashEnd > dashStart) {
        result.add((
          segmentStart + direction * (dashStart - distanceIntoPattern),
          segmentStart + direction * (dashEnd - distanceIntoPattern),
        ));
      }
      dashIndex++;
    }
    distanceIntoPattern = segmentEndDistance;
  }
  return result;
}

/// The pure description of every polyline primitive [buildSketchGeometryNode] builds for [geometry]: entity outlines
/// (dashed when construction), the text handle lines and markers, and Point markers. [buildSketchGeometryNode] builds
/// the core primitives and their dark outline twins from this one list. No GPU is involved, so tests can reach it.
List<SketchLineSpec> sketchLineSpecsFor(SketchGeometry3D geometry, {Map<String, vm.Vector4>? entityColors}) {
  vm.Vector4 colorFor(String id) => entityColors?[id] ?? sketchLineColor;


  // P26: [id]'s outline as one or more [MeshPrimitive]s - a single solid
  // polyline normally, or a run of short dash primitives (all sharing the
  // same material) when [id] is in [SketchGeometry3D.constructionIds].
  Iterable<SketchLineSpec> outlinePrimitivesFor(String id, List<vm.Vector3> polyline) sync* {
    final color = colorFor(id);
    if (!geometry.constructionIds.contains(id)) {
      yield SketchLineSpec(points: polyline, width: sketchLineWidth, color: color);
      return;
    }
    for (final dash in dashedSegments(polyline)) {
      yield SketchLineSpec(points: [dash.$1, dash.$2], width: sketchLineWidth, color: color);
    }
  }

  final specs = <SketchLineSpec>[
    for (var i = 0; i < geometry.lineSegments.length; i++)
      ...outlinePrimitivesFor(
        geometry.lineIds[i],
        geometry.lineCurves[geometry.lineIds[i]] ?? [geometry.lineSegments[i].$1, geometry.lineSegments[i].$2],
      ),
    for (var i = 0; i < geometry.circlePolygons.length; i++)
      ...outlinePrimitivesFor(geometry.circleIds[i], geometry.circlePolygons[i]),
    for (var i = 0; i < geometry.arcPolylines.length; i++)
      ...outlinePrimitivesFor(geometry.arcIds[i], geometry.arcPolylines[i]),
    for (var i = 0; i < geometry.ellipsePolygons.length; i++)
      ...outlinePrimitivesFor(geometry.ellipseIds[i], geometry.ellipsePolygons[i]),
    for (var i = 0; i < geometry.ellipseArcPolylines.length; i++)
      ...outlinePrimitivesFor(geometry.ellipseArcIds[i], geometry.ellipseArcPolylines[i]),
    for (var i = 0; i < geometry.splinePolylines.length; i++)
      ...outlinePrimitivesFor(geometry.splineIds[i], geometry.splinePolylines[i]),
    // 3D-viewport Text tool round: outline-only, same as every other
    // curved entity above - no fill/hole triangulation needed here (see
    // [SketchGeometry3D.textPolygons]'s own doc comment for why holes are
    // just their own loop rather than something a Face/fill primitive
    // needs). Matches the flat 2D canvas's own outline stroke around a
    // Text's fill (`sketch_canvas.dart` fills *and* strokes each contour);
    // the fill itself is deliberately not reproduced in 3D, consistent
    // with every other Sketch entity here never being filled in this view.
    for (var i = 0; i < geometry.textPolygons.length; i++)
      ...outlinePrimitivesFor(geometry.textIds[i], geometry.textPolygons[i]),
    // §2.3's own bounding-box/center-line overlay - always dashed (see
    // [SketchGeometry3D.textHandleLines]'s own doc comment for why this
    // never consults [constructionIds] the way [outlinePrimitivesFor]
    // does), using a dedicated construction-style material distinct from
    // [outlineMaterialFor] (there's no owning entity id to key a color
    // lookup off - this isn't a real sketch entity).
    for (final line in geometry.textHandleLines)
      for (final dash in dashedSegments([line.$1, line.$2]))
        SketchLineSpec(points: [dash.$1, dash.$2], width: sketchLineWidth, color: sketchConstructionColor),
    // The two handle markers themselves (center, then corner - see
    // [SketchGeometry3D.textHandleMarkers]'s own doc comment) - same
    // round-cap disk primitive [vertexMarkerSegments] already builds for
    // every ordinary Point marker below, just in a distinct color so they
    // read as a different affordance.
    for (final marker in geometry.textHandleMarkers)
      for (final segment in vertexMarkerSegments([marker]))
        SketchLineSpec(
          points: [segment.$1, segment.$2],
          width: sketchPointMarkerWidth,
          cap: PolylineCap.round,
          color: sketchIndicatorAnchorColor,
        ),
    for (var i = 0; i < geometry.points.length; i++)
      if (!geometry.hiddenPointIds.contains(geometry.pointIds[i]) &&
          geometry.pointIds[i] != geometry.originPointId)
        for (final segment in vertexMarkerSegments([geometry.points[i]]))
          SketchLineSpec(
            points: [segment.$1, segment.$2],
            width: sketchPointMarkerWidth,
            cap: PolylineCap.round,
            color: colorFor(geometry.pointIds[i]),
          ),
  ];
  return specs;
}

/// Builds the [Node] rendering one Feature's [geometry] - one
/// [MeshPrimitive] per Line segment, Circle/Arc/Ellipse/Spline outline, and
/// Point marker, combined into a single [Mesh] so they share one
/// [Node]/transform and so a
/// single per-frame primitive scan (see `PartViewport`'s `_ScenePainter`)
/// reaches every `PolylineGeometry` needing `updateForCamera`.
///
/// Point markers reuse [vertexMarkerSegments]' "near-zero segment + round
/// cap" trick (see `mesh_geometry.dart`) rather than calling
/// [buildVertexMarkersNode] directly, so they stay [MeshPrimitive]s of this
/// same [Node]/[Mesh] instead of a second Node.
///
/// P23 (2D-sketcher feature parity): [entityColors], keyed by
/// [SketchGeometry3D]'s own id arrays (`lineIds`/`circleIds`/`arcIds`/
/// `ellipseIds`/`splineIds`/`pointIds`), overrides [sketchLineColor] per
/// entity - the constraint-status colour coding `sketch_canvas.dart` has
/// always had (green/red/blue/grey by solve state), ported here as data the
/// caller (`sketch_screen.dart`, which alone has `SketchController` access)
/// computes ahead of time, same "inject as data, keep this file
/// controller-agnostic" pattern every other callback/map in `viewport3d`
/// already uses. Null (the default) keeps every entity at the flat
/// [sketchLineColor] this function always used before P23 - `part_screen.dart`'s
/// own call site (rendering a Part's Sketches as fixed, non-editing
/// context) deliberately leaves this unset, since constraint-status colour
/// coding is only meaningful while a Sketch is the thing actively being
/// edited.
///
/// GPU-bound (`PolylineGeometry`'s own underlying updatable `MeshGeometry`),
/// so - like [buildReferencePlaneNode] - this cannot be exercised in a
/// headless `flutter test` run. [sketchGeometry3DFrom] above is the pure,
/// testable counterpart for the coordinate-mapping/geometry-layout logic.
///
/// [geometry.originPointId] (if set) never gets a marker here at all - see
/// that field's own doc comment: on-device feedback found a 3D-embedded
/// marker built from real (world-space) geometry couldn't be pixel-matched
/// to a point's own constant-screen-size dot at every zoom level
/// simultaneously, however it was drawn. The origin now gets a genuinely
/// constant-size marker instead, via a plain screen-space overlay -
/// `PartViewport`'s own `_OriginMarkerPainter`, mirroring how its
/// `_CursorCrosshairPainter` already solves the exact same "must look the
/// same at every zoom level" problem for the draw/select cursor.
Node buildSketchGeometryNode(
  String featureId,
  SketchGeometry3D geometry, {
  Map<String, vm.Vector4>? entityColors,
  bool? outline,
}) {
  // Bug fix round 4 (on-device feedback, with screenshots: a Sketch on the
  // exact plane of an opaque Body's face was still completely invisible
  // against it - "let's try sketches always render on top regardless").
  // Rounds 1-3 (see git history) tried, in turn: a small towards-camera
  // vertex bias (round 1 - too small to beat a Body face whole millimetres
  // closer to the camera, the actual common shape of this bug); switching
  // to [AlphaMode.blend] on the theory that this `flutter_scene` build's
  // translucent pass doesn't reliably depth-test against the opaque buffer
  // (round 2, extended to Point markers in round 3) - a theory
  // `mesh_geometry.dart`'s own [buildMeshEdgesNode]/[buildHighlightFacesNode]
  // doc comments record from independent on-device testing elsewhere in
  // this file, but the round-2/3 screenshots directly disprove it for
  // Sketch entities specifically: blend mode's depth test evidently *does*
  // reliably respect an opaque Body's depth here, so a Sketch coplanar
  // with (or behind) one still lost outright.
  //
  // [_SketchMaterial] below is the actual, guaranteed fix: it overrides
  // [Material.bind] to force [gpu.CompareFunction.always] on the render
  // pass right before its own primitive draws - the depth *test* Body
  // faces would otherwise win is skipped entirely for Sketch geometry, so
  // it always draws regardless of what's already in the depth buffer,
  // with no dependency on any particular GPU's depth-test behavior for
  // translucent draws. Still [AlphaMode.blend] (the translucent pass,
  // which runs in its own pass *after* every opaque Body draw has already
  // completed - see `scene_encoder.dart`'s own `flush()` - so this can
  // never make a Sketch draw *before*, and so get incorrectly painted
  // over by, a Body's own opaque draw) - depth *write* stays off for that
  // whole pass regardless (`flush()`'s own `setDepthWriteEnable(false)`,
  // untouched here), so this doesn't perturb the opaque depth buffer real
  // Body-vs-Body occlusion still depends on. `always` is deliberately not
  // reset afterwards (there is no post-draw hook - [Material.bind] runs
  // once, immediately before its own primitive's draw call, and nothing
  // else in this pass currently needs a real depth test of its own: every
  // other translucent draw in this app - the sketch plane surface/grid,
  // draw-ghost previews, indicator markers - already wants this identical
  // "always visible while editing" treatment, and a live feature-preview
  // overlay mesh drawing over another Body it normally wouldn't is a rare,
  // cosmetic-only edge case, not a functional regression).
  //
  // No vertex bias needed for any of this - every position below is
  // exactly what [sketchGeometry3DFrom] computed, unperturbed (round 1's
  // bias is also the prime suspect behind a since-fixed on-device report
  // of some sub-mm lines disappearing at extreme zoom).
  //
  // [AlwaysOnTopMaterial] (`mesh_geometry.dart`) also folds in round 3's
  // cull-mode fix (Point/text-handle round-cap disk markers otherwise get
  // silently culled under [AlphaMode.blend] - see that class's own doc
  // comment for the full story, including why
  // `package:flutter_scene/src/gpu/gpu.dart`, not
  // `package:flutter_gpu/gpu.dart` directly, is what makes this
  // analyzer-clean) - harmless to apply uniformly to every entity here now,
  // not just round-cap disks, since ordinary line-strip triangles have no
  // real "back" to hide either way.
  UnlitMaterial materialFor(vm.Vector4 color) => AlwaysOnTopMaterial()
    ..alphaMode = AlphaMode.blend
    ..baseColorFactor = color;

  final specs = sketchLineSpecsFor(geometry, entityColors: entityColors);
  MeshPrimitive primitiveFor(SketchLineSpec spec) => MeshPrimitive(
        spec.cap == null
            ? PolylineGeometry(spec.points, width: spec.width)
            : PolylineGeometry(spec.points, width: spec.width, cap: spec.cap!),
        materialFor(spec.color),
      );

  final node = Node(
    name: 'sketch-$featureId',
    mesh: Mesh.primitives(primitives: [for (final spec in specs) primitiveFor(spec)]),
  );
  if (outline ?? ViewPreferences.sketchLineOutline) {
    // One child node for every outline primitive, drawn first (renderOrder -1) - see [sketchOutlineColor].
    node.add(
      Node(
        name: 'sketch-$featureId-outline',
        mesh: Mesh.primitives(primitives: [for (final spec in sketchOutlineSpecsFor(specs)) primitiveFor(spec)]),
      )..renderOrder = -1,
    );
  }
  return node;
}

/// Sketcher restructure Phase 2 follow-up (P8/P9): side length of the active
/// Sketch's own rendered plane surface and grid while embedded-sketching -
/// matches [referencePlaneSize] so both line up visually with each other and
/// with the (hidden, while embedded-sketching) fixed reference planes'
/// established sizing.
const double sketchPlaneSurfaceSize = referencePlaneSize;
const double _sketchPlaneSurfaceHalfSize = sketchPlaneSurfaceSize / 2;

/// P8/P9: the actual Sketch's own drawn Points/Lines (see
/// [sketchGeometry3DFrom]) sit exactly on [basis]'s own plane, at zero
/// offset - so does [hitTestSketchPlane]'s own ray target. Rendering the new
/// surface/grid at that same exact depth risks z-fighting against them (two
/// coplanar surfaces with no defined draw-order winner), and against each
/// other. Both push back a hair along `-basis.normal` - the surface further
/// back than the grid.
///
/// On-device feedback: the grid rendered *behind* the surface despite this.
/// Root cause, confirmed by reading `flutter_scene`'s own
/// `SceneEncoder._depthOf` (not assumed): the translucent pass depth-sorts
/// by `worldTransform.getTranslation()` - a [Node]'s own transform origin,
/// not its actual mesh vertices. The previous version left every [Node]
/// here at the identity transform and baked world-space (including the
/// epsilon) straight into vertex positions - so every primitive's sort key
/// was `(0,0,0).distanceTo(camera)`, tied with each other and with real
/// Sketch geometry (`buildSketchGeometryNode` has the same identity-Node
/// shape), regardless of where the geometry actually was. Fixed by moving
/// *all* of a Node's position (both `basis.origin` and the small render
/// epsilon) into its own `localTransform`, and building vertex positions
/// relative to that origin instead (see [_sketchPlaneNodeTransform] and its
/// callers) - the depth-sort key now genuinely reflects each Node's real
/// position, camera-side-independent (a true "back to front from the
/// camera" distance, not a fixed-axis offset).
///
/// Bug fix ("drawing on a face: can't see the grid or the origin pickup, and sketch lines and the shaded fill pop in and
/// out - the body looked like it was obscuring"; orthographic, on a long part's end face): these used to push BACK along
/// `-basis.normal`, with the Sketch's own lines/points/fill at zero offset. Sketching on a Body's face puts the plane
/// exactly ON that face, so the grid and fill ended up a hair INSIDE the body, hidden behind its opaque face, and the
/// lines/origin marker were coplanar with it - which z-fights, differently at every zoom/pan. Everything now sits in
/// FRONT of the plane, on whichever side the camera is (`cameraSide`, +1 when the camera is on the `+normal` side), in
/// the order lines (nearest the camera), then grid, then surface fill, then the body face itself. The step between
/// layers is far above one depth-buffer step for an orthographic camera (`far / 2^24`, well under 0.001 mm even for a
/// 1 m part), which the old 0.015 mm gaps were not guaranteed to be.
const double _sketchPlaneSurfaceRenderEpsilon = 0.03;
const double _sketchPlaneGridRenderEpsilon = 0.06;

/// How far the Sketch's own lines/points/fill are lifted toward the camera - see [_sketchPlaneSurfaceRenderEpsilon].
const double kSketchGeometryLift = 0.09;

/// `+1` when [cameraPosition] is on the `+normal` side of [basis]'s plane, else `-1`.
double sketchPlaneCameraSide(SketchPlaneBasis basis, vm.Vector3 cameraPosition) =>
    (cameraPosition - basis.origin).dot(basis.normal) >= 0 ? 1.0 : -1.0;

vm.Matrix4 _sketchPlaneNodeTransform(SketchPlaneBasis basis, double epsilon, double cameraSide) =>
    vm.Matrix4.translation(basis.origin + basis.normal * (epsilon * cameraSide));

/// The four corners of a [halfSize]-radius square in [basis]'s own plane,
/// *relative to* [basis]'s own origin (no `+basis.origin` term) - the
/// origin itself is applied via the consuming [Node]'s own `localTransform`
/// instead (see [_sketchPlaneNodeTransform]'s own doc comment for why).
List<vm.Vector3> _sketchPlaneLocalQuadCorners(SketchPlaneBasis basis, double halfSize) => [
      basis.xAxis * -halfSize + basis.yAxis * -halfSize,
      basis.xAxis * halfSize + basis.yAxis * -halfSize,
      basis.xAxis * halfSize + basis.yAxis * halfSize,
      basis.xAxis * -halfSize + basis.yAxis * halfSize,
    ];

/// A fade profile that stays fully opaque through [solidUntil] of the
/// normalized radius (`0` at centre, `1` at the boundary), then ramps
/// linearly to `0` over the remaining band - on-device feedback: the fade
/// should read as flat/solid through the interior, gradual only in the
/// outer ~20%, not a fade starting from the centre.
double _edgeFadeAlpha(double normalizedDistance, {double solidUntil = 0.8}) {
  if (normalizedDistance <= solidUntil) return 1.0;
  final t = (normalizedDistance - solidUntil) / (1 - solidUntil);
  return 1 - t.clamp(0.0, 1.0);
}

/// P8: [doubleSidedQuadBuffers]'s own double-sided-translucency fix (see its
/// doc comment - `flutter_scene` back-face-culls any translucent material
/// regardless of `doubleSided`), generalized to an arbitrary [basis] instead
/// of one of the three fixed, axis-aligned reference planes - built relative
/// to the basis's own axes (see [_sketchPlaneLocalQuadCorners]) rather than
/// a fixed local-space quad plus a rotation matrix, since a custom plane's
/// basis has no fixed rotation table to key off.
DoubleSidedQuadBuffers doubleSidedSketchPlaneQuadBuffers(SketchPlaneBasis basis, double halfSize) {
  final corners = _sketchPlaneLocalQuadCorners(basis, halfSize);
  final positions = Float32List(8 * 3);
  final normals = Float32List(8 * 3);
  for (var i = 0; i < 4; i++) {
    final p = corners[i];
    final frontBase = i * 3;
    positions[frontBase] = p.x;
    positions[frontBase + 1] = p.y;
    positions[frontBase + 2] = p.z;
    normals[frontBase] = basis.normal.x;
    normals[frontBase + 1] = basis.normal.y;
    normals[frontBase + 2] = basis.normal.z;

    final backBase = (i + 4) * 3;
    positions[backBase] = p.x;
    positions[backBase + 1] = p.y;
    positions[backBase + 2] = p.z;
    normals[backBase] = -basis.normal.x;
    normals[backBase + 1] = -basis.normal.y;
    normals[backBase + 2] = -basis.normal.z;
  }
  return DoubleSidedQuadBuffers(
    positions: positions,
    normals: normals,
    // flutter_scene 0.23 flipped the front-face winding: the pre-0.23 order
    // [0, 2, 1, 0, 3, 2, 4, 5, 6, 4, 6, 7] with each triangle's 2nd and 3rd index
    // swapped (docs/flutter-scene-0.24-and-stable-plan.md, Phase 2 step 6).
    indices: const [0, 1, 2, 0, 2, 3, 4, 6, 5, 4, 7, 6],
  );
}

/// P8: how many concentric squares [buildSketchPlaneSurfaceNode] layers to
/// approximate an edge fade - see that function's own doc comment for why.
const int _sketchPlaneSurfaceFadeSteps = 8;

/// P8: the active Sketch's own plane, rendered as a translucent fill so real
/// Bodies - visible for the first time behind the embedded sketch view - read
/// through it rather than being hidden by an opaque backdrop. On-device
/// feedback: no border (the fixed reference planes' own hard-edged look
/// doesn't suit a surface meant to be seen *through*), and the fill should
/// stay solid through the interior and only fade in the outer ~20% (see
/// [_edgeFadeAlpha]), not fade starting from the centre.
/// `UnlitMaterial.baseColorFactor` has no per-vertex gradient, so this
/// approximates the fade the same way a paper-craft technique would: every
/// layer is sized between 80% and 100% of the full extent (so *every* layer
/// already covers the full `[0, 80%]` interior - that band composites to a
/// constant, near-full alpha - while progressively fewer layers still cover
/// a point as its radius grows past 80%, tapering only that outer band).
Node buildSketchPlaneSurfaceNode(
  SketchPlaneBasis basis, {
  required vm.Vector4 color,
  double halfExtent = _sketchPlaneSurfaceHalfSize,
  double cameraSide = 1.0,
}) {
  final layerAlpha = color.w / _sketchPlaneSurfaceFadeSteps;
  final primitives = <MeshPrimitive>[
    for (var step = 0; step < _sketchPlaneSurfaceFadeSteps; step++)
      () {
        final t = step / (_sketchPlaneSurfaceFadeSteps - 1);
        final halfSize = halfExtent * (0.8 + 0.2 * t);
        final material = NormalDepthUnlitMaterial()
          ..alphaMode = AlphaMode.blend
          ..baseColorFactor = vm.Vector4(color.x, color.y, color.z, layerAlpha);
        final buffers = doubleSidedSketchPlaneQuadBuffers(basis, halfSize);
        final geometry = MeshGeometry.fromArrays(
          positions: buffers.positions,
          normals: buffers.normals,
          indices: buffers.indices,
        );
        return MeshPrimitive(geometry, material);
      }(),
  ];

  return Node(
    name: 'sketch-plane-surface',
    localTransform: _sketchPlaneNodeTransform(basis, _sketchPlaneSurfaceRenderEpsilon, cameraSide),
    mesh: Mesh.primitives(primitives: primitives),
  );
}

/// P9: a fixed, finite grid of lines across [basis]'s own plane - purely a
/// visual aid (not a hit-test target), centred on [basis.origin], spanning
/// `[-extent, extent]` along both local axes at [spacing] intervals.
/// Deliberately fixed/finite rather than camera-following or fading with
/// distance-from-camera - an "infinite grid" look needs either dynamic
/// per-frame regeneration or a shader approach, neither of which exists in
/// this codebase, and is out of scope for this landing (this fades with
/// distance-from-*centre* instead, a fixed property of the geometry itself -
/// see [buildSketchGridNode]). Pure and unit-testable, mirroring
/// [sketchGeometry3DFrom]'s own "pure geometry, no GPU types" split from its
/// GPU-facing counterpart.
List<(vm.Vector3, vm.Vector3)> sketchGridLinesFrom(
  SketchPlaneBasis basis, {
  double spacing = 2.5,
  double extent = _sketchPlaneSurfaceHalfSize,
}) {
  final segments = <(vm.Vector3, vm.Vector3)>[];
  final steps = (extent / spacing).floor();
  for (var i = -steps; i <= steps; i++) {
    final offset = i * spacing;
    segments.add((
      sketchPointToWorld(basis, -extent, offset),
      sketchPointToWorld(basis, extent, offset),
    ));
    segments.add((
      sketchPointToWorld(basis, offset, -extent),
      sketchPointToWorld(basis, offset, extent),
    ));
  }
  return segments;
}

/// Whether [a] and [b] describe the same plane and axes. [SketchPlaneBasis]
/// has no value equality, and callers rebuild it on every build (the sketch
/// screen's `SketchPlaneBasis.oriented`), so `!=` alone would always differ.
bool sameSketchPlaneBasis(SketchPlaneBasis? a, SketchPlaneBasis? b) {
  if (identical(a, b)) return true;
  if (a == null || b == null) return false;
  return a.origin == b.origin && a.xAxis == b.xAxis && a.yAxis == b.yAxis && a.normal == b.normal;
}

/// The sketch grid is a fixed square on the sketch plane, centred on the
/// sketch origin (desktop sketcher feedback 2026-10-28, items 3 and 4). It
/// used to follow the zoom and recentre on the view in cell-sized jumps,
/// which made it stutter while panning; now nothing but a zoom that calls
/// for another [sketchGridSpacingFor] or the sketch outgrowing it rebuilds it.
///
/// Every this many lines there is a stronger one.
const int sketchGridMajorEvery = 10;

/// The grid's smallest half-width: a 100 x 100 mm square. It grows in steps
/// of this to cover the sketch - see [sketchGridHalfExtentFor].
const double sketchGridBaseHalfExtent = 50;

/// Lines are at least this many pixels apart.
const double sketchGridMinPixels = 8;

/// The most lines there are to a side, which limits how fine the grid of a
/// large sketch gets.
const int sketchGridMaxLines = 500;

/// The grid's half-width for a sketch whose geometry includes [points]
/// (world space, on [basis]): the furthest coordinate along either sketch
/// axis, rounded up to a multiple of [sketchGridBaseHalfExtent], and never
/// less than that. Geometry at x = 130 mm gives 150 (a 300 mm square).
double sketchGridHalfExtentFor(SketchPlaneBasis basis, Iterable<vm.Vector3> points) {
  var furthest = 0.0;
  for (final point in points) {
    final (x, y) = worldPointToSketch(basis, point);
    furthest = math.max(furthest, math.max(x.abs(), y.abs()));
  }
  // The small allowance keeps geometry sitting exactly on a step (50 mm)
  // from tipping into the next one through rounding.
  final steps = (furthest / sketchGridBaseHalfExtent - 1e-6).ceil();
  return sketchGridBaseHalfExtent * math.max(1, steps);
}

/// Every drawn vertex of [geometry] (points, line ends, and every curve's
/// tessellation), for sizing the grid around it - see
/// [sketchGridHalfExtentFor].
Iterable<vm.Vector3> sketchGeometryExtentPoints(SketchGeometry3D geometry) sync* {
  yield* geometry.points;
  for (final (start, end) in geometry.lineSegments) {
    yield start;
    yield end;
  }
  for (final polylines in [
    geometry.circlePolygons,
    geometry.arcPolylines,
    geometry.ellipsePolygons,
    geometry.ellipseArcPolylines,
    geometry.splinePolylines,
    geometry.textPolygons,
  ]) {
    for (final polyline in polylines) {
      yield* polyline;
    }
  }
}

/// How far apart the grid's lines are, mm, at a scale of [unitsPerPixel] mm
/// per screen pixel on a grid of [halfExtent]: the smallest of ... 0.5, 1, 2,
/// 5, 10, 20, 50 ... that keeps them [sketchGridMinPixels] apart and no more
/// than [sketchGridMaxLines] to a side. Zoomed far out they come closer: a grid
/// always keeps about ten. [otherwise] goes in its place where the scale is not
/// known.
double sketchGridSpacingFor(double unitsPerPixel, double halfExtent, {required double otherwise}) {
  final known = unitsPerPixel.isFinite && unitsPerPixel > 0;
  final least = (known ? unitsPerPixel * sketchGridMinPixels : otherwise)
      .clamp(2 * halfExtent / sketchGridMaxLines, halfExtent / 5);
  final decade = math.pow(10, (math.log(least) / math.ln10).floor()).toDouble();
  // The allowance keeps a spacing that fits exactly from being passed over through rounding.
  return [1, 2, 5].map((m) => m * decade).firstWhere((s) => s >= least * (1 - 1e-9), orElse: () => 10 * decade);
}

/// The point of the grid's square (half-width [halfExtent]) nearest to
/// [point], which is on the plane.
vm.Vector3 sketchGridNearestPoint(SketchPlaneBasis basis, vm.Vector3 point, double halfExtent) {
  final (x, y) = worldPointToSketch(basis, point);
  return sketchPointToWorld(basis, x.clamp(-halfExtent, halfExtent), y.clamp(-halfExtent, halfExtent));
}

/// The offsets from the centre, in `[-extent, extent]`, of every grid line
/// [spacing] apart, leaving out the multiples of [skipMultiplesOf] (the
/// minor lines skip where a major line already is).
List<double> sketchGridLineOffsets(double spacing, double extent, {double? skipMultiplesOf}) {
  final steps = (extent / spacing + 1e-9).floor();
  final offsets = <double>[];
  for (var i = -steps; i <= steps; i++) {
    final offset = i * spacing;
    if (skipMultiplesOf != null) {
      final ratio = offset / skipMultiplesOf;
      if ((ratio - ratio.roundToDouble()).abs() < 1e-9) continue;
    }
    offsets.add(offset);
  }
  return offsets;
}

/// P9: neutral, subdued grid-line colour and width - deliberately distinct
/// from [sketchLineColor]/[sketchLineWidth] so grid lines read as backdrop
/// structure, never mistaken for actually-drawn Sketch geometry. [sketchGridLineColor]'s
/// own alpha is the *centre* alpha [buildSketchGridNode] fades from.
final vm.Vector4 sketchGridLineColor = vm.Vector4(0.6, 0.6, 0.6, 0.5);
const double sketchGridLineWidth = 1.0;

/// The minor lines' centre alpha, a fraction of [sketchGridLineColor]'s.
const double sketchGridMinorAlphaFactor = 0.4;

/// Every grid line at [offsets] across a square of half-width [extent] on
/// [basis], batched into one polyline: each line is its own run of points,
/// joined to the next by a zero-width connector (the same trick
/// `flutter_scene`'s own dashed polylines use), so the whole set is one draw
/// call instead of one per line. Each point carries the edge-fade alpha
/// ([_edgeFadeAlpha], by Chebyshev distance from the centre, so the whole
/// square's edge fades evenly) times [alpha]; the fade is piecewise linear
/// along a line, with its corners at the points emitted, so the per-vertex
/// colour reproduces it exactly. Lines that would be invisible (the outer
/// edge, fully faded) are left out. Null when nothing is left.
({List<vm.Vector3> points, List<double> widths, List<vm.Vector4> colors})? sketchGridPolyline(
  SketchPlaneBasis basis,
  List<double> offsets, {
  required double extent,
  required double alpha,
  double width = sketchGridLineWidth,
}) {
  final points = <vm.Vector3>[];
  final widths = <double>[];
  final colors = <vm.Vector4>[];
  void emit(vm.Vector3 point, double pointWidth, double pointAlpha) {
    points.add(point);
    widths.add(pointWidth);
    colors.add(vm.Vector4(1, 1, 1, pointAlpha));
  }

  double fadeAt(double along, double across) => _edgeFadeAlpha(math.max(along.abs(), across.abs()) / extent) * alpha;

  for (final offset in offsets) {
    // Where the fade along this line has a corner: the square's edge, the
    // start of the faded band, and where this line's own offset takes over.
    final stops = <double>{-extent, extent, -0.8 * extent, 0.8 * extent, -offset.abs(), offset.abs()}
        .where((s) => s >= -extent && s <= extent)
        .toList()
      ..sort();
    if (stops.every((s) => fadeAt(s, offset) < 0.01)) continue;
    for (final horizontal in const [true, false]) {
      vm.Vector3 at(double s) =>
          horizontal ? sketchPointToWorld(basis, s, offset) : sketchPointToWorld(basis, offset, s);
      final first = at(stops.first);
      final last = at(stops.last);
      emit(first, 0, 0);
      for (final s in stops) {
        emit(at(s), width, fadeAt(s, offset));
      }
      emit(last, 0, 0);
    }
  }
  if (points.length < 2) return null;
  return (points: points, widths: widths, colors: colors);
}

/// P9: the sketch grid's GPU-facing node - the lines [spacing] apart and the
/// stronger ones among them ([sketchGridMajorEvery]), each batched into one polyline by
/// [sketchGridPolyline] (against a zero-origin copy of [basis], so the
/// points come back relative to the origin, per
/// [_sketchPlaneNodeTransform]'s own doc comment). The grid stays solid
/// through the interior and fades over its outer 20 %, like P8's surface.
Node buildSketchGridNode(
  SketchPlaneBasis basis, {
  double halfExtent = sketchGridBaseHalfExtent,
  double spacing = 1,
  double cameraSide = 1.0,
}) {
  final localBasis = SketchPlaneBasis(
    origin: vm.Vector3.zero(),
    xAxis: basis.xAxis,
    yAxis: basis.yAxis,
    normal: basis.normal,
  );
  final primitives = <MeshPrimitive>[];
  void addLayer(List<double> offsets, double alpha) {
    final polyline = sketchGridPolyline(localBasis, offsets, extent: halfExtent, alpha: alpha);
    if (polyline == null) return;
    // The colour and alpha come from the vertices; the material only
    // supplies the grey.
    final material = NormalDepthUnlitMaterial()
      ..alphaMode = AlphaMode.blend
      ..baseColorFactor = vm.Vector4(sketchGridLineColor.x, sketchGridLineColor.y, sketchGridLineColor.z, 1);
    primitives.add(MeshPrimitive(
      PolylineGeometry(
        polyline.points,
        width: sketchGridLineWidth,
        perVertexWidth: polyline.widths,
        perVertexColor: polyline.colors,
      ),
      material,
    ));
  }

  final major = spacing * sketchGridMajorEvery;
  addLayer(
    sketchGridLineOffsets(spacing, halfExtent, skipMultiplesOf: major),
    sketchGridLineColor.w * sketchGridMinorAlphaFactor,
  );
  addLayer(sketchGridLineOffsets(major, halfExtent), sketchGridLineColor.w);
  return Node(
    name: 'sketch-plane-grid',
    localTransform: _sketchPlaneNodeTransform(basis, _sketchPlaneGridRenderEpsilon, cameraSide),
    mesh: Mesh.primitives(primitives: primitives),
  );
}

/// P17: the live draw-cursor ghost preview's colour - translucent and
/// distinct from both [sketchLineColor] (real, committed geometry) and
/// [sketchGridLineColor] (backdrop structure), so a ghost never reads as
/// already-committed geometry while a draw tool is active. Fully opaque
/// alpha would risk exactly that misreading; translucency is the signal.
final vm.Vector4 sketchGhostLineColor = vm.Vector4(0.3, 0.65, 1.0, 0.65);
// P19 on-device feedback: matches sketchLineWidth's own thinning, so the
// ghost previews at the same thickness the real committed Line will render.
const double sketchGhostLineWidth = sketchLineWidth;

/// P17: the live draw-cursor ghost preview's GPU-facing [Node] - one
/// [PolylineGeometry] primitive per polyline in [polylines] (already
/// resolved to world space; the caller - `sketch_screen.dart` - is
/// responsible for tessellating a `DrawGhost` via `ghostPolylines` and
/// mapping each point through [sketchPointToWorld], mirroring exactly how
/// [buildSketchGeometryNode] takes pre-resolved [SketchGeometry3D] rather
/// than raw DTOs). Deliberately takes plain `List<List<vm.Vector3>>` rather
/// than a `DrawGhost` itself, so this file (like the rest of `viewport3d`)
/// stays free of any dependency on the `sketch` package's own controller
/// types - see [PartViewport]'s own doc comments for why that boundary is
/// kept. Returns null for an empty [polylines] list (no ghost active right
/// now), so callers can pass it straight through to a nullable Node field
/// the same way [PartViewport] already handles [sketchPlaneBasis]-gated
/// nodes elsewhere.
Node? buildSketchGhostNode(List<List<vm.Vector3>> polylines, {vm.Vector4? color}) {
  if (polylines.isEmpty) return null;
  final material = NormalDepthUnlitMaterial()
    ..alphaMode = AlphaMode.blend
    ..baseColorFactor = color ?? sketchGhostLineColor;
  final primitives = <MeshPrimitive>[
    for (final polyline in polylines)
      if (polyline.length >= 2) MeshPrimitive(PolylineGeometry(polyline, width: sketchGhostLineWidth), material),
  ];
  if (primitives.isEmpty) return null;
  return Node(name: 'sketch-draw-ghost', mesh: Mesh.primitives(primitives: primitives));
}

/// P31 (2D-sketcher feature parity): a simple (non-self-intersecting) flat
/// polygon's own ear-clipping triangulation, returning triangle
/// vertex-index triples (length a multiple of 3) into [polygon] itself.
/// Pure and controller-agnostic on purpose (plain `(double, double)` tuples
/// in, plain `int` indices out) - [SketchController.profileLoopOutline]
/// produces [polygon] from live sketch data; this file only ever turns
/// already-tessellated outlines into GPU-facing meshes, never touches
/// `SketchController` itself, per this package's own data-flow boundary.
///
/// Degrades to an empty list (renders nothing) rather than throwing on
/// input this can't triangulate (fewer than 3 points, or every remaining
/// ear candidate rejected - self-intersecting/degenerate input), matching
/// [profileLoopOutline]'s own "null/empty on bad input" contract.
///
/// Hard-capped by a fixed iteration bound tied to [polygon]'s own length,
/// so pathological input can never spin forever regardless of how it's
/// degenerate - the same discipline [dashedSegments] now follows after its
/// own real, on-device infinite-loop bug (see that function's doc comment);
/// this one was written test-first specifically because of that lesson.
List<int> earClipTriangleIndices(List<(double, double)> polygon) {
  final n = polygon.length;
  if (n < 3) return const [];

  var signedArea = 0.0;
  for (var i = 0; i < n; i++) {
    final (x1, y1) = polygon[i];
    final (x2, y2) = polygon[(i + 1) % n];
    signedArea += x1 * y2 - x2 * y1;
  }
  final ccw = signedArea >= 0;

  final remaining = List<int>.generate(n, (i) => i);
  final triangles = <int>[];
  final maxIterations = n * n + 16;
  var iterations = 0;
  while (remaining.length > 3 && iterations < maxIterations) {
    iterations++;
    var clippedAnEar = false;
    for (var i = 0; i < remaining.length; i++) {
      final m = remaining.length;
      final iPrev = remaining[(i - 1 + m) % m];
      final iCur = remaining[i];
      final iNext = remaining[(i + 1) % m];
      final a = polygon[iPrev];
      final b = polygon[iCur];
      final c = polygon[iNext];
      if (!_isConvexEarVertex(a, b, c, ccw)) continue;
      var anyOtherVertexInside = false;
      for (final idx in remaining) {
        if (idx == iPrev || idx == iCur || idx == iNext) continue;
        final candidate = polygon[idx];
        // A hole "bridged" into the outer boundary (see
        // SketchController.profileLoopOutlineWithHoles) deliberately
        // revisits the same (x, y) at two different indices (the zero-
        // width slit connecting the two) - a coordinate-duplicate of one
        // of *this* candidate ear's own three corners is the same point in
        // space as that corner, not a genuinely separate vertex sitting
        // inside the ear, so it must never block it the way a real
        // interior point would.
        if (_pointsCoincide(candidate, a) || _pointsCoincide(candidate, b) || _pointsCoincide(candidate, c)) {
          continue;
        }
        if (_pointInTriangle(candidate, a, b, c)) {
          anyOtherVertexInside = true;
          break;
        }
      }
      if (anyOtherVertexInside) continue;
      triangles.addAll([iPrev, iCur, iNext]);
      remaining.removeAt(i);
      clippedAnEar = true;
      break;
    }
    if (!clippedAnEar) break;
  }
  if (remaining.length == 3) triangles.addAll(remaining);
  return triangles;
}

bool _pointsCoincide((double, double) p, (double, double) q) {
  const epsilon = 1e-9;
  return (p.$1 - q.$1).abs() < epsilon && (p.$2 - q.$2).abs() < epsilon;
}

bool _isConvexEarVertex((double, double) a, (double, double) b, (double, double) c, bool ccw) {
  final cross = (b.$1 - a.$1) * (c.$2 - a.$2) - (b.$2 - a.$2) * (c.$1 - a.$1);
  return ccw ? cross > 1e-12 : cross < -1e-12;
}

bool _pointInTriangle(
  (double, double) p,
  (double, double) a,
  (double, double) b,
  (double, double) c,
) {
  double sign((double, double) p1, (double, double) p2, (double, double) p3) =>
      (p1.$1 - p3.$1) * (p2.$2 - p3.$2) - (p2.$1 - p3.$1) * (p1.$2 - p3.$2);
  final d1 = sign(p, a, b);
  final d2 = sign(p, b, c);
  final d3 = sign(p, c, a);
  final hasNeg = d1 < 0 || d2 < 0 || d3 < 0;
  final hasPos = d1 > 0 || d2 > 0 || d3 > 0;
  return !(hasNeg && hasPos);
}

/// P31 (2D-sketcher feature parity): translucent green fill, mirrors
/// `sketch_canvas.dart`'s own `_paintClosedProfileFill` colour - live
/// "your sketch is closed" feedback while editing, distinct from every
/// other translucent overlay this file draws ([sketchGhostLineColor]'s
/// blue, [buildSketchPlaneSurfaceNode]'s neutral backdrop).
final vm.Vector4 sketchProfileFillColor = vm.Vector4(0.298, 0.686, 0.314, 0.35);

/// P31: red, mirrors `sketch_canvas.dart`'s own branch-point marker colour -
/// a real T-junction breaking closed-loop detection (see
/// [SketchController.profileBranchPointIds]'s own doc comment), rendered via
/// the existing [buildDrawIndicatorsNode]/[DrawIndicatorMarker] machinery
/// (no dedicated builder needed - it's just another marker kind).
final vm.Vector4 sketchProfileBranchMarkerColor = vm.Vector4(0.898, 0.224, 0.208, 1.0);
const double sketchProfileBranchMarkerWidth = 8.0;

/// P31: [outlines]' own live closed-profile fill(s) - one [MeshPrimitive]
/// per outer loop (V1 scope: [SketchController.profileLoopOutline]'s own
/// return value per [ProfileLoopDto], holes not yet punched - see that
/// method's doc comment), built double-sided (front+back vertex sets, back
/// face reverse-wound) for the same reason [doubleSidedSketchPlaneQuadBuffers]
/// already is: `flutter_scene` back-face-culls translucent materials
/// regardless of `doubleSided`, so a fill viewed from "behind" the sketch
/// plane would otherwise vanish. Skips any outline [earClipTriangleIndices]
/// can't triangulate rather than dropping the whole node. Returns null for
/// an empty/all-degenerate [outlines] list.
Node? buildProfileFillNode(
  SketchPlaneBasis basis,
  List<List<(double, double)>> outlines, {
  vm.Vector4? color,
}) {
  final fillColor = color ?? sketchProfileFillColor;
  final material = NormalDepthUnlitMaterial()
    ..alphaMode = AlphaMode.blend
    ..baseColorFactor = fillColor;
  final primitives = <MeshPrimitive>[];
  for (final outline in outlines) {
    final triangleIndices = earClipTriangleIndices(outline);
    if (triangleIndices.isEmpty) continue;
    final n = outline.length;
    final positions = Float32List(n * 2 * 3);
    final normals = Float32List(n * 2 * 3);
    for (var i = 0; i < n; i++) {
      final (x, y) = outline[i];
      final world = sketchPointToWorld(basis, x, y);
      final frontBase = i * 3;
      positions[frontBase] = world.x;
      positions[frontBase + 1] = world.y;
      positions[frontBase + 2] = world.z;
      normals[frontBase] = basis.normal.x;
      normals[frontBase + 1] = basis.normal.y;
      normals[frontBase + 2] = basis.normal.z;

      final backBase = (i + n) * 3;
      positions[backBase] = world.x;
      positions[backBase + 1] = world.y;
      positions[backBase + 2] = world.z;
      normals[backBase] = -basis.normal.x;
      normals[backBase + 1] = -basis.normal.y;
      normals[backBase + 2] = -basis.normal.z;
    }
    final indices = <int>[];
    for (var t = 0; t + 2 < triangleIndices.length; t += 3) {
      final a = triangleIndices[t];
      final b = triangleIndices[t + 1];
      final c = triangleIndices[t + 2];
      // 2nd and 3rd index swapped for flutter_scene 0.23's flipped winding
      // (was [a, b, c] and [c + n, b + n, a + n]); normals unchanged.
      indices.addAll([a, c, b]);
      indices.addAll([c + n, a + n, b + n]);
    }
    final geometry = MeshGeometry.fromArrays(positions: positions, normals: normals, indices: indices);
    primitives.add(MeshPrimitive(geometry, material));
  }
  if (primitives.isEmpty) return null;
  return Node(name: 'sketch-profile-fill', mesh: Mesh.primitives(primitives: primitives));
}

/// P20 follow-up (2D-sketcher feature parity): the colour a Line ghost
/// switches to when [SketchController.activeLineSnapAxis] is non-null -
/// mirrors `sketch_canvas.dart`'s own `Colors.green` recolor exactly (same
/// "the next tap lands exactly horizontal/vertical" signal), passed as
/// [buildSketchGhostNode]'s `color` override rather than a second constant
/// baked into that function, since only `sketch_screen.dart` (which reads
/// [SketchController.activeLineSnapAxis]) knows when it applies.
final vm.Vector4 sketchGhostSnapColor = vm.Vector4(0.298, 0.686, 0.314, 0.85);

/// P20 follow-up: Polygon's circumscribed/inscribed guide circles (see
/// `ghostGuidePolylines` in `sketch_controller.dart`) - a fainter twin of
/// [sketchGhostLineColor] (mirrors `sketch_canvas.dart`'s own
/// `guidePaint = paint.color.withValues(alpha: 0.35)`), rendered via a
/// second [buildSketchGhostNode] call so the guide circles never compete
/// visually with the polygon's own outline.
final vm.Vector4 sketchGhostGuideColor = vm.Vector4(0.3, 0.65, 1.0, 0.28);

/// P20 follow-up: the live draw-cursor's "in-progress anchor" and snap
/// indicator markers - the 3D-embedded counterpart to `sketch_canvas.dart`'s
/// deepOrange/green/cyan point emphasis while placing a multi-tap shape
/// (Circle/Arc/Polygon/Slot/Ellipse/Spline anchors, Line's chain-start,
/// the origin, a snap-candidate/auto-coincident point, a Line's midpoint).
/// Deliberately a single, generic (colour + width)-per-point type rather
/// than one class per indicator kind - every one of 2D's variants is
/// "a point, emphasised, in some colour", the same shape [buildVertexMarkersNode]
/// already draws for committed points; only the (world) position/colour/
/// width differ, all decided by the caller (`sketch_screen.dart`, which
/// alone knows which `SketchController` getters are active right now).
/// Rendered as filled dots (not 2D's hollow rings for some variants) -
/// [PolylineGeometry]'s screen-space "near-zero segment + round cap" trick
/// (see [vertexMarkerSegments]'s own doc comment) only draws solid disks, no
/// literal ring primitive exists here - an accepted simplification, not a
/// missing feature: same information (position + colour + emphasis size),
/// slightly less ornate render.
class DrawIndicatorMarker {
  final vm.Vector3 point;
  final vm.Vector4 color;
  final double width;

  const DrawIndicatorMarker({required this.point, required this.color, required this.width});
}

/// P20 follow-up: deepOrange, mirrors `sketch_canvas.dart`'s
/// `_pointRadiusEmphasis`/`Colors.deepOrange` - the in-progress anchor
/// Points driving whichever multi-tap shape is currently being placed
/// (Circle centre, Arc centre/start, Polygon centre, Slot's two centres,
/// Ellipse centre/major-point, Spline's through-points so far).
final vm.Vector4 sketchIndicatorAnchorColor = vm.Vector4(1.0, 0.341, 0.133, 1.0);
const double sketchIndicatorAnchorWidth = 7.0;

/// P20 follow-up: green, mirrors `sketch_canvas.dart`'s `_pointRadiusSnapping`/
/// `Colors.green` - "the next tap lands exactly here instead of creating a
/// new Point": a Line chain about to close its loop onto its own start
/// Point ([SketchController.isHoveringChainStart]), or the cursor about to
/// snap onto the Sketch's origin ([SketchController.isHoveringOrigin]).
/// Bigger than [sketchIndicatorAnchorWidth] - same "more emphasis than a
/// plain anchor" relationship 2D's own radius values have.
final vm.Vector4 sketchIndicatorSnapColor = vm.Vector4(0.298, 0.686, 0.314, 1.0);
const double sketchIndicatorSnapWidth = 9.0;

/// P20 follow-up: cyan, mirrors `sketch_canvas.dart`'s `_snapCandidateColor`
/// - a real existing Point the cursor is hovering near
/// ([SketchController.snapCandidatePointId], pre-tap) or that the most
/// recent tap just auto-linked onto via a CoincidentConstraint
/// ([SketchController.autoCoincidentIndicatorPointId], post-tap) - same
/// visual for both, since 2D's own painter reuses one look for both triggers.
final vm.Vector4 sketchIndicatorCandidateColor = vm.Vector4(0.0, 0.737, 0.831, 0.9);
const double sketchIndicatorCandidateWidth = 8.0;

/// P20 follow-up: a fainter green than [sketchIndicatorSnapColor] - a
/// Line's own (otherwise invisible) midpoint, while the cursor hovers near
/// enough that a tap would snap onto it
/// ([SketchController.hoveredLineMidpoint]) - mirrors `sketch_canvas.dart`'s
/// own `_midpointSnapIndicatorRadius`/hollow green ring (see
/// [DrawIndicatorMarker]'s own doc comment for why this renders solid
/// instead of hollow).
final vm.Vector4 sketchIndicatorMidpointColor = vm.Vector4(0.298, 0.686, 0.314, 0.7);
const double sketchIndicatorMidpointWidth = 7.0;

/// Session N follow-up (embedded-view auto-constraint-inference glyph
/// parity): [vm.Vector4] equivalents of `sketch_canvas.dart`'s
/// `_lineInferenceColors` map (`Colors.amber`/`Colors.deepPurple`/
/// `Colors.pink`/`Colors.teal`) for [LineInferenceKind.parallel]/
/// [LineInferenceKind.perpendicular]/[LineInferenceKind.tangent]/
/// [LineInferenceKind.pointOnCurve] (`LineInferenceKind.collinear` reuses
/// the parallel color, same as 2D's own map). Horizontal/Vertical keep
/// reusing [sketchGhostSnapColor]/[sketchIndicatorSnapColor] unchanged - see
/// `sketch_screen.dart`'s `_lineInferenceGhostColor`/
/// `_lineInferenceIndicatorColor`, which is where the [LineInferenceKind]
/// switch actually lives (this file has no dependency on
/// `sketch_controller.dart`). Ghost variants match [sketchGhostSnapColor]'s
/// 0.85 alpha; indicator variants match [sketchIndicatorSnapColor]'s 1.0.
final vm.Vector4 sketchGhostParallelColor = vm.Vector4(1.0, 0.757, 0.027, 0.85);
final vm.Vector4 sketchGhostPerpendicularColor = vm.Vector4(0.404, 0.227, 0.718, 0.85);
final vm.Vector4 sketchGhostTangentColor = vm.Vector4(0.914, 0.118, 0.388, 0.85);
final vm.Vector4 sketchGhostPointOnCurveColor = vm.Vector4(0.0, 0.588, 0.533, 0.85);

final vm.Vector4 sketchIndicatorParallelColor = vm.Vector4(1.0, 0.757, 0.027, 1.0);
final vm.Vector4 sketchIndicatorPerpendicularColor = vm.Vector4(0.404, 0.227, 0.718, 1.0);
final vm.Vector4 sketchIndicatorTangentColor = vm.Vector4(0.914, 0.118, 0.388, 1.0);
final vm.Vector4 sketchIndicatorPointOnCurveColor = vm.Vector4(0.0, 0.588, 0.533, 1.0);
const double sketchIndicatorInferenceWidth = 8.0;

/// The pure description of [buildDrawIndicatorsNode]'s primitives: one round-capped "fake dot" per marker, with its
/// own colour and width. Tests can reach it without a GPU.
List<SketchLineSpec> drawIndicatorSpecsFor(List<DrawIndicatorMarker> markers) => [
      for (final marker in markers)
        for (final segment in vertexMarkerSegments([marker.point]))
          SketchLineSpec(
            points: [segment.$1, segment.$2],
            width: marker.width,
            cap: PolylineCap.round,
            color: marker.color,
          ),
    ];

/// P20 follow-up: [DrawIndicatorMarker]'s GPU-facing [Node] - one
/// near-zero-length, round-capped [PolylineGeometry] "fake dot" primitive
/// per marker (the same trick [buildVertexMarkersNode] uses for committed
/// points), each with its own colour/width so different indicator kinds can
/// render simultaneously (e.g. an Arc's centre AND start anchor, both
/// deepOrange, alongside a cyan snap-candidate) in one [Node]. Returns null
/// for an empty [markers] list, matching every other optional-node
/// convention in this file.
Node? buildDrawIndicatorsNode(List<DrawIndicatorMarker> markers, {bool? outline}) {
  if (markers.isEmpty) return null;
  final specs = drawIndicatorSpecsFor(markers);
  MeshPrimitive primitiveFor(SketchLineSpec spec) => MeshPrimitive(
        PolylineGeometry(spec.points, width: spec.width, cap: spec.cap!),
          // On-device feedback ("the invisible cursor being naughty in the
          // background" - the in-progress draw anchor/snap/candidate dots
          // this Node renders): same round-cap culling bug as
          // [buildSketchGeometryNode]'s own Point markers (see that
          // function's own doc comment) - `doubleSided` is only honored
          // for opaque materials, so switching out of AlphaMode.blend is
          // required here too, same trade-off `buildMeshEdgesNode`'s own
          // doc comment already accepted (a partial-alpha colour, e.g.
          // [sketchIndicatorCandidateColor]'s 0.9, renders fully solid
          // instead of its intended slight translucency) - an actually-
          // visible solid dot beats a correctly-translucent invisible one.
          //
          // [AlwaysOnTopMaterial] (`mesh_geometry.dart`): these indicators -
          // the in-progress anchor/snap/chain-close dots - are always about
          // the live, actively-edited Sketch, so (like its committed
          // geometry) they must stay visible over a Body drawn in front of
          // them; there's no Body-vs-Sketch distinction to make here, unlike
          // [buildMeshEdgesNode]'s opt-in `alwaysOnTop`.
          AlwaysOnTopMaterial()
            ..alphaMode = AlphaMode.opaque
            ..baseColorFactor = spec.color
            ..doubleSided = true,
      );

  final node = Node(
    name: 'sketch-draw-indicators',
    mesh: Mesh.primitives(primitives: [for (final spec in specs) primitiveFor(spec)]),
  );
  if (outline ?? ViewPreferences.sketchLineOutline) {
    // Same dark edge as committed sketch geometry, in one child node drawn first - see [sketchOutlineColor].
    node.add(
      Node(
        name: 'sketch-draw-indicators-outline',
        mesh: Mesh.primitives(primitives: [for (final spec in sketchOutlineSpecsFor(specs)) primitiveFor(spec)]),
      )..renderOrder = -1,
    );
  }
  return node;
}
