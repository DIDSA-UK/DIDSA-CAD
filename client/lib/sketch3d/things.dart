/// The relations and sizes of a 3D sketch: their names for the user, what a size is now, and which ones fit what is selected.
library;

import 'dart:math' as math;

import 'package:vector_math/vector_math_64.dart';

import 'geometry.dart';
import 'sketch_3d_state.dart';

/// The sketcher's word for moving on without drawing. The owner is choosing another.
const String walkWord = 'Walk';

/// The level direction and the other one of each plane a `slope` can be measured in.
const Map<String, (int, int)> slopeAxes = {'front': (0, 1), 'right': (2, 1), 'top': (0, 2)};

/// For the user, the plane a slope calls [key].
String planeWordOf(String key) {
  final n = planeNames.indexOf(key);
  return n < 0 ? key : planeWords[n];
}

List<int> _axesIn(String names) => [for (var k = 0; k < 3; k++) if (names.contains(axisKeys[k])) k];
String _keysOf(Iterable<int> axes) => [for (var k = 0; k < 3; k++) if (axes.contains(k)) axisKeys[k]].join();
List<int> _others(int axis) => [0, 1, 2]..remove(axis);

/// The line that a relation or size between two points is about, if they are its ends.
Sketch3DLine? _lineOf(Sketch3DState state, List<String> points) => points.length == 2 ? state.lineBetween(points[0], points[1]) : null;

/// "Along X", "Parallel": what a relation says.
String relationWords(Sketch3DState state, Sketch3DRelation r) {
  final fixed = r.part?.plane?.fixedPlane;
  switch (r.kind) {
    case 'same':
      final axes = _axesIn(r.axes);
      if (axes.length == 3) return r.points.contains(originId) ? 'On the origin' : 'Joined';
      if (_lineOf(state, r.points) != null) {
        if (axes.length == 2) return 'Along ${_axisLeft(axes)}';
        final there = r.points.every((id) => state.placeOf(id)![axes.single].abs() <= samePlace);
        return '${there ? 'On' : 'Parallel to'} the ${planeWords[axes.single]} plane';
      }
      if (axes.length == 2) return 'In line along ${_axisLeft(axes)}';
      return r.points.contains(originId) ? 'On the ${planeWords[axes.single]} plane' : 'Same ${axisNames[axes.single]}';
    case 'on_line':
      return 'On a line';
    case 'middle':
      return r.lines.isEmpty ? 'Halfway between two points' : 'On the middle of a line';
    case 'parallel':
      return 'Parallel';
    case 'square':
      return 'Square';
    case 'in_line':
      return 'In one line';
    case 'equal':
      return 'Equal length';
    case 'in_plane':
      return fixed == null ? 'On a plane of the part' : 'On the $fixed plane';
    case 'beside':
      return fixed == null ? 'Parallel to a plane of the part' : 'Parallel to the $fixed plane';
    case 'square_to':
      return fixed == null ? 'Square to a plane of the part' : 'Square to the $fixed plane';
    case 'on_edge':
      return 'On an edge of the part';
    case 'follow':
      return r.part?.vertex != null
          ? 'On a corner of the part'
          : r.part?.circleCentre != null
              ? 'On the centre of a round edge'
              : 'On the middle of an edge';
    case 'pinned':
      return 'Pinned';
    case 'mirror':
      return 'Mirrored along ${r.axes.toUpperCase()}';
    default:
      return r.kind;
  }
}

String _axisLeft(List<int> two) => axisNames[3 - two[0] - two[1]];

/// "Length", "Slope on XY": what a size is of.
String sizeName(Sketch3DSize z) => switch (z.kind) {
      'length' => 'Length',
      'along' when z.points.contains(originId) => '${z.axis.toUpperCase()} from the origin',
      'along' => 'Distance along ${z.axis.toUpperCase()}',
      'slope' => 'Slope on ${planeWordOf(z.plane)}',
      'angle' => 'Angle',
      'to_line' => 'Distance to a line',
      'to_plane' => z.part?.plane?.fixedPlane == null ? 'Distance to a plane of the part' : 'Distance to the ${z.part!.plane!.fixedPlane} plane',
      _ => z.kind,
    };

bool isAngle(Sketch3DSize z) => z.kind == 'slope' || z.kind == 'angle';

