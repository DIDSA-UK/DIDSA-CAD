import 'dart:convert';
import 'dart:math' as math;

import 'package:didsa_cad_client/sketch3d/geometry.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_state.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_steps.dart';
import 'package:vector_math/vector_math_64.dart';

/// What the real server would refuse.
class Refused implements Exception {
  Refused(this.type, this.why);

  final String type;
  final String why;

  @override
  String toString() => 'Refused $type: $why';
}

/// A small stand-in for `/edit`. It does not solve: it checks that everything the drawing rules send is already true where the points are,
/// that each inferred relation or size fixes something new, and does Pull and Mirror. Its rules are written from "Agreed between sessions".
class FakeSketchServer {
  FakeSketchServer([Sketch3DState? state, this.parts = const {}]) : state = state ?? Sketch3DState();

  Sketch3DState state;

  /// Places on the part, by the JSON of what refers to them: a point; the two ends of an edge; a place on a plane and its normal.
  final Map<String, List<Vector3>> parts;

  /// Inferred relations the sketch already implied, in every edit so far.
  final List<Sketch3DRelation> dropped = [];
  int _made = 0;

  ({Sketch3DState state, Map<int, List<String>> made}) edit(List<Sketch3DStep> steps) {
    // As it goes over the wire.
    steps = [for (final s in jsonDecode(jsonEncode(steps)) as List) s as Map<String, dynamic>];
    var now = state;
    final made = <int, List<String>>{};
    for (final (i, s) in steps.indexed) {
      switch (s['op']) {
        case 'add_relation':
          final r = Sketch3DRelation.fromJson(s);
          _check(now, r.id, r.points, r.lines);
          final rows = _relation(now, r);
          _isTrue(now, rows, '$s');
          if (_rank(now, [..._all(now), ...rows]) == _rank(now, _all(now))) {
            if (!r.inferred) throw Refused('already_implied', '$s');
            dropped.add(r);
            continue;
          }
          now = withDrawn(now, [s])!;
        case 'add_size':
          final z = Sketch3DSize.fromJson(s);
          _check(now, z.id, z.points, z.lines);
          if (!(z.value > 0)) throw Refused('invalid_step', 'no size may be 0: $s');
          final rows = _size(now, z);
          _isTrue(now, rows, '$s');
          if (_rank(now, [..._all(now), ...rows]) == _rank(now, _all(now))) throw Refused('already_implied', '$s');
          now = withDrawn(now, [s])!;
        case 'add_line':
          final l = Sketch3DLine.fromJson(s);
          _check(now, l.id, [l.a, l.b], const []);
          if (now.placeOf(l.a)!.distanceTo(now.placeOf(l.b)!) < samePlace) throw Refused('collapses_line', '$s');
          now = withDrawn(now, [s])!;
        case 'add_point':
          _check(now, s['id'] as String, const [], const []);
          now = withDrawn(now, [s])!;
        case 'delete':
          now = withDrawn(now, [s])!;
        case 'pull':
          now = _pull(now, s, made[i] = []);
        case 'mirror':
          now = _mirror(now, s, made[i] = []);
        default:
          throw Refused('invalid_step', '$s');
      }
    }
    state = now;
    return (state: now, made: made);
  }

  /// Coordinates that nothing fixes.
  int get freedoms => state.points.length * 3 - _rank(state, _all(state));

  void _check(Sketch3DState now, String id, List<String> points, List<String> lines) {
    if (!RegExp(r'^[A-Za-z0-9_-]{1,64}$').hasMatch(id)) throw Refused('invalid_step', 'bad id $id');
    if (id == originId || [...now.points.map((p) => p.id), ...now.lines.map((l) => l.id), ...now.relations.map((r) => r.id), ...now.sizes.map((s) => s.id)].contains(id)) {
      throw Refused('invalid_step', 'id used twice: $id');
    }
    for (final p in points) {
      if (now.placeOf(p) == null) throw Refused('invalid_step', 'no point $p');
    }
    for (final l in lines) {
      if (now.lineById(l) == null) throw Refused('invalid_step', 'no line $l');
    }
    if (points.toSet().length != points.length) throw Refused('invalid_step', 'one point twice');
  }

