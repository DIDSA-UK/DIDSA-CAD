import 'dart:math' as math;

import 'package:vector_math/vector_math_64.dart';

import '../api/document_api_client.dart' show PlaneRefDto;

/// The app is Y up. X is axis 0, Y 1, Z 2.
const List<String> axisNames = ['X', 'Y', 'Z'];

/// The axes as the server writes them.
const List<String> axisKeys = ['x', 'y', 'z'];

/// The plane square to each axis, as a `slope` names it.
const List<String> planeNames = ['right', 'top', 'front'];

/// The same for the user. The app names its planes by their axes; only the view cube says Front, Right and Top.
const List<String> planeWords = ['YZ', 'XZ', 'XY'];

/// Two places closer than this (mm) are one place.
const double samePlace = 0.01;

Vector3 axisVector(int axis, [double sign = 1]) => Vector3.zero()..[axis] = sign;

/// The axis [v] runs along, or null.
int? axisOf(Vector3 v, [double tolerance = samePlace]) {
  int? axis;
  for (var k = 0; k < 3; k++) {
    if (v[k].abs() <= tolerance) continue;
    if (axis != null) return null;
    axis = k;
  }
  return axis;
}

/// [step] rounded up to 1, 2 or 5 times a power of ten.
double niceStep(double step) {
  if (!(step > 0) || !step.isFinite) return 1;
  final e = math.pow(10, (math.log(step) / math.ln10).floor()).toDouble();
  final f = step / e;
  const over = 1 + 1e-9;
  return (f <= 1 * over ? 1 : f <= 2 * over ? 2 : f <= 5 * over ? 5 : 10) * e;
}

/// [v] to the nearest whole [step], without the last-digit noise of multiplying.
double roundTo(double v, double step) => double.parse(((v / step).round() * step).toStringAsFixed(6));

/// 1200 as "1200", 0.5 as "0.5": at most [digits] decimals and no trailing noughts.
String plainNumber(double v, [int digits = 1]) {
  var s = v.toStringAsFixed(digits);
  if (s.contains('.')) s = s.replaceFirst(RegExp(r'\.?0+$'), '');
  return s == '-0' ? '0' : s;
}

/// Where [p] is along a to b (0 to 1) when it lies on that piece, else null.
double? placeOnPiece(Vector3 p, Vector3 a, Vector3 b) {
  final d = b - a, l = d.length;
  if (l <= samePlace) return null;
  final t = (p - a).dot(d) / (l * l);
  if (t * l < -samePlace || (t - 1) * l > samePlace) return null;
  return (a + d * t).distanceTo(p) <= samePlace ? t : null;
}

/// A plane the user picked to draw on. [across] and [up] are the two directions typed numbers go in.
class SketchPlane {
  const SketchPlane._(this.name, this.normal, this.across, this.up, {this.at, this.ref});

  static final SketchPlane front = SketchPlane._('XY', Vector3(0, 0, 1), Vector3(1, 0, 0), Vector3(0, 1, 0));
  static final SketchPlane right = SketchPlane._('YZ', Vector3(1, 0, 0), Vector3(0, 0, 1), Vector3(0, 1, 0));
  static final SketchPlane top = SketchPlane._('XZ', Vector3(0, 1, 0), Vector3(1, 0, 0), Vector3(0, 0, 1));

  /// In the order Tab steps through them.
  static final List<SketchPlane> main = [front, right, top];

  /// A plane or flat face of the part. "Across" is level in it and "up" is the way up it; one that faces as XY, YZ or XZ does has
  /// their directions.
  factory SketchPlane.picked({required Vector3 at, required Vector3 normal, required PlaneRefDto ref, String name = 'picked'}) {
    final n = normal.normalized();
    final k = axisOf(n, 1e-6);
    if (k != null) {
      final m = main.firstWhere((p) => p.normal[k] != 0);
      return SketchPlane._(name, m.normal, m.across, m.up, at: at, ref: ref);
    }
    var across = Vector3(0, 1, 0).cross(n)..normalize();
    if (across.x < -1e-9 || across.x.abs() <= 1e-9 && across.z < 0) across = -across;
    var up = n.cross(across)..normalize();
    if (up.y < 0) up = -up;
    return SketchPlane._(name, n, across, up, at: at, ref: ref);
  }

  final String name;
  final Vector3 normal;
  final Vector3 across;
  final Vector3 up;

  /// A place on it, and what of the part it is. Null for XY, YZ and XZ, which go through whatever point is being drawn from.
  final Vector3? at;
  final PlaneRefDto? ref;

  /// The axis it is square to, or null for a sloping one.
  int? get axis => axisOf(normal, 1e-6);

  double heightOf(Vector3 p, Vector3 through) => (p - through).dot(normal);

  bool holds(Vector3 p, Vector3 through) => heightOf(p, through).abs() <= samePlace;
}

/// The directions a new point can no longer move in: tells whether a relation fixes anything that nothing before it fixed.
class HeldDirections {
  final List<Vector3> _square = [];

  bool get isFull => _square.length == 3;

  /// Holds [direction] too. False when it was held already.
  bool add(Vector3 direction) {
    if (direction.length < 1e-12) return false;
    final left = direction.normalized();
    for (final v in _square) {
      left.sub(v * left.dot(v));
    }
    if (left.length < 1e-6) return false;
    _square.add(left..normalize());
    return true;
  }
}

/// Two directions square to [d] and to each other.
List<Vector3> squareTo(Vector3 d) {
  final n = d.normalized();
  final k = [0, 1, 2].reduce((a, b) => n[a].abs() <= n[b].abs() ? a : b);
  final a = n.cross(axisVector(k))..normalize();
  return [a, n.cross(a)];
}
