import 'package:flutter_scene/scene.dart';
import 'package:vector_math/vector_math.dart' as vm;

import 'hidden_selection.dart';
import 'mesh_geometry.dart' show NormalDepthUnlitMaterial;
import 'reference_planes.dart' show closedLoop, doubleSidedRectangleBuffers, rectangleBorderPoints;

/// The side of a made plane that has no size of its own: one from a server older than `plane.extent`.
const double createPlaneSize = 20.0;

/// How large a made plane is drawn and picked: a rectangle in mm along its own axes, from its origin, which need not be inside it (the
/// backend's `CreatePlaneFeature.extent`). The plane itself has no end.
class PlaneExtent {
  final double minX;
  final double minY;
  final double maxX;
  final double maxY;

  const PlaneExtent(this.minX, this.minY, this.maxX, this.maxY);

  /// About the origin, [side] long.
  const PlaneExtent.square(double side)
      : minX = -side / 2,
        minY = -side / 2,
        maxX = side / 2,
        maxY = side / 2;

  /// The API's four numbers; null when there are none, or when they are no rectangle.
  static PlaneExtent? fromList(List<double>? values) {
    if (values == null || values.length != 4 || values.any((v) => !v.isFinite)) return null;
    final extent = PlaneExtent(values[0], values[1], values[2], values[3]);
    return extent.width > 0 && extent.height > 0 ? extent : null;
  }

  List<double> toList() => [minX, minY, maxX, maxY];

  double get width => maxX - minX;
  double get height => maxY - minY;

  bool contains(double x, double y) => x >= minX && x <= maxX && y >= minY && y <= maxY;

  @override
  bool operator ==(Object other) =>
      other is PlaneExtent && other.minX == minX && other.minY == minY && other.maxX == maxX && other.maxY == maxY;

  @override
  int get hashCode => Object.hash(minX, minY, maxX, maxY);

  @override
  String toString() => 'PlaneExtent($minX, $minY, $maxX, $maxY)';
}

const double _createPlaneAlpha = 0.25;
const double _createPlaneSelectedAlpha = 0.5;

/// A warm amber tint - deliberately distinct from the three fixed reference
/// planes' RGB-axis colour coding (`ReferencePlaneKindX._baseColor`:
/// blue/red/green) and from Sketch geometry's neutral grey
/// (`sketch_geometry_3d.dart`'s `sketchLineColor`), so a created Plane
/// always reads as its own, third kind of viewport overlay at a glance.
final vm.Vector3 _createPlaneBaseColor = vm.Vector3(0xF5 / 255, 0xA6 / 255, 0x23 / 255);

const double _createPlaneBorderWidth = 2.0;

/// C2/C3: a CreatePlaneFeature's resolved world-space geometry (see the
/// backend's `ResolvedPlane`/`FeatureDto.origin`/`FeatureDto.normal`/
/// `FeatureDto.xAxis`/`FeatureDto.yAxis`) - the pure data [PartViewport]
/// renders via [buildCreatePlaneNode], and (C3) the same basis a Sketch
/// anchored to this Plane embeds its own local geometry through (see
/// `sketch_geometry_3d.dart`'s `SketchPlaneBasis.custom`).
class ResolvedPlaneGeometry {
  final vm.Vector3 origin;
  final vm.Vector3 normal;
  final vm.Vector3 xAxis;
  final vm.Vector3 yAxis;
  final PlaneExtent extent;

  const ResolvedPlaneGeometry({
    required this.origin,
    required this.normal,
    required this.xAxis,
    required this.yAxis,
    this.extent = const PlaneExtent.square(createPlaneSize),
  });

  ResolvedPlaneGeometry withExtent(PlaneExtent extent) =>
      ResolvedPlaneGeometry(origin: origin, normal: normal, xAxis: xAxis, yAxis: yAxis, extent: extent);

  /// The point [x], [y] mm along the plane's axes from its origin.
  vm.Vector3 pointAt(double x, double y) => origin + xAxis * x + yAxis * y;

  /// The corners of the drawn rectangle, in turn round it.
  List<vm.Vector3> get corners => [
        pointAt(extent.minX, extent.minY),
        pointAt(extent.maxX, extent.minY),
        pointAt(extent.maxX, extent.maxY),
        pointAt(extent.minX, extent.maxY),
      ];

  /// The drawn rectangle's outline in the coordinates of a node placed by [createPlaneTransform].
  List<vm.Vector3> get localBorder => rectangleBorderPoints(extent.minX, extent.minY, extent.maxX, extent.maxY);
}

/// C3: the world-space transform placing a local, flat-in-XZ-facing-+Y quad
/// (see `reference_planes.dart`'s `doubleSidedQuadBuffers`) at [origin],
/// with its own local +X/+Z/+Y axes mapped onto [xAxis]/[yAxis]/[normal]
/// respectively - built directly from the backend's own already-resolved
/// orthonormal basis (`ResolvedPlane`) via `Matrix4.columns`, rather than
/// (C2's original approach) deriving *some* valid rotation from [normal]
/// alone via `Quaternion.fromTwoVectors`. That approach worked but left the
/// quad's in-plane (X/Z) orientation arbitrary/unspecified; using the
/// backend's real [xAxis]/[yAxis] instead makes the rendered quad's
/// orientation the *same* one a Sketch anchored to this Plane actually
/// embeds its local (x, y) geometry through - not just visually consistent
/// with it by coincidence.
vm.Matrix4 createPlaneTransform(
  vm.Vector3 origin,
  vm.Vector3 xAxis,
  vm.Vector3 yAxis,
  vm.Vector3 normal,
) =>
    vm.Matrix4.columns(
      vm.Vector4(xAxis.x, xAxis.y, xAxis.z, 0),
      vm.Vector4(normal.x, normal.y, normal.z, 0),
      vm.Vector4(yAxis.x, yAxis.y, yAxis.z, 0),
      vm.Vector4(origin.x, origin.y, origin.z, 1),
    );

