/// What Pull, Mirror, Box frame, Split and a bend will make, to show before it is made. The server makes it (`backend/app/sketch3d/shapes.py`).
library;

import 'dart:math' as math;

import 'package:vector_math/vector_math_64.dart';

import 'geometry.dart';
import 'sketch_3d_state.dart';

/// The server takes no more lines in one sketch.
const int mostLines = 1000;

class Preview {
  const Preview({this.lines = const [], this.points = const []});

  static const Preview nothing = Preview();

  final List<(Vector3, Vector3)> lines;

  /// New points on a line that is there.
  final List<Vector3> points;

  bool get isEmpty => lines.isEmpty && points.isEmpty;

  /// Every place in it.
  Iterable<Vector3> get places => [for (final (a, b) in lines) ...[a, b], ...points];
}

/// The new lines so far, after those that are there: no line is laid over another, not even in part.
class _Laid {
  _Laid(Sketch3DState state) : most = mostLines - state.lines.length {
    for (final l in state.lines) {
      _there.add((state.placeOf(l.a)!, state.placeOf(l.b)!));
    }
  }

  final List<(Vector3, Vector3)> _there = [], made = [];

  /// One more than this many says enough.
  final int most;
  bool get isFull => made.length > most;

  void add(Vector3 a, Vector3 b) {
    if (!isFull && a.distanceTo(b) > samePlace && !_covers(a, b)) {
      made.add((a, b));
      _there.add((a, b));
    }
  }

  bool _covers(Vector3 a, Vector3 b) {
    // Plain numbers: this runs up to a million times for one move of the cursor.
    final length = a.distanceTo(b), ux = (b.x - a.x) / length, uy = (b.y - a.y) / length, uz = (b.z - a.z) / length;
    double? along(Vector3 p) {
      final x = p.x - a.x, y = p.y - a.y, z = p.z - a.z, t = x * ux + y * uy + z * uz;
      return x * x + y * y + z * z - t * t <= samePlace * samePlace ? t : null;
    }

    for (final (c, d) in _there) {
      final s = along(c);
      if (s == null) continue;
      final t = along(d);
      if (t != null && math.min(math.max(s, t), length) - math.max(math.min(s, t), 0) > samePlace) return true;
    }
    return false;
  }
}

/// [lines] pulled by [step], [copies] times, and with [join] their corners joined.
Preview pulled(Sketch3DState state, Iterable<String> lines, Vector3 step, {int copies = 1, bool join = true}) {
  final laid = _Laid(state), ends = <String, int>{}, all = [for (final id in lines) state.lineById(id)!];
  for (final l in all) {
    for (final end in [l.a, l.b]) {
      ends[end] = (ends[end] ?? 0) + 1;
    }
  }
  for (var n = 1; n <= copies && !laid.isFull; n++) {
    final to = step * n.toDouble(), from = step * (n - 1).toDouble();
    for (final l in all) {
      laid.add(state.placeOf(l.a)! + to, state.placeOf(l.b)! + to);
    }
    if (!join) continue;
    for (final e in ends.entries) {
      if (e.value > 1) laid.add(state.placeOf(e.key)! + from, state.placeOf(e.key)! + to);
    }
  }
  return Preview(lines: laid.made);
}

/// [lines] on the other side of [about], along [axis].
Preview mirrored(Sketch3DState state, Iterable<String> lines, int axis, Vector3 about) {
  final laid = _Laid(state);
  Vector3 across(String id) {
    final p = state.placeOf(id)!.clone();
    return p..[axis] = 2 * about[axis] - p[axis];
  }

  for (final id in lines) {
    final l = state.lineById(id)!;
    laid.add(across(l.a), across(l.b));
  }
  return Preview(lines: laid.made);
}

/// A box frame from [at], as far as [reach] says along X, Y and Z. While some of that is still 0 it is flat, or one line.
Preview boxed(Sketch3DState state, Vector3 at, Vector3 reach, {bool feet = true}) {
  final laid = _Laid(state);
  for (var corner = 0; corner < 8; corner++) {
    final from = Vector3(_out(corner, 0, reach), _out(corner, 1, reach), _out(corner, 2, reach));
    for (var k = 0; k < 3; k++) {
      if (corner & (1 << k) != 0 || !feet && k != 1 && corner & 2 == 0) continue;
      laid.add(at + from, at + from + axisVector(k, reach[k]));
    }
  }
  return Preview(lines: laid.made);
}

double _out(int corner, int k, Vector3 reach) => corner & (1 << k) == 0 ? 0 : reach[k];

/// Places that split a to b into [bays].
Preview splitInto(Vector3 a, Vector3 b, int bays) => Preview(points: [for (var n = 1; n < bays; n++) a + (b - a) * (n / bays)]);

/// How many bays it takes for none to be wider than [widest].
int baysFor(double length, double widest) => math.max(1, (length / widest - 1e-6).ceil());
