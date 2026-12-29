import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show Size;

import 'package:flutter_scene/scene.dart';
import 'package:vector_math/vector_math.dart' as vm;

import 'hidden_selection.dart';
import 'mesh_geometry.dart' show NormalDepthUnlitMaterial;

/// One of the three fixed, origin-centered axis-aligned reference planes -
/// XY (z=0), XZ (y=0), YZ (x=0). There are no arbitrary/custom user-defined
/// planes in this stage; a later Extrude-capable stage may add them, but
/// every plane this stage ever renders or hit-tests is one of these three.
enum ReferencePlaneKind { xy, xz, yz }

/// All three default planes, for "every plane hidden".
const Set<ReferencePlaneKind> kAllReferencePlanes = {
  ReferencePlaneKind.xy,
  ReferencePlaneKind.xz,
  ReferencePlaneKind.yz,
};

/// The inverse of [ReferencePlaneKindX.apiValue] - parses a `SketchDto.plane`
/// string (one of `"XY"`/`"XZ"`/`"YZ"`, per the backend's `Plane` enum, or -
/// C3 - `null` for a Sketch anchored to a custom plane instead) back into a
/// [ReferencePlaneKind], e.g. to resolve which plane an existing Feature's
/// Sketch lives on for the camera-animation-on-open flow. Returns null on
/// `null` or anything else unrecognized rather than throwing, since this
/// only ever feeds a "skip the animation" fallback, not a hard requirement.
ReferencePlaneKind? referencePlaneKindFromApiValue(String? value) => switch (value) {
      'XY' => ReferencePlaneKind.xy,
      'XZ' => ReferencePlaneKind.xz,
      'YZ' => ReferencePlaneKind.yz,
      _ => null,
    };

/// Side length each reference-plane rectangle is built with, centered on the
/// origin. The viewport scales it to a constant size on the screen: see
/// [kReferencePlaneHalfSizePx].
const double referencePlaneSize = 20.0;
const double _referencePlaneHalfSize = referencePlaneSize / 2;

/// Half the side of a default plane on the screen, in logical pixels, for a plane that faces the viewer. As for the Origin's axes
/// (`origin_items.dart`), the size on the screen does not depend on the zoom, so the planes do not get lost in a large model (bug report
/// 2026-12-29). This is about the size [referencePlaneSize] mm has in the default view.
const double kReferencePlaneHalfSizePx = 100;

/// How wide the strip along its edges is, on the screen, where a default plane is picked rather than the model behind it.
const double kReferencePlaneBorderPx = 12;

/// The most of the shorter side of a small viewport half a plane takes.
const double _referencePlaneMaxShare = 0.3;

/// [kReferencePlaneHalfSizePx] for a viewport of [viewSize].
double referencePlaneHalfSizePx(Size viewSize) => math.min(kReferencePlaneHalfSizePx, viewSize.shortestSide * _referencePlaneMaxShare);

/// The transform of the default plane [plane] drawn with half its side [halfSize] world units: [buildReferencePlaneNode] builds it
/// [referencePlaneSize] wide. [focus]: where the Part it belongs to is placed, if anywhere.
vm.Matrix4 referencePlaneTransform(ReferencePlaneKind plane, double halfSize, {vm.Matrix4? focus}) {
  final scale = halfSize / _referencePlaneHalfSize;
  final own = plane.localTransform * vm.Matrix4.diagonal3Values(scale, scale, scale) as vm.Matrix4;
  return focus == null ? own : focus * own as vm.Matrix4;
}

/// [camera] as a [Node] with [transform] sees it. A [PolylineGeometry] makes its line face the camera, and as wide as asked in pixels, in the
/// node's own coordinates: under a node that is scaled or turned it needs the camera in those.
class CameraInNode extends Camera {
  CameraInNode(this.camera, this.transform) : _toNode = vm.Matrix4.inverted(transform);

  final Camera camera;
  final vm.Matrix4 transform;
  final vm.Matrix4 _toNode;

  @override
  vm.Vector3 get position => _toNode.transformed3(camera.position);

  @override
  vm.Vector3 get forward => _toNode.rotated3(camera.forward).normalized();

  @override
  vm.Vector3 get up => _toNode.rotated3(camera.up).normalized();

  @override
  CameraProjection get projection => camera.projection;

  @override
  vm.Matrix4 getViewMatrix() => camera.getViewMatrix() * transform as vm.Matrix4;
}

const double _referencePlaneAlpha = 0.20;
const double _referencePlaneSelectedAlpha = 0.45;

/// Screen-pixel width of each plane's border line (Fix 3).
const double _referencePlaneBorderWidth = 2.0;

