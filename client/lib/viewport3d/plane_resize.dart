import 'dart:math' as math;

import 'package:flutter/rendering.dart' show Canvas, Color, CustomPainter, Offset, Paint, PaintingStyle, Rect, Size;
import 'package:flutter_scene/scene.dart' show Camera;
import 'package:vector_math/vector_math.dart' as vm;

import 'create_plane_geometry_3d.dart';
import 'orthographic_camera.dart' show OrthographicCamera;
import 'screen_projection.dart';

/// The handles that size a made plane (docs/bug-report-2026-12-29-worker-briefs.md, brief C): a square dot at each corner and in the middle
/// of each side, drawn over the scene in screen space, as the Origin is (`origin_items.dart`). Pure: nothing here needs a GPU.
///
/// A plane is given in its Part's own frame, with `focus` where that Part is placed ([PartViewport.focusWorldTransformMatrix]).

/// The side of a handle's square.
const double kPlaneHandlePx = 12;

/// How far from the middle of a handle it is still taken.
const double kPlaneHandleTouchReachPx = 22;
const double kPlaneHandleMouseReachPx = 10;

/// A side shorter than this on the screen has no handle in its middle: it would be in the way of those at the corners.
const double kPlaneSideHandleMinPx = 120;

/// No side is dragged shorter than this, on the screen as it was when the drag began, or than [kPlaneMinSide].
const double kPlaneMinSidePx = 24;

/// mm; the least the server takes.
const double kPlaneMinSide = 0.1;

/// A plane seen more nearly edge on than this has no handles: a small move of the pointer would be a long way on it.
const double kPlaneEdgeOnDegrees = 5;

/// A pointer whose ray meets the plane at less than this moves nothing: it is by the plane's horizon.
const double _leastRayDegrees = 1;

final double _edgeOnSine = math.sin(kPlaneEdgeOnDegrees * math.pi / 180);
final double _leastRaySine = math.sin(_leastRayDegrees * math.pi / 180);

/// One handle: which side it moves along each of the plane's axes. -1: the least one, 1: the greatest, 0: neither.
enum PlaneHandle {
  minMin(-1, -1),
  maxMin(1, -1),
  maxMax(1, 1),
  minMax(-1, 1),
  minX(-1, 0),
  maxX(1, 0),
  minY(0, -1),
  maxY(0, 1);

  final int x;
  final int y;

  const PlaneHandle(this.x, this.y);

  bool get isCorner => x != 0 && y != 0;

  /// Where on [extent] it is.
  (double, double) on(PlaneExtent extent) => (_along(x, extent.minX, extent.maxX), _along(y, extent.minY, extent.maxY));

  static double _along(int side, double min, double max) => side == 0 ? (min + max) / 2 : (side < 0 ? min : max);
}

/// Where the handles of [plane] are on the screen. None for a plane seen nearly edge on; one behind the camera is left out.
Map<PlaneHandle, Offset> planeHandlePlaces(Camera camera, Size viewSize, ResolvedPlaneGeometry plane, {vm.Matrix4? focus}) {
  if (viewSize.isEmpty || _isEdgeOn(camera, plane, focus)) return const {};
  final places = <PlaneHandle, Offset>{};
  for (final handle in PlaneHandle.values) {
    if (!handle.isCorner && !_sideIsLong(places, handle)) continue;
    final (x, y) = handle.on(plane.extent);
    final at = worldToScreenFocused(camera, viewSize, focus, plane.pointAt(x, y));
    if (at != null) places[handle] = at;
  }
  return places;
}

/// Whether the side that [handle] is in the middle of is long enough on the screen, by its corners in [corners]. One that runs behind the
/// camera is.
bool _sideIsLong(Map<PlaneHandle, Offset> corners, PlaneHandle handle) {
  final ends = [
    for (final corner in PlaneHandle.values)
      if (corner.isCorner && (handle.x != 0 ? corner.x == handle.x : corner.y == handle.y)) corners[corner],
  ];
  final a = ends.first, b = ends.last;
  return a == null || b == null || (a - b).distance >= kPlaneSideHandleMinPx;
}