  // Each equation is a function of where the points are.

  List<Vector3> _of(Object? ref) => parts[jsonEncode(ref)] ?? (throw Refused('invalid_step', 'not on the part: ${jsonEncode(ref)}'));

  List<double Function(Vector3 Function(String))> _relation(Sketch3DState now, Sketch3DRelation r) {
    Vector3 way(Vector3 Function(String) at, String id) {
      final l = now.lineById(id)!;
      return at(l.b) - at(l.a);
    }

    List<double Function(Vector3 Function(String))> three(Vector3 Function(Vector3 Function(String)) f) =>
        [for (var k = 0; k < 3; k++) (at) => f(at)[k]];

    switch (r.kind) {
      case 'same':
        if (r.axes.isEmpty || !RegExp(r'^x?y?z?$').hasMatch(r.axes)) throw Refused('invalid_step', 'axes ${r.axes}');
        return [for (final a in r.axes.split('')) (at) => at(r.points[0])['xyz'.indexOf(a)] - at(r.points[1])['xyz'.indexOf(a)]];
      case 'on_line':
        final l = now.lineById(r.lines.single)!;
        return three((at) => (at(r.points.single) - at(l.a)).cross(way(at, l.id).normalized()));
      case 'middle':
        final l = now.lineById(r.lines.single)!;
        return three((at) => at(r.points.single) - (at(l.a) + at(l.b)) * 0.5);
      case 'parallel':
        return three((at) => way(at, r.lines[0]).normalized().cross(way(at, r.lines[1]).normalized()) * 1000);
      case 'square':
        return [(at) => way(at, r.lines[0]).normalized().dot(way(at, r.lines[1]).normalized()) * 1000];
      case 'in_plane':
        final p = _of(r.part!.plane!.toJson());
        return [for (final id in r.points) (at) => (at(id) - p[0]).dot(p[1])];
      case 'beside':
        final p = _of(r.part!.plane!.toJson());
        return [(at) => way(at, r.lines.single).dot(p[1])];
      case 'on_edge':
        final e = _of(r.part!.edge!.toJson());
        return three((at) => (at(r.points.single) - e[0]).cross((e[1] - e[0]).normalized()));
      case 'follow':
        final p = _of((r.part!.vertex ?? r.part!.circleCentre ?? r.part!.edgeMiddle)!.toJson());
        return three((at) => at(r.points.single) - p.single);
      default:
        throw Refused('invalid_step', r.kind);
    }
  }

  List<double Function(Vector3 Function(String))> _size(Sketch3DState now, Sketch3DSize s) {
    switch (s.kind) {
      case 'length':
        final l = now.lineById(s.lines.single)!;
        return [(at) => at(l.a).distanceTo(at(l.b)) - s.value];
      case 'along':
        final k = 'xyz'.indexOf(s.axis);
        if (s.axis.length != 1 || k < 0) throw Refused('invalid_step', 'axis ${s.axis}');
        final side = (now.placeOf(s.points[1])![k] - now.placeOf(s.points[0])![k]) < 0 ? -1.0 : 1.0;
        return [(at) => at(s.points[1])[k] - at(s.points[0])[k] - side * s.value];
      case 'slope':
        if (!(s.value < 90)) throw Refused('invalid_step', 'slope ${s.value}');
        final l = now.lineById(s.lines.single)!;
        final (level, other) = switch (s.plane) { 'front' => (0, 1), 'right' => (2, 1), 'top' => (0, 2), _ => throw Refused('invalid_step', 'plane ${s.plane}') };
        return [
          (at) {
            final d = at(l.b) - at(l.a);
            return (math.atan2(d[other].abs(), d[level].abs()) - s.value * math.pi / 180) * 1000;
          }
        ];
      default:
        throw Refused('invalid_step', s.kind);
    }
  }

  List<double Function(Vector3 Function(String))> _all(Sketch3DState now) =>
      [for (final r in now.relations) ..._relation(now, r), for (final s in now.sizes) ..._size(now, s)];