extension ReferencePlaneKindX on ReferencePlaneKind {
  /// The exact `plane` string the backend already accepts (see
  /// `backend/.../sketch/models.py`'s `Plane` enum and
  /// `DocumentApiClient.createSketchFeature`/`SketchApiClient.createSketch`)
  /// - tapping a plane in the 3D viewport can pass this straight through
  /// with no translation layer.
  String get apiValue => switch (this) {
        ReferencePlaneKind.xy => 'XY',
        ReferencePlaneKind.xz => 'XZ',
        ReferencePlaneKind.yz => 'YZ',
      };

  /// The world axis (0=x, 1=y, 2=z) held at zero everywhere on this plane -
  /// e.g. the XY plane (z=0) zeroes the Z axis.
  int get _zeroAxis => switch (this) {
        ReferencePlaneKind.xy => 2,
        ReferencePlaneKind.xz => 1,
        ReferencePlaneKind.yz => 0,
      };

  /// The other two axes this plane spans, used to bound a ray hit to the
  /// finite rendered rectangle rather than the infinite mathematical plane.
  List<int> get _spanAxes => switch (this) {
        ReferencePlaneKind.xy => const [0, 1],
        ReferencePlaneKind.xz => const [0, 2],
        ReferencePlaneKind.yz => const [1, 2],
      };

  /// Each plane's tint matches the colour of the axis it's normal to - the
  /// same X=red/Y=green/Z=blue coding `triad.dart`'s `triadColorX`/`Y`/`Z`
  /// already use everywhere else in this app, so a plane's colour directly
  /// answers "which axis am I perpendicular to" at a glance: XY (normal Z)
  /// is blue, YZ (normal X) is red, XZ (normal Y) is green.
  ///
  /// Stage 18 originally used a *different* table here (XY=blue, XZ=red,
  /// YZ=green - a "Front"/"Right" named-view convention borrowed from
  /// another tool's own scheme, not derived from [_zeroAxis]) - XZ and YZ
  /// were on each other's axis-matching colour, which read as a genuine
  /// axis mismatch once a user compared a plane's tint against the triad's
  /// own (confirmed only for the sketch-basis chirality bug, not this - see
  /// `docs/status.md`). Switched to the axis-matching scheme per explicit
  /// request once flagged.
  vm.Vector3 get _baseColor => switch (this) {
        ReferencePlaneKind.xy => vm.Vector3(0x3A / 255, 0x7B / 255, 0xD5 / 255),
        ReferencePlaneKind.xz => vm.Vector3(0x27 / 255, 0xAE / 255, 0x60 / 255),
        ReferencePlaneKind.yz => vm.Vector3(0xE8 / 255, 0x36 / 255, 0x4A / 255),
      };

  /// The translucent fill color for this plane's rectangle. [selected]
  /// brightens the alpha (in place of a separate outline) when this is the
  /// current tap selection.
  vm.Vector4 tintColor({bool selected = false}) {
    final alpha = selected ? _referencePlaneSelectedAlpha : _referencePlaneAlpha;
    final c = _baseColor;
    return vm.Vector4(c.x, c.y, c.z, alpha);
  }

  /// The fully-opaque border color (Fix 3) - the same hue as [tintColor],
  /// just without the transparency.
  vm.Vector4 get borderColor {
    final c = _baseColor;
    return vm.Vector4(c.x, c.y, c.z, 1.0);
  }

  /// Reorients the plane's local geometry - built flat in local XZ, surface
  /// facing +Y - onto this plane: XZ needs no rotation; XY rotates 90
  /// degrees about the X axis; YZ rotates 90 degrees about the Z axis.
  /// (Derivation: `Matrix4.rotationX(pi/2)` maps a local `(x, 0, z)` point
  /// to `(x, -z, 0)` - on the z=0/XY plane; `Matrix4.rotationZ(pi/2)` maps
  /// it to `(0, x, z)` - on the x=0/YZ plane. See `reference_planes_test.dart`.)
  vm.Matrix4 get localTransform => switch (this) {
        ReferencePlaneKind.xy => vm.Matrix4.rotationX(math.pi / 2),
        ReferencePlaneKind.xz => vm.Matrix4.identity(),
        ReferencePlaneKind.yz => vm.Matrix4.rotationZ(math.pi / 2),
      };
}

/// The four corners of a [halfSize]-radius square centered on the origin,
/// flat in the local XZ plane (matching [ReferencePlaneKindX.localTransform]'s
/// frame), in winding order, with the first corner repeated at the end to
/// close the loop - ready to hand straight to `PolylineGeometry` for the
/// border (Fix 3). Pure and shared with [doubleSidedQuadBuffers] below so
/// the border and fill always outline the same rectangle.
List<vm.Vector3> referencePlaneBorderPoints(double halfSize) => rectangleBorderPoints(-halfSize, -halfSize, halfSize, halfSize);

