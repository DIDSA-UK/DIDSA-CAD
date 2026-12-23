/// The sums behind the plate picture: its grid, its camera, and putting plate points on the screen. No drawing here.
///
/// The scene is in plate millimetres: x to the right, y to the back, z up. The front is the side with the smallest y.
library;

import 'dart:math' as math;
import 'dart:ui';

import 'package:vector_math/vector_math.dart' as vm;

import '../viewport3d/orbit_camera.dart';
import 'slicer_api.dart' show PlatePoint;

const double kGridStepMm = 10;

class PlateBounds {
  const PlateBounds(this.minX, this.minY, this.maxX, this.maxY);

  factory PlateBounds.of(List<PlatePoint> outline) {
    var minX = double.infinity, minY = double.infinity, maxX = double.negativeInfinity, maxY = double.negativeInfinity;
    for (final p in outline) {
      minX = math.min(minX, p.x);
      minY = math.min(minY, p.y);
      maxX = math.max(maxX, p.x);
      maxY = math.max(maxY, p.y);
    }
    return PlateBounds(minX, minY, maxX, maxY);
  }

  final double minX;
  final double minY;
  final double maxX;
  final double maxY;

  double get width => maxX - minX;
  double get depth => maxY - minY;
  PlatePoint get centre => (x: (minX + maxX) / 2, y: (minY + maxY) / 2);
}

/// Where a ray from the screen meets the level [z], or null when it never comes down (or up) to it.
PlatePoint? rayAtHeight(vm.Ray ray, double z) {
  final fall = ray.direction.z;
  if (fall.abs() < 1e-9) return null;
  final t = (z - ray.origin.z) / fall;
  return t <= 0 ? null : (x: ray.origin.x + ray.direction.x * t, y: ray.origin.y + ray.direction.y * t);
}

/// Pulls a part's middle into line with the plate's, each way on its own, when it is within [within] mm.
({PlatePoint at, bool x, bool y}) alignTo(PlatePoint middle, PlatePoint at, double within) {
  final x = (at.x - middle.x).abs() <= within, y = (at.y - middle.y).abs() <= within;
  return (at: (x: x ? middle.x : at.x, y: y ? middle.y : at.y), x: x, y: y);
}

/// The ring turns a part in steps of this many degrees. Any other angle is typed.
const double kRingStep = 15;

/// The angle the ring gives: from [start], by how far the finger has gone round, on the nearest step.
double ringAngle(double start, double from, double to) => ((start + (to - from) * 180 / math.pi) / kRingStep).roundToDouble() * kRingStep;

/// How far a point on the screen is from a closed line on it.
double distanceToRing(List<Offset> ring, Offset p) {
  var nearest = double.infinity;
  for (var i = 0; i < ring.length; i++) {
    final a = ring[i], ab = ring[(i + 1) % ring.length] - a;
    final along = ab.distanceSquared == 0 ? 0.0 : (((p - a).dx * ab.dx + (p - a).dy * ab.dy) / ab.distanceSquared).clamp(0.0, 1.0);
    nearest = math.min(nearest, (p - a - ab * along).distance);
  }
  return nearest;
}

typedef PlateLine = ({PlatePoint a, PlatePoint b});

/// The grid lines inside [outline], every [step] mm, whatever its shape. A line that only runs along an edge is left out.
List<PlateLine> plateGrid(List<PlatePoint> outline, {double step = kGridStepMm}) {
  final bounds = PlateBounds.of(outline);
  final lines = <PlateLine>[];
  void run({required double from, required double to, required bool alongY}) {
    for (var i = (from / step).floor() + 1; i * step < to - 1e-6; i++) {
      final at = i * step;
      final cuts = <double>[];
      for (var k = 0; k < outline.length; k++) {
        final p = outline[k], q = outline[(k + 1) % outline.length];
        final (pa, pb) = alongY ? (p.x, p.y) : (p.y, p.x);
        final (qa, qb) = alongY ? (q.x, q.y) : (q.y, q.x);
        // Half open, so that a line through a corner counts it once.
        if ((pa <= at) != (qa <= at)) cuts.add(pb + (qb - pb) * (at - pa) / (qa - pa));
      }
      cuts.sort();
      for (var k = 0; k + 1 < cuts.length; k += 2) {
        lines.add(alongY ? (a: (x: at, y: cuts[k]), b: (x: at, y: cuts[k + 1])) : (a: (x: cuts[k], y: at), b: (x: cuts[k + 1], y: at)));
      }
    }
  }

  run(from: bounds.minX, to: bounds.maxX, alongY: true);
  run(from: bounds.minY, to: bounds.maxY, alongY: false);
  return lines;
}