bool _isEdgeOn(Camera camera, ResolvedPlaneGeometry plane, vm.Matrix4? focus) {
  final normal = focus == null ? plane.normal : focus.rotated3(plane.normal);
  final extent = plane.extent;
  final middle = plane.pointAt((extent.minX + extent.maxX) / 2, (extent.minY + extent.maxY) / 2);
  final sight = camera is OrthographicCamera ? camera.forward : (focus == null ? middle : focus.transformed3(middle)) - camera.position;
  return sight.normalized().dot(normal.normalized()).abs() < _edgeOnSine;
}

/// The handle of [places] taken by a press at [at]: the nearest within reach, a corner before a side.
PlaneHandle? hitTestPlaneHandles(Map<PlaneHandle, Offset> places, Offset at, {required bool touch}) {
  final reach = touch ? kPlaneHandleTouchReachPx : kPlaneHandleMouseReachPx;
  PlaneHandle? best;
  var bestDistance = double.infinity;
  for (final MapEntry(key: handle, value: place) in places.entries) {
    final distance = (place - at).distance;
    if (distance > reach) continue;
    if (best == null || (handle.isCorner && !best.isCorner) || (handle.isCorner == best.isCorner && distance < bestDistance)) {
      best = handle;
      bestDistance = distance;
    }
  }
  return best;
}

/// A drag of one handle. The place is where the pointer's ray meets the plane, counted from where the handle was taken, so that it does not
/// jump under the finger.
class PlaneResizeDrag {
  final String featureId;
  final PlaneHandle handle;

  /// The plane as it was when the drag began.
  final ResolvedPlaneGeometry plane;
  final (double, double) _grabbed;
  final double _minWidth;
  final double _minHeight;
  final bool _orthographic;

  PlaneResizeDrag._(this.featureId, this.handle, this.plane, this._grabbed, this._minWidth, this._minHeight, this._orthographic);

  /// [ray]: the pointer's, in the plane's own frame ([localRayFromWorldRay]). Null when it does not meet the plane.
  static PlaneResizeDrag? begin(
    String featureId,
    PlaneHandle handle,
    ResolvedPlaneGeometry plane, {
    required vm.Ray ray,
    required Camera camera,
    required Size viewSize,
    vm.Matrix4? focus,
  }) {
    final orthographic = camera is OrthographicCamera;
    final grabbed = _meet(ray, plane, orthographic: orthographic);
    if (grabbed == null) return null;
    final (x, y) = handle.on(plane.extent);
    double leastSide(double side, vm.Vector3 axis) {
      final least = math.max(kPlaneMinSide, _lengthOf(kPlaneMinSidePx, camera, viewSize, plane.pointAt(x, y), axis, focus) ?? 0);
      return math.min(side, least); // One that is shorter already stays as it is until it is made longer.
    }

    return PlaneResizeDrag._(
      featureId, handle, plane, grabbed, leastSide(plane.extent.width, plane.xAxis), leastSide(plane.extent.height, plane.yAxis), orthographic);
  }

  /// The size with the pointer at [ray]; null while the ray does not meet the plane, and the last size stays.
  PlaneExtent? extentAt(vm.Ray ray) {
    final at = _meet(ray, plane, orthographic: _orthographic);
    if (at == null) return null;
    final (dx, dy) = (at.$1 - _grabbed.$1, at.$2 - _grabbed.$2);
    final from = plane.extent;
    if (dx == 0 && dy == 0) return from;
    // The side opposite stays, and is never passed.
    return PlaneExtent(
      handle.x < 0 ? math.min(_tidy(from.minX + dx), from.maxX - _minWidth) : from.minX,
      handle.y < 0 ? math.min(_tidy(from.minY + dy), from.maxY - _minHeight) : from.minY,
      handle.x > 0 ? math.max(_tidy(from.maxX + dx), from.minX + _minWidth) : from.maxX,
      handle.y > 0 ? math.max(_tidy(from.maxY + dy), from.minY + _minHeight) : from.maxY,
    );
  }

  /// To a ten-thousandth of a mm: the rays are in single precision.
  static double _tidy(double value) => (value * 1e4).round() / 1e4;
}