/// [referencePlaneBorderPoints] of any rectangle in the local XZ plane, wherever the origin is in it (a made plane's).
List<vm.Vector3> rectangleBorderPoints(double minX, double minZ, double maxX, double maxZ) => [
      vm.Vector3(minX, 0, minZ),
      vm.Vector3(maxX, 0, minZ),
      vm.Vector3(maxX, 0, maxZ),
      vm.Vector3(minX, 0, maxZ),
      vm.Vector3(minX, 0, minZ),
    ];

/// On-device feedback ("plane border lines don't render properly"):
/// [referencePlaneBorderPoints] as a genuinely closed loop for
/// `PolylineGeometry`, which never wraps around an open point list when
/// computing each vertex's mitered width (its `_pointTangents` only
/// averages `points[i-1]`/`points[i+1]`, so index 0 and the last index -
/// physically the same shared corner here - each get a tangent from only
/// one of their two real edges instead of one shared bisector). That
/// mismatch produced a visible kink/gap at exactly that one corner, not
/// the other three (which already get a real two-neighbor average).
/// Padding with the loop's second-to-last point before it and its second
/// point after it gives every real corner, including the seam, a genuine
/// bisected tangent; the two extra segments this adds exactly retrace the
/// loop's own first and last edges - harmless overdraw on an opaque,
/// unlit material, not a visible artifact. Only used for the border
/// geometry - [doubleSidedQuadBuffers] still reads the unpadded, exactly-
/// 4-real-corners list directly.
List<vm.Vector3> closedLoopBorderPoints(double halfSize) => closedLoop(referencePlaneBorderPoints(halfSize));

/// [closedLoopBorderPoints] of any [loop] whose first point is repeated at its end.
List<vm.Vector3> closedLoop(List<vm.Vector3> loop) => [loop[loop.length - 2], ...loop, loop[1]];

/// The pure vertex/index buffers for a double-sided [halfSize]-radius square,
/// flat in the local XZ plane (Fix 2's fix for single-sided rendering).
///
/// `flutter_scene`'s `Material.bind()` always back-face-culls a translucent
/// (`AlphaMode.blend`) material's geometry - `cullBackFace = !doubleSided ||
/// !isOpaque()` unconditionally culls when the material isn't opaque,
/// regardless of `Material.doubleSided` - so a translucent single quad is
/// only ever visible from one side no matter what material flag is set.
/// The fix has to be geometric instead: this duplicates the quad's 4
/// corners as two oppositely-wound triangle pairs (indices 0-3 wound for a
/// +Y-facing front; indices 4-7, the same 4 positions again, wound for a
/// -Y-facing back), so one copy is always front-facing - and therefore
/// drawn - no matter which side the camera is on.
class DoubleSidedQuadBuffers {
  final Float32List positions;
  final Float32List normals;
  final List<int> indices;

  const DoubleSidedQuadBuffers({
    required this.positions,
    required this.normals,
    required this.indices,
  });
}

DoubleSidedQuadBuffers doubleSidedQuadBuffers(double halfSize) => doubleSidedRectangleBuffers(referencePlaneBorderPoints(halfSize));

/// [doubleSidedQuadBuffers] of any rectangle: the first four of [border] ([rectangleBorderPoints]) are its corners.
DoubleSidedQuadBuffers doubleSidedRectangleBuffers(List<vm.Vector3> border) {
  final corners = border.take(4).toList();

  final positions = Float32List(8 * 3);
  final normals = Float32List(8 * 3);
  for (var i = 0; i < 4; i++) {
    final p = corners[i];

    final frontBase = i * 3;
    positions[frontBase] = p.x;
    positions[frontBase + 1] = p.y;
    positions[frontBase + 2] = p.z;
    normals[frontBase + 1] = 1.0;

    final backBase = (i + 4) * 3;
    positions[backBase] = p.x;
    positions[backBase + 1] = p.y;
    positions[backBase + 2] = p.z;
    normals[backBase + 1] = -1.0;
  }

  return DoubleSidedQuadBuffers(
    positions: positions,
    normals: normals,
    // Front (+Y, corners 0-3) and back (-Y, corners 4-7, same positions,
    // reversed winding) so one of them faces the viewer from either side.
    // flutter_scene 0.23 flipped which winding is front-facing: this is the
    // pre-0.23 order [0, 2, 1, 0, 3, 2, 4, 5, 6, 4, 6, 7] with each
    // triangle's 2nd and 3rd index swapped, so the same copy is drawn as
    // before (docs/flutter-scene-0.24-and-stable-plan.md, Phase 2 step 6).
    indices: const [0, 1, 2, 0, 2, 3, 4, 6, 5, 4, 7, 6],
  );
}