/// How near the printer's height limit a part must come before the limit is drawn.
const double kNearHeightLimit = 0.8;

bool showsHeightLimit(double topMm, double heightMm) => topMm > heightMm * kNearHeightLimit;

/// Plate points on the screen, with whatever is behind the camera cut away: a plain divide would fold it back into the picture.
class PlateProjector {
  PlateProjector(OrbitCamera camera, this.size) : _view = camera.cameraFor(size).getViewTransform(size);

  final Size size;
  final vm.Matrix4 _view;

  static const double _nearest = 1e-3;

  vm.Vector4 _clip(vm.Vector3 p) => _view.transformed(vm.Vector4(p.x, p.y, p.z, 1));

  Offset _screen(vm.Vector4 c) => Offset((c.x / c.w + 1) / 2 * size.width, (1 - c.y / c.w) / 2 * size.height);

  Offset? point(vm.Vector3 p) {
    final c = _clip(p);
    return c.w < _nearest ? null : _screen(c);
  }

  (Offset, Offset)? line(vm.Vector3 a, vm.Vector3 b) {
    final cut = _inFront([_clip(a), _clip(b)], closed: false);
    return cut.length < 2 ? null : (_screen(cut.first), _screen(cut.last));
  }

  /// The visible part of a polygon. Empty when all of it is behind the camera.
  List<Offset> polygon(Iterable<vm.Vector3> points) => [for (final c in _inFront([for (final p in points) _clip(p)], closed: true)) _screen(c)];

  static List<vm.Vector4> _inFront(List<vm.Vector4> points, {required bool closed}) {
    final out = <vm.Vector4>[];
    for (var i = 0; i < points.length; i++) {
      final p = points[i];
      if (p.w >= _nearest) out.add(p);
      if (!closed && i == points.length - 1) break;
      final q = points[(i + 1) % points.length];
      if ((p.w >= _nearest) != (q.w >= _nearest)) out.add(p + (q - p) * ((_nearest - p.w) / (q.w - p.w)));
    }
    return out;
  }
}

/// Looks at the plate as at a table: a drag turns it about the upright axis and tilts it, and the plate never rolls over or shows its
/// underside.
class PlateCamera {
  PlateCamera() {
    _aim();
  }

  final OrbitCamera orbit = OrbitCamera()..isPerspective = true;

  static const double _startTurn = -2.05; // from in front and a little to the left
  static const double _startTilt = 0.62;
  static const double minTilt = 0.02;
  static const double maxTilt = math.pi / 2;

  double _turn = _startTurn;
  double _tilt = _startTilt;

  double get turn => _turn;
  double get tilt => _tilt;

  void turnBy(double dx, double dy) {
    _turn = (_turn - dx * OrbitCamera.orbitSensitivity) % (2 * math.pi);
    _tilt = (_tilt + dy * OrbitCamera.orbitSensitivity).clamp(minTilt, maxTilt);
    _aim();
  }

  /// Written out rather than worked out from an "up" direction, which has no answer when looking straight down.
  void _aim() {
    final right = vm.Vector3(-math.sin(_turn), math.cos(_turn), 0);
    final back = vm.Vector3(math.cos(_tilt) * math.cos(_turn), math.cos(_tilt) * math.sin(_turn), math.sin(_tilt));
    orbit.orientation = vm.Quaternion.fromRotation(vm.Matrix3.columns(right, back.cross(right), back)).conjugated();
  }

  /// Shows the whole plate, from the direction it is seen from now, or from the front again with [fromFront].
  void showPlate(PlateBounds plate, double heightMm, Size size, {bool fromFront = false}) {
    if (fromFront) {
      _turn = _startTurn;
      _tilt = _startTilt;
      _aim();
    }
    final radius = math.sqrt(plate.width * plate.width + plate.depth * plate.depth) / 2;
    final centre = vm.Vector3(plate.centre.x, plate.centre.y, 0);
    orbit
      ..setTarget(centre)
      ..setZoomBoundsForRadius(math.max(radius, heightMm), center: centre)
      // The plate is flat and seen at a slant, so a ball round it would leave it small in the picture.
      ..frameRadius(radius * 0.93, size);
  }
}