  void _isTrue(Sketch3DState now, List<double Function(Vector3 Function(String))> rows, String what) {
    for (final f in rows) {
      final off = f((id) => now.placeOf(id)!);
      if (off.abs() > 0.02) throw Refused('moves_something', '$what is off by $off');
    }
  }

  /// How many coordinates the equations fix.
  int _rank(Sketch3DState now, List<double Function(Vector3 Function(String))> rows) {
    final ids = [for (final p in now.points) p.id], size = now.points.length * 3, basis = <List<double>>[];
    for (final f in rows) {
      final row = List.filled(size, 0.0);
      for (var i = 0; i < size; i++) {
        final id = ids[i ~/ 3];
        double moved(double by) => f((p) => p == id ? (now.placeOf(p)!.clone()..[i % 3] += by) : now.placeOf(p)!);
        row[i] = (moved(0.5) - moved(-0.5));
      }
      double norm() => math.sqrt(row.fold(0, (s, v) => s + v * v));
      final before = norm();
      if (before < 1e-9) continue;
      for (var again = 0; again < 2; again++) {
        for (final b in basis) {
          var d = 0.0;
          for (var i = 0; i < size; i++) {
            d += row[i] * b[i];
          }
          for (var i = 0; i < size; i++) {
            row[i] -= d * b[i];
          }
        }
      }
      final after = norm();
      if (after < 1e-4 * before) continue;
      basis.add([for (final v in row) v / after]);
    }
    return basis.length;
  }

  // Pull and Mirror. No line is laid over another.

  Sketch3DState _copy(Sketch3DState now, Iterable<(Vector3, Vector3)> pieces, List<String> made) {
    for (final (from, to) in pieces) {
      if (now.lines.any((l) => placeOnPiece(from, now.placeOf(l.a)!, now.placeOf(l.b)!) != null && placeOnPiece(to, now.placeOf(l.a)!, now.placeOf(l.b)!) != null)) continue;
      String point(Vector3 at) {
        if (now.pointAt(at, samePlace) case final id?) return id;
        final id = 'server${_made++}';
        now = withDrawn(now, [addPoint(id, at)])!;
        made.add(id);
        return id;
      }

      final a = point(from), b = point(to), id = 'server${_made++}';
      now = withDrawn(now, [addLine(id, a, b)])!;
      made.add(id);
    }
    return now;
  }

  Sketch3DState _pull(Sketch3DState now, Sketch3DStep s, List<String> made) {
    final lines = [for (final id in s['line_ids'] as List) now.lineById(id as String)!];
    final by = axisVector('xyz'.indexOf(s['axis'] as String), (s['distance'] as num).toDouble());
    final meets = <String, int>{};
    for (final l in lines) {
      meets.update(l.a, (n) => n + 1, ifAbsent: () => 1);
      meets.update(l.b, (n) => n + 1, ifAbsent: () => 1);
    }
    Vector3 at(String id) => now.placeOf(id)!;
    return _copy(now, [
      for (var n = 1; n <= (s['copies'] as int); n++) ...[
        for (final l in lines) (at(l.a) + by * n.toDouble(), at(l.b) + by * n.toDouble()),
        if (s['join'] as bool)
          for (final e in meets.entries)
            if (e.value > 1) (at(e.key) + by * (n - 1).toDouble(), at(e.key) + by * n.toDouble()),
      ]
    ], made);
  }

  Sketch3DState _mirror(Sketch3DState now, Sketch3DStep s, List<String> made) {
    final k = 'xyz'.indexOf(s['axis'] as String);
    final l = s['line_id'] == null ? null : now.lineById(s['line_id'] as String)!;
    final about = l == null ? now.placeOf(s['point_id'] as String)! : (now.placeOf(l.a)! + now.placeOf(l.b)!) * 0.5;
    Vector3 other(String id) => now.placeOf(id)!.clone()..[k] = 2 * about[k] - now.placeOf(id)![k];
    return _copy(now, [
      for (final id in s['line_ids'] as List) (other(now.lineById(id as String)!.a), other(now.lineById(id)!.b))
    ], made);
  }
}