/// Builds the always-on-scene [Node] rendering [plane]: a double-sided
/// translucent fill (Fix 1/2) plus a fully-opaque border outline (Fix 3),
/// both tinted by [ReferencePlaneKindX.tintColor]/[borderColor]'s
/// normal-axis convention (Fix 4) - combined as two [MeshPrimitive]s of one
/// [Mesh], so they share a single [Node]/transform.
///
/// GPU-bound (`MeshGeometry.fromArrays`'s vertex upload, and
/// `PolylineGeometry`'s own underlying updatable `MeshGeometry`), so - like
/// the placeholder mesh - this cannot be exercised in a headless
/// `flutter test` run. [doubleSidedQuadBuffers] and
/// [referencePlaneBorderPoints] above are the pure, testable counterparts
/// for the geometry layout, and [hitTestReferencePlanes] below is the pure
/// counterpart for plane selection.
///
/// [ghost]: the plane is hidden and drawn only because it is selected, so its border is see-through too.
Node buildReferencePlaneNode(ReferencePlaneKind plane, {bool selected = false, bool ghost = false}) {
  final fillMaterial = NormalDepthUnlitMaterial()
    ..alphaMode = AlphaMode.blend
    ..baseColorFactor = plane.tintColor(selected: selected && !ghost);
  final fillBuffers = doubleSidedQuadBuffers(_referencePlaneHalfSize);
  final fillGeometry = MeshGeometry.fromArrays(
    positions: fillBuffers.positions,
    normals: fillBuffers.normals,
    indices: fillBuffers.indices,
  );

  final borderMaterial = NormalDepthUnlitMaterial()
    ..alphaMode = ghost ? AlphaMode.blend : AlphaMode.opaque
    ..baseColorFactor = ghost ? hiddenSelectionColor(plane.borderColor, kHiddenSelectionLineOpacity) : plane.borderColor;
  final borderGeometry = PolylineGeometry(
    closedLoopBorderPoints(_referencePlaneHalfSize),
    width: _referencePlaneBorderWidth,
  );

  return Node(
    name: 'reference-plane-${plane.apiValue}',
    localTransform: plane.localTransform,
    mesh: Mesh.primitives(primitives: [
      MeshPrimitive(fillGeometry, fillMaterial),
      MeshPrimitive(borderGeometry, borderMaterial),
    ]),
  );
}

/// A tap that intersected [plane] at world-space [point]. [rayT] (C5) is
/// the ray parameter the hit occurred at - lets a caller depth-compare this
/// against another hit along the same ray (see `PartViewport._recomputeHover`,
/// which competes this against a mesh/sketch entity hit for the Selection-
/// mode cursor).
class ReferencePlaneHit {
  final ReferencePlaneKind plane;
  final vm.Vector3 point;
  final double rayT;

  const ReferencePlaneHit({required this.plane, required this.point, required this.rayT});
}

/// Pure ray-vs-reference-planes intersection: tests [ray] against all three
/// fixed, origin-centered axis planes and returns the closest hit (smallest
/// non-negative `t` along the ray) that also falls within the rendered
/// rectangle ([halfSize]) - not just the infinite mathematical plane
/// - or null if the ray misses every rendered rectangle.
///
/// Since all three planes pass through the origin and are axis-aligned, this
/// is plain per-axis algebra (`origin[axis] + t * direction[axis] == 0`)
/// rather than the general mesh-picking `flutter_scene` already ships in
/// `raycast.dart` - deliberately not used here, since that picks against
/// real triangle data and these planes' GPU geometry only exists once
/// `PartViewport` has a live scene, while this stays GPU-independent and
/// unit-testable.
/// With [border] only that wide a strip along a plane's edges is hit.
ReferencePlaneHit? hitTestReferencePlanes(
  vm.Ray ray, {
  double halfSize = _referencePlaneHalfSize,
  Set<ReferencePlaneKind> hidden = const {},
  double? border,
}) {
  ReferencePlaneHit? best;
  double? bestT;

  for (final plane in ReferencePlaneKind.values) {
    if (hidden.contains(plane)) continue; // A hidden plane cannot be hit.
    final axis = plane._zeroAxis;
    final originOnAxis = ray.origin[axis];
    final directionOnAxis = ray.direction[axis];
    if (directionOnAxis.abs() < 1e-9) continue; // Parallel to (or lying within) this plane.

    final t = -originOnAxis / directionOnAxis;
    if (t < 0) continue; // Behind the ray's origin.

    final point = ray.at(t);
    final spanAxes = plane._spanAxes;
    if (point[spanAxes[0]].abs() > halfSize || point[spanAxes[1]].abs() > halfSize) {
      continue; // Inside the infinite plane but outside the rendered rectangle.
    }
    if (border != null && halfSize - math.max(point[spanAxes[0]].abs(), point[spanAxes[1]].abs()) > border) continue;

    if (bestT == null || t < bestT) {
      bestT = t;
      best = ReferencePlaneHit(plane: plane, point: point, rayT: t);
    }
  }

  return best;
}