/// "600 mm", "30°", or with [ratio] a slope as "1 in 5".
String sizeValue(Sketch3DSize z, {bool ratio = false}) {
  if (z.kind == 'slope' && ratio) return '1 in ${plainNumber(ratioOf(z.value), 2)}';
  return isAngle(z) ? '${plainNumber(z.value, 2)}°' : '${plainNumber(z.value, 2)} mm';
}

String sizeWords(Sketch3DSize z, {bool ratio = false}) => '${sizeName(z)}, ${sizeValue(z, ratio: ratio)}';

/// The n of a slope of "1 in n".
double ratioOf(double degrees) => 1 / math.tan(degrees * math.pi / 180);
double degreesOf(double n) => math.atan(1 / n) * 180 / math.pi;

/// Both lines as (from, to) for the angle between them: away from a corner they share, or each from `a` to `b`. As the server does.
((String, String), (String, String)) outward(Sketch3DLine one, Sketch3DLine two) {
  for (final corner in [one.a, one.b]) {
    if (corner != two.a && corner != two.b) continue;
    return ((corner, corner == one.a ? one.b : one.a), (corner, corner == two.a ? two.b : two.a));
  }
  return ((one.a, one.b), (two.a, two.b));
}

/// The place on the endless line through [a] and [b] that is nearest to [p].
Vector3 footOn(Vector3 p, Vector3 a, Vector3 b) {
  final d = b - a, l = d.length2;
  return l == 0 ? a : a + d * ((p - a).dot(d) / l);
}

/// The axis square to one of the app's own planes, or null for a plane that only the server knows the place of.
int? fixedPlaneAxis(Sketch3DSize z) {
  final n = planeWords.indexOf(z.part?.plane?.fixedPlane ?? '');
  return n < 0 ? null : n;
}

/// What [z] would be where the points are now, or null when only the server can tell.
double? measured(Sketch3DState state, Sketch3DSize z) {
  final points = [for (final id in z.points) state.placeOf(id)];
  final lines = [for (final id in z.lines) state.lineById(id)];
  if (points.contains(null) || lines.contains(null)) return null;
  Vector3 way(int i) => state.placeOf(lines[i]!.b)! - state.placeOf(lines[i]!.a)!;
  switch (z.kind) {
    case 'length':
      return way(0).length;
    case 'along':
      final k = axisKeys.indexOf(z.axis);
      return (points[1]![k] - points[0]![k]).abs();
    case 'slope':
      final d = way(0);
      final (level, other) = slopeAxes[z.plane]!;
      return math.atan2(d[other].abs(), d[level].abs()) * 180 / math.pi;
    case 'angle':
      final (one, two) = outward(lines[0]!, lines[1]!);
      final d = state.placeOf(one.$2)! - state.placeOf(one.$1)!, e = state.placeOf(two.$2)! - state.placeOf(two.$1)!;
      return math.atan2(d.cross(e).length, d.dot(e)) * 180 / math.pi;
    case 'to_line':
      return points[0]!.distanceTo(footOn(points[0]!, state.placeOf(lines[0]!.a)!, state.placeOf(lines[0]!.b)!));
    case 'to_plane':
      final k = fixedPlaneAxis(z);
      return k == null ? null : points[0]![k].abs();
    default:
      return null;
  }
}

/// The points and lines of a selection.
({List<String> points, List<Sketch3DLine> lines}) partsOf(Sketch3DState state, Iterable<String> selection) => (
      points: [for (final id in selection) if (state.placeOf(id) != null) id],
      lines: [for (final id in selection) if (state.lineById(id) case final l?) l],
    );

bool _sameSet(List<String> a, List<String> b) => a.length == b.length && a.toSet().containsAll(b);

/// The size of [state] that measures the same thing as [z].
Sketch3DSize? sameSize(Sketch3DState state, Sketch3DSize z) {
  for (final s in state.sizes) {
    if (s.kind == z.kind && s.axis == z.axis && s.plane == z.plane && s.part == null && _sameSet(s.points, z.points) && _sameSet(s.lines, z.lines)) return s;
  }
  return null;
}