/// Where [ray] meets [plane], along its axes. Null behind the ray's start, where they are all but parallel, and for a ray that is no number
/// (a camera zoomed in as far as single precision goes). An [orthographic] ray has no start: it begins where the depth range does, and what is
/// behind that is under the pointer all the same.
(double, double)? _meet(vm.Ray ray, ResolvedPlaneGeometry plane, {required bool orthographic}) {
  final along = ray.direction.normalized();
  final facing = along.dot(plane.normal);
  if (!(facing.abs() >= _leastRaySine)) return null;
  final t = (plane.origin - ray.origin).dot(plane.normal) / facing;
  if (t < 0 && !orthographic) return null;
  final from = ray.origin + along * t - plane.origin;
  final (x, y) = (from.dot(plane.xAxis), from.dot(plane.yAxis));
  return x.isFinite && y.isFinite ? (x, y) : null;
}

/// How long [pixels] on the screen are along [axis] at [point] of a plane. Null behind the camera, or when the axis points at the viewer.
double? _lengthOf(double pixels, Camera camera, Size viewSize, vm.Vector3 point, vm.Vector3 axis, vm.Matrix4? focus) {
  final world = focus == null ? point : focus.transformed3(point);
  final step = math.max(1e-6, (camera.position - world).length * 1e-3);
  final from = worldToScreenFocused(camera, viewSize, focus, point);
  final to = worldToScreenFocused(camera, viewSize, focus, point + axis * step);
  if (from == null || to == null) return null;
  final distance = (to - from).distance;
  return distance < 1e-9 ? null : pixels * step / distance;
}

/// How far on the screen [point], in the drawn rectangle of [plane], is from the nearest of its sides. Null when that side is behind the
/// camera: it is nowhere near.
double? planeBorderDistancePx(Camera camera, Size viewSize, ResolvedPlaneGeometry plane, vm.Vector3 point, {vm.Matrix4? focus}) {
  final at = worldToScreenFocused(camera, viewSize, focus, point);
  if (at == null) return null;
  final from = point - plane.origin;
  final (x, y) = (from.dot(plane.xAxis), from.dot(plane.yAxis));
  final extent = plane.extent;
  double? least;
  for (final (side, axis, length) in [
    (plane.pointAt(extent.minX, y), plane.yAxis, (x - extent.minX).abs()),
    (plane.pointAt(extent.maxX, y), plane.yAxis, (extent.maxX - x).abs()),
    (plane.pointAt(x, extent.minY), plane.xAxis, (y - extent.minY).abs()),
    (plane.pointAt(x, extent.maxY), plane.xAxis, (extent.maxY - y).abs()),
  ]) {
    final foot = worldToScreenFocused(camera, viewSize, focus, side);
    if (foot == null) continue;
    // Square to the side in the plane is not so on the screen: the distance is to the line it is drawn as.
    final further = worldToScreenFocused(camera, viewSize, focus, side + axis * math.max(length, 1e-6));
    final line = further == null ? Offset.zero : further - foot;
    final gap = at - foot;
    final distance = line.distance < 1e-9 ? gap.distance : (gap.dx * line.dy - gap.dy * line.dx).abs() / line.distance;
    if (least == null || distance < least) least = distance;
  }
  return least;
}

/// Paints the handles at [places], the one [held] in a drag filled.
class PlaneHandlesPainter extends CustomPainter {
  final Map<PlaneHandle, Offset> places;
  final PlaneHandle? held;

  /// The amber of the made planes, dark enough to be seen on their own fill.
  static const Color colour = Color(0xFFB26A00);
  static const Color fill = Color(0xFFFFFFFF);

  const PlaneHandlesPainter({required this.places, this.held});

  @override
  void paint(Canvas canvas, Size size) {
    for (final MapEntry(key: handle, value: place) in places.entries) {
      final square = Rect.fromCenter(center: place, width: kPlaneHandlePx, height: kPlaneHandlePx);
      canvas.drawRect(square, Paint()..color = handle == held ? colour : fill);
      canvas.drawRect(
        square.deflate(1),
        Paint()
          ..color = colour
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2,
      );
    }
  }

  @override
  bool shouldRepaint(PlaneHandlesPainter old) => old.held != held || !_same(old.places, places);

  static bool _same(Map<PlaneHandle, Offset> a, Map<PlaneHandle, Offset> b) =>
      a.length == b.length && a.entries.every((e) => b[e.key] == e.value);
}
