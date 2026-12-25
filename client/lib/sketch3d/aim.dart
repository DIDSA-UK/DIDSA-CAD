import 'package:vector_math/vector_math_64.dart';

/// Where the user points: a ray into the sketch. All the drawing rules know, so that a finger, a mouse and a VR controller are the same.
///
/// [origin] must be in front of everything that can be caught: something behind it is measured from [origin] itself, which is right for the tip
/// of a controller and not for a camera.
class Aim {
  Aim({required this.origin, required Vector3 direction, required Vector3 right, required Vector3 up, required this.reach})
      : direction = direction.normalized() {
    final d = this.direction;
    this.right = (right - d * d.dot(right))..normalize();
    this.up = (up - d * d.dot(up) - this.right * this.right.dot(up))..normalize();
  }

  /// A reach that grows evenly with depth: a flat view has [perMm] 0, a camera or a laser [at0] 0 or a little more.
  Aim.even({required Vector3 origin, required Vector3 direction, required Vector3 right, required Vector3 up, required double at0, double perMm = 0})
      : this(origin: origin, direction: direction, right: right, up: up, reach: (depth) => at0 + perMm * depth);

  final Vector3 origin;
  final Vector3 direction;

  /// The viewer's right and up, made square to the ray.
  late final Vector3 right;
  late final Vector3 up;

  /// How near the ray must pass to a point at this depth to catch it, in mm. Everything else is a share of it ([Reach]).
  final double Function(double depth) reach;

  double depthOf(Vector3 p) {
    final depth = (p - origin).dot(direction);
    return depth > 0 ? depth : 0;
  }

  double reachAt(Vector3 p) => reach(depthOf(p));

  /// From [p] to the ray, square to the ray, in mm.
  Vector3 fromPoint(Vector3 p) => origin + direction * depthOf(p) - p;

  /// How far the ray passes from [p], in reaches.
  double gap(Vector3 p) => fromPoint(p).length / reachAt(p);

  /// Where the ray is as seen from [p]: to the right and up, in reaches.
  Vector2 seenFrom(Vector3 p) {
    final d = fromPoint(p), r = reachAt(p);
    return Vector2(d.dot(right) / r, d.dot(up) / r);
  }

  /// [direction] without what points along the ray: its length is how much of the direction can be seen.
  Vector3 seen(Vector3 direction) => direction - this.direction * this.direction.dot(direction);

  /// How far along [unit] from [from] the ray comes nearest.
  double along(Vector3 from, Vector3 unit) {
    final s = seen(unit), l2 = s.length2;
    if (l2 < 1e-12) return 0;
    final q = (origin - from).dot(s) / l2;
    return (from + unit * q - origin).dot(direction) >= 0 ? q : (origin - from).dot(unit);
  }
}

/// How near is near enough, as shares of a reach. A reach is 16 pixels in the clickable model, whose numbers these are.
abstract final class Reach {
  static const double point = 1;
  static const double middle = 14 / 16;
  static const double line = 11 / 16;

  /// A point off the plane or the locked axis, and where a line meets the axis or passes through the plane.
  static const double meets = 14 / 16;
  static const double levelOnAxis = 11 / 16;
  static const double levelOnPlane = 9 / 16;

  /// Nearer than this to the end of the line the user has not pointed anywhere: a tap finishes.
  static const double still = 9 / 16;

  /// A length by eye is rounded to the first 1, 2 or 5 that is at least this long.
  static const double step = 6 / 16;
  static const double stepOnLine = 5 / 16;

  /// Moving this far while digits are typed takes a new direction.
  static const double turns = 14 / 16;
}