/// The relations and sizes that say something about what is selected, in the order of the sketch.
({List<Sketch3DRelation> relations, List<Sketch3DSize> sizes}) aboutSelection(Sketch3DState state, Iterable<String> selection) {
  final (:points, :lines) = partsOf(state, selection);
  final lineIds = {for (final l in lines) l.id}, pointIds = points.toSet();
  bool about(List<String> itsPoints, List<String> itsLines) =>
      itsLines.any(lineIds.contains) || itsPoints.any(pointIds.contains) || lineIds.contains(_lineOf(state, itsPoints)?.id);
  return (
    relations: [for (final r in state.relations) if (about(r.points, r.lines)) r],
    sizes: [for (final z in state.sizes) if (about(z.points, z.lines)) z],
  );
}

/// The sizes that what is selected can be given and does not have, each with what it is now.
List<Sketch3DSize> offeredSizes(Sketch3DState state, Iterable<String> selection) {
  final (:points, :lines) = partsOf(state, selection);
  final offers = <Sketch3DSize>[];
  void offer(Sketch3DSize z) {
    final now = measured(state, z);
    if (now == null || sameSize(state, z) != null) return;
    offers.add(Sketch3DSize(kind: z.kind, points: z.points, lines: z.lines, axis: z.axis, plane: z.plane, value: now));
  }

  void along(String a, String b, int k) {
    if (!state.fixed.shared(k, a, b)) offer(Sketch3DSize(kind: 'along', points: [a, b], axis: axisKeys[k], value: 0));
  }

  void line(Sketch3DLine l) {
    offer(Sketch3DSize(kind: 'length', lines: [l.id], value: 0));
    final d = state.placeOf(l.b)! - state.placeOf(l.a)!;
    if (axisOf(d) != null) return;
    for (final key in const ['front', 'right', 'top']) {
      final (level, other) = slopeAxes[key]!;
      if (d[level].abs() > samePlace && d[other].abs() > samePlace) offer(Sketch3DSize(kind: 'slope', lines: [l.id], plane: key, value: 0));
    }
    for (var k = 0; k < 3; k++) {
      if (d[k].abs() > samePlace) along(l.a, l.b, k);
    }
  }

  switch ((points.length, lines.length)) {
    case (0, 1):
      line(lines.single);
    case (1, 0) when points.single != originId:
      for (var k = 0; k < 3; k++) {
        along(originId, points.single, k);
      }
    case (2, 0):
      if (state.lineBetween(points[0], points[1]) case final l?) {
        line(l);
      } else {
        for (var k = 0; k < 3; k++) {
          along(points[0], points[1], k);
        }
      }
    case (1, 1) when !_isEnd(points.single, lines.single):
      offer(Sketch3DSize(kind: 'to_line', points: points, lines: [lines.single.id], value: 0));
    case (0, 2):
      final [one, two] = lines;
      final d = state.placeOf(one.b)! - state.placeOf(one.a)!, e = state.placeOf(two.b)! - state.placeOf(two.a)!;
      if (d.normalized().cross(e.normalized()).length > 1e-6) {
        offer(Sketch3DSize(kind: 'angle', lines: [one.id, two.id], value: 0));
      } else if (!_isEnd(one.a, two)) {
        final between = Sketch3DSize(kind: 'to_line', points: [one.a == originId ? one.b : one.a], lines: [two.id], value: 0);
        if (!_isEnd(between.points.single, two) && measured(state, between)! > samePlace) offer(between);
      }
  }
  return offers;
}

bool _isEnd(String point, Sketch3DLine l) => l.a == point || l.b == point;