/// Builds the [Node] rendering one CreatePlaneFeature's resolved plane - a
/// double-sided translucent fill plus an opaque border outline, the same
/// two-[MeshPrimitive] structure `reference_planes.dart`'s
/// `buildReferencePlaneNode` uses, just with an arbitrary
/// [createPlaneTransform] instead of a fixed [ReferencePlaneKind] one.
///
/// GPU-bound (`MeshGeometry.fromArrays`'s vertex upload, `PolylineGeometry`'s
/// own underlying updatable `MeshGeometry`), so - like
/// `buildReferencePlaneNode`/`buildSketchGeometryNode` - this cannot be
/// exercised in a headless `flutter test` run; [createPlaneTransform] above
/// is the pure, testable counterpart for the orientation math.
Node buildCreatePlaneNode(
  String featureId,
  ResolvedPlaneGeometry plane, {
  bool selected = false,
  // The plane is hidden and drawn only because it is selected: its border is see-through too.
  bool ghost = false,
}) {
  final alpha = selected && !ghost ? _createPlaneSelectedAlpha : _createPlaneAlpha;
  final fillMaterial = NormalDepthUnlitMaterial()
    ..alphaMode = AlphaMode.blend
    ..baseColorFactor = vm.Vector4(
      _createPlaneBaseColor.x,
      _createPlaneBaseColor.y,
      _createPlaneBaseColor.z,
      alpha,
    );
  final border = plane.localBorder;
  final fillBuffers = doubleSidedRectangleBuffers(border);
  final fillGeometry = MeshGeometry.fromArrays(
    positions: fillBuffers.positions,
    normals: fillBuffers.normals,
    indices: fillBuffers.indices,
  );

  final borderMaterial = NormalDepthUnlitMaterial()
    ..alphaMode = ghost ? AlphaMode.blend : AlphaMode.opaque
    ..baseColorFactor = vm.Vector4(
      _createPlaneBaseColor.x,
      _createPlaneBaseColor.y,
      _createPlaneBaseColor.z,
      ghost ? kHiddenSelectionLineOpacity : 1.0,
    );
  final borderGeometry = PolylineGeometry(
    closedLoop(border),
    width: _createPlaneBorderWidth,
  );

  return Node(
    name: 'create-plane-$featureId',
    localTransform: createPlaneTransform(plane.origin, plane.xAxis, plane.yAxis, plane.normal),
    mesh: Mesh.primitives(primitives: [
      MeshPrimitive(fillGeometry, fillMaterial),
      MeshPrimitive(borderGeometry, borderMaterial),
    ]),
  );
}

/// C3: a tap that intersected a created Plane's rendered quad - mirrors
/// [ReferencePlaneHit], just keyed by Feature id (a created Plane's identity)
/// rather than a fixed [ReferencePlaneKind]. [rayT] (C5) mirrors
/// [ReferencePlaneHit.rayT]'s own doc comment.
class CreatePlaneHit {
  final String featureId;
  final vm.Vector3 point;
  final double rayT;

  const CreatePlaneHit({required this.featureId, required this.point, required this.rayT});
}

/// C3: pure ray-vs-created-planes intersection, the arbitrary-orientation
/// counterpart to `reference_planes.dart`'s [hitTestReferencePlanes] (which
/// only ever tests the three fixed, axis-aligned planes). Each plane in
/// [planes] is tested via plain plane-ray algebra (`dot(origin - ray.origin,
/// normal) / dot(ray.direction, normal)` for `t`, then projecting the hit
/// point onto the plane's own [ResolvedPlaneGeometry.xAxis]/[yAxis] via dot
/// products - exact, not an approximation, since those axes are always
/// orthonormal per the backend's `ResolvedPlane`) rather than
/// [ReferencePlaneKind]'s zeroed-world-axis shortcut, since a created
/// Plane's orientation is arbitrary. Returns the closest hit (smallest
/// non-negative `t`) that falls within the plane's drawn rectangle
/// ([ResolvedPlaneGeometry.extent]), or null if the ray misses every one.
/// [where] leaves out a hit it says no to (one inside a plane, where only
/// its border counts: [planeBorderDistancePx]), and what is behind it is
/// looked at instead.
CreatePlaneHit? hitTestCreatePlanes(
  vm.Ray ray,
  Map<String, ResolvedPlaneGeometry> planes, {
  bool Function(ResolvedPlaneGeometry plane, vm.Vector3 point)? where,
}) {
  CreatePlaneHit? best;
  double? bestT;

  for (final entry in planes.entries) {
    final plane = entry.value;
    final denom = ray.direction.dot(plane.normal);
    if (denom.abs() < 1e-9) continue; // Parallel to (or lying within) this plane.

    final t = (plane.origin - ray.origin).dot(plane.normal) / denom;
    if (t < 0) continue; // Behind the ray's origin.

    final point = ray.at(t);
    final local = point - plane.origin;
    final u = local.dot(plane.xAxis);
    final v = local.dot(plane.yAxis);
    if (!plane.extent.contains(u, v)) {
      continue; // Inside the infinite plane but outside the rendered rectangle.
    }
    if (where != null && !where(plane, point)) continue;

    if (bestT == null || t < bestT) {
      bestT = t;
      best = CreatePlaneHit(featureId: entry.key, point: point, rayT: t);
    }
  }

  return best;
}