/// The relations that can be put on what is selected. [isFree]: whether anything can still move a point. The server says so when the sketch
/// holds one already in some other way.
List<Sketch3DRelation> offeredRelations(Sketch3DState state, Iterable<String> selection, {bool Function(String pointId)? isFree}) {
  final (:points, :lines) = partsOf(state, selection);
  final offers = <Sketch3DRelation>[];
  void offer(String kind, {List<String> points = const [], List<Sketch3DLine> lines = const [], String axes = ''}) {
    final ids = [for (final l in lines) l.id];
    if (state.relations.any((r) => r.kind == kind && r.axes == axes && _sameSet(r.points, points) && _sameSet(r.lines, ids))) return;
    offers.add(Sketch3DRelation(kind: kind, points: points, lines: ids, axes: axes));
  }

  void line(Sketch3DLine l) {
    final d = state.placeOf(l.b)! - state.placeOf(l.a)!;
    // Along each axis, then on each plane.
    for (final axes in [_others(0), _others(1), _others(2), [2], [0], [1]]) {
      if (holdsLine(state, l, axes) case final left? when left.any((k) => d[k].abs() > samePlace)) offer('same', points: [l.a, l.b], axes: _keysOf(axes));
    }
  }

  switch ((points.length, lines.length)) {
    case (0, 1):
      line(lines.single);
    case (1, 0) when points.single != originId:
      if (isFree?.call(points.single) ?? true) offer('pinned', points: points);
    case (2, 0):
      if (state.lineBetween(points[0], points[1]) case final l?) {
        line(l);
        break;
      }
      final apart = [for (var k = 0; k < 3; k++) if (!state.fixed.shared(k, points[0], points[1])) k];
      if (apart.length > 1) {
        offer('same', points: points, axes: 'xyz');
      }
      for (final k in apart) {
        offer('same', points: points, axes: axisKeys[k]);
      }
    case (3, 0):
      final [a, b, middle] = _middleLast(state, points);
      offer('middle', points: [middle, a, b]);
      final d = state.placeOf(b)! - state.placeOf(a)!;
      final k = [0, 1, 2].reduce((i, j) => d[j].abs() > d[i].abs() ? j : i);
      offer('mirror', points: [a, b, middle], axes: axisKeys[k]);
    case (1, 1) when !_isEnd(points.single, lines.single):
      offer('on_line', points: points, lines: lines);
      offer('middle', points: points, lines: lines);
    case (0, 2):
      final [one, two] = lines;
      if (!_isEnd(one.a, two) && !_isEnd(one.b, two)) offer('parallel', lines: lines);
      offer('square', lines: lines);
      offer('in_line', lines: lines);
      offer('equal', lines: lines);
    case (0, > 2):
      offer('equal', lines: lines);
  }
  return offers;
}

/// The coordinates that are left free between the ends of [l] when they also share [axes]. Null when they share those already, or when that
/// would put the ends together.
List<int>? holdsLine(Sketch3DState state, Sketch3DLine l, List<int> axes) {
  final now = [for (var k = 0; k < 3; k++) if (state.fixed.shared(k, l.a, l.b)) k];
  if (axes.every(now.contains)) return null;
  final left = [for (var k = 0; k < 3; k++) if (!now.contains(k) && !axes.contains(k)) k];
  return left.isEmpty ? null : left;
}

/// Three points with the one nearest the middle of the other two last.
List<String> _middleLast(Sketch3DState state, List<String> three) {
  double off(int i) {
    final others = [for (var j = 0; j < 3; j++) if (j != i) state.placeOf(three[j])!];
    return state.placeOf(three[i])!.distanceTo((others[0] + others[1]) * 0.5);
  }

  final m = [0, 1, 2].reduce((i, j) => off(j) < off(i) - 1e-9 ? j : i);
  return [for (var i = 0; i < 3; i++) if (i != m) three[i], three[m]];
}

/// The relation that means the same as a size of 0 (or a slope of 90, or an angle of 180), which the server does not take. Null for a length:
/// a line can not have none.
Sketch3DRelation? relationInstead(Sketch3DState state, Sketch3DSize z, double value) {
  switch (z.kind) {
    case 'along':
      if (_lineOf(state, z.points) case final l? when holdsLine(state, l, [axisKeys.indexOf(z.axis)]) == null) return null;
      return Sketch3DRelation(kind: 'same', points: z.points, axes: z.axis);
    case 'slope':
      final l = state.lineById(z.lines.single), axes = slopeAxes[z.plane];
      if (l == null || axes == null) return null;
      final k = value < 45 ? axes.$2 : axes.$1;
      return holdsLine(state, l, [k]) == null ? null : Sketch3DRelation(kind: 'same', points: [l.a, l.b], axes: axisKeys[k]);
    case 'angle':
      final one = state.lineById(z.lines[0]), two = state.lineById(z.lines[1]);
      if (one == null || two == null) return null;
      return Sketch3DRelation(kind: _isEnd(one.a, two) || _isEnd(one.b, two) ? 'in_line' : 'parallel', lines: z.lines);
    case 'to_line':
      return Sketch3DRelation(kind: 'on_line', points: z.points, lines: z.lines);
    case 'to_plane':
      return Sketch3DRelation(kind: 'in_plane', points: z.points, part: z.part);
    default:
      return null;
  }
}
