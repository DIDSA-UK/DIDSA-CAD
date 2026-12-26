import 'dart:convert';
import 'dart:math' as math;

import 'package:didsa_cad_client/sketch3d/bends.dart';
import 'package:didsa_cad_client/sketch3d/geometry.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_state.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_steps.dart';
import 'package:didsa_cad_client/sketch3d/things.dart' show measured, outward;
import 'package:vector_math/vector_math_64.dart';

/// What the real server would refuse.
class Refused implements Exception {
  Refused(this.type, this.why, [this.more = const {}]);

  final String type;
  final String why;

  /// The rest of what the server answers.
  final Map<String, dynamic> more;

  @override
  String toString() => 'Refused $type: $why';
}

/// A small stand-in for `/edit`. It checks that everything the drawing rules send is already true where the points are, that each inferred
/// relation or size fixes something new, and does Pull, Mirror, Box frame, Split and bends. With [solves] it moves the points for what the user puts on by hand, by a few
/// steps of least change. Its rules are written from "Agreed between sessions".
class FakeSketchServer {
  FakeSketchServer([Sketch3DState? state, this.parts = const {}, this.solves = false]) : state = state ?? Sketch3DState();

  final bool solves;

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
    // The real one solves once, at the end: what is deleted then holds nothing any more. This one solves at every step.
    final there = [for (final (i, s) in steps.indexed) if (s['op'] == 'delete' && (s['ids'] as List).every((id) => state.has(id as String))) i];
    for (final i in [...there, for (var i = 0; i < steps.length; i++) if (!there.contains(i)) i]) {
      now = _step(now, i, steps[i], made);
    }
    state = now;
    return (state: now, made: made);
  }

  Sketch3DState _step(Sketch3DState now, int i, Sketch3DStep s, Map<int, List<String>> made) {
    switch (s['op']) {
      case 'add_relation':
        final r = Sketch3DRelation.fromJson(s);
        _check(now, r.id, r.points, r.lines);
        final rows = _relation(now, r);
        final byHand = solves && !r.inferred;
        if (!byHand) _isTrue(now, rows, '$s');
        if (_rank(now, [..._all(now), ...rows]) == _rank(now, _all(now)) && (!byHand || _areTrue(now, rows))) {
          if (!r.inferred) throw Refused('already_implied', '$s', {'index': i});
          dropped.add(r);
          return now;
        }
        now = withDrawn(now, [s])!;
        if (byHand) now = _solve(now, i);
      case 'add_size':
        final z = Sketch3DSize.fromJson(s);
        _check(now, z.id, z.points, z.lines);
        _canBe(z.kind, z.value, i);
        final rows = _size(now, z);
        if (!solves) _isTrue(now, rows, '$s');
        if (_rank(now, [..._all(now), ...rows]) == _rank(now, _all(now))) throw Refused('already_implied', '$s', {'index': i, 'measured': measured(now, z)});
        now = withDrawn(now, [s])!;
        if (solves) now = _solve(now, i);
      case 'set_size':
        final z = now.sizeById(s['id'] as String) ?? (throw Refused('invalid_step', 'no size $s'));
        _canBe(z.kind, (s['value'] as num).toDouble(), i);
        now = _solve(
            Sketch3DState(points: now.points, lines: now.lines, bends: now.bends, relations: now.relations, sizes: [
              for (final other in now.sizes) other.id == z.id ? Sketch3DSize.fromJson({...z.toJson(), 'value': s['value']}) : other,
            ]),
            i);
      case 'set_line':
        if (now.lineById(s['id'] as String) == null) throw Refused('invalid_step', 'no line $s');
        now = withDrawn(now, [s])!;
      case 'move':
        final numbers = shared, by = <int, double>{}, sent = s['points'] as Map<String, dynamic>;
        for (final e in sent.entries) {
          for (var k = 0; k < 3; k++) {
            by[numbers[e.key]![k]] = ((e.value as List)[k] as num) - now.placeOf(e.key)![k];
          }
        }
        by[0] = 0;
        now = _solve(now.moved({
          for (final p in now.points) p.id: p.at + Vector3(by[numbers[p.id]![0]] ?? 0, by[numbers[p.id]![1]] ?? 0, by[numbers[p.id]![2]] ?? 0),
        }), i);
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
      case 'box':
        now = _box(now, s, made[i] = []);
      case 'split':
        now = _split(now, s, made[i] = []);
      case 'set_bend':
        final id = s['point_id'] as String, radius = s['radius'] as num?;
        _check(now, 'none', [id], const []);
        if (radius != null) {
          if (now.lines.where((l) => l.a == id || l.b == id).length != 2) throw Refused('invalid_step', '$s', {'index': i, 'reason': 'bend_corner'});
          if (radius > largestBend(now, id)! * (1 + 1e-9)) throw Refused('invalid_step', '$s', {'index': i, 'reason': 'bend_too_short'});
        }
        now = withDrawn(now, [s])!;
      default:
        throw Refused('invalid_step', '$s');
    }
    return now;
  }

  void _canBe(String kind, double value, int i) {
    if (!(value > 0) || kind == 'slope' && !(value < 90) || kind == 'angle' && !(value < 180)) {
      throw Refused('invalid_step', 'there is a relation for that', {'index': i, 'reason': kind == 'length' ? 'out_of_range' : 'use_relation'});
    }
  }

  /// For each point the numbers of its coordinates, as `shared` in the answers.
  Map<String, List<int>> get shared {
    final group = <(String, int), (String, int)>{};
    (String, int) root((String, int) c) => group[c] == null ? c : root(group[c]!);
    void join((String, int) a, (String, int) b) {
      final p = root(a), q = root(b);
      if (p != q) p.$1 == originId ? group[q] = p : group[p] = q;
    }

    for (final r in state.relations) {
      for (var k = 0; k < 3; k++) {
        if (r.kind == 'same' && r.axes.contains('xyz'[k])) join((r.points[0], k), (r.points[1], k));
        if (r.kind == 'pinned') join((originId, 0), (r.points.single, k));
      }
    }
    final numbers = {root((originId, 0)): 0, root((originId, 1)): 0, root((originId, 2)): 0};
    return {
      for (final p in state.points) p.id: [for (var k = 0; k < 3; k++) numbers.putIfAbsent(root((p.id, k)), () => numbers.length)],
    };
  }

  /// The points that can still move.
  List<String> get freePoints {
    final basis = _basis(state, _all(state));
    double left(int i) => 1 - basis.fold(0.0, (sum, b) => sum + b[i] * b[i]);
    return [for (final (i, p) in state.points.indexed) if ([0, 1, 2].any((k) => left(3 * i + k) > 1e-6)) p.id];
  }

  bool _areTrue(Sketch3DState now, List<double Function(Vector3 Function(String))> rows) => rows.every((f) => f((id) => now.placeOf(id)!).abs() <= 0.02);

  /// The points of [now] moved by as little as it takes for all to hold.
  Sketch3DState _solve(Sketch3DState now, int step) {
    final rows = _all(now);
    for (var again = 0; again < 60; again++) {
      if (rows.every((f) => f((id) => now.placeOf(id)!).abs() < 1e-7)) break;
      final by = List.filled(now.points.length * 3, 0.0);
      _basis(now, rows, solution: by);
      now = now.moved({for (final (i, p) in now.points.indexed) p.id: p.at + Vector3(by[3 * i], by[3 * i + 1], by[3 * i + 2])});
    }
    if (rows.any((f) => !(f((id) => now.placeOf(id)!).abs() < 1e-4))) {
      throw Refused('cannot_solve', 'it does not fit', {'index': step, 'blamed': [for (final z in now.sizes) z.id]});
    }
    for (final l in now.lines) {
      if (now.placeOf(l.a)!.distanceTo(now.placeOf(l.b)!) < samePlace) throw Refused('collapses_line', l.id, {'index': step, 'line_id': l.id});
    }
    return now;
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
      case 'middle' when r.lines.isEmpty:
        final [middle, a, b] = r.points;
        return three((at) => at(middle) - (at(a) + at(b)) * 0.5);
      case 'middle':
        final l = now.lineById(r.lines.single)!;
        return three((at) => at(r.points.single) - (at(l.a) + at(l.b)) * 0.5);
      case 'parallel':
        return three((at) => way(at, r.lines[0]).normalized().cross(way(at, r.lines[1]).normalized()) * 1000);
      case 'square':
        return [(at) => way(at, r.lines[0]).normalized().dot(way(at, r.lines[1]).normalized()) * 1000];
      case 'in_line':
        final one = now.lineById(r.lines[0])!, two = now.lineById(r.lines[1])!;
        return [
          for (final end in [two.a, two.b])
            if (end != one.a && end != one.b) ...three((at) => (at(end) - at(one.a)).cross(way(at, one.id).normalized())),
        ];
      case 'equal':
        return [for (final id in r.lines.skip(1)) (at) => way(at, id).length - way(at, r.lines.first).length];
      case 'pinned':
        final place = now.placeOf(r.points.single)!;
        return three((at) => at(r.points.single) - place);
      case 'mirror':
        final [one, two, middle] = r.points;
        final k = 'xyz'.indexOf(r.axes);
        return [
          (at) => at(one)[k] + at(two)[k] - 2 * at(middle)[k],
          for (final j in [0, 1, 2]) if (j != k) (at) => at(one)[j] - at(two)[j],
        ];
      case 'in_plane':
        final p = _of(r.part!.plane!.toJson());
        return [for (final id in r.points) (at) => (at(id) - p[0]).dot(p[1])];
      case 'beside':
        final p = _of(r.part!.plane!.toJson());
        return [(at) => way(at, r.lines.single).dot(p[1])];
      case 'square_to':
        final p = _of(r.part!.plane!.toJson());
        return three((at) => way(at, r.lines.single).cross(p[1]));
      case 'on_edge':
        final e = _of(r.part!.edge!.toJson());
        return three((at) => (at(r.points.single) - e[0]).cross((e[1] - e[0]).normalized()));
      case 'follow':
        final p = _of((r.part!.vertex ?? r.part!.circleCentre ?? r.part!.edgeMiddle)!.toJson());
        return three((at) => at(r.points.single) - (p.first + p.last) * 0.5);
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
      case 'angle':
        final (one, two) = outward(now.lineById(s.lines[0])!, now.lineById(s.lines[1])!);
        return [
          (at) {
            final d = at(one.$2) - at(one.$1), e = at(two.$2) - at(two.$1);
            return (math.atan2(d.cross(e).length, d.dot(e)) - s.value * math.pi / 180) * 1000;
          }
        ];
      case 'to_line':
        final l = now.lineById(s.lines.single)!;
        return [(at) => (at(s.points.single) - at(l.a)).cross((at(l.b) - at(l.a)).normalized()).length - s.value];
      case 'to_plane':
        final p = _of(s.part!.plane!.toJson()), side = (now.placeOf(s.points.single)! - p[0]).dot(p[1]) < 0 ? -1.0 : 1.0;
        return [(at) => (at(s.points.single) - p[0]).dot(p[1]) - side * s.value];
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
  int _rank(Sketch3DState now, List<double Function(Vector3 Function(String))> rows) => _basis(now, rows).length;

  /// The directions the equations fix, square to each other. [solution] becomes the smallest change that makes all of them true, as far as they
  /// are straight.
  List<List<double>> _basis(Sketch3DState now, List<double Function(Vector3 Function(String))> rows, {List<double>? solution}) {
    final along = <double>[];
    final ids = [for (final p in now.points) p.id], size = now.points.length * 3, basis = <List<double>>[];
    for (final f in rows) {
      final row = List.filled(size, 0.0);
      for (var i = 0; i < size; i++) {
        final id = ids[i ~/ 3];
        double moved(double by) => f((p) => p == id ? (now.placeOf(p)!.clone()..[i % 3] += by) : now.placeOf(p)!);
        row[i] = (moved(0.5) - moved(-0.5));
      }
      double norm() => math.sqrt(row.fold(0, (s, v) => s + v * v));
      var off = solution == null ? 0.0 : -f((id) => now.placeOf(id)!);
      final before = norm();
      if (before < 1e-9) continue;
      for (var again = 0; again < 2; again++) {
        for (final (n, b) in basis.indexed) {
          var d = 0.0;
          for (var i = 0; i < size; i++) {
            d += row[i] * b[i];
          }
          for (var i = 0; i < size; i++) {
            row[i] -= d * b[i];
          }
          off -= d * along[n];
        }
      }
      final after = norm();
      if (after < 1e-4 * before) continue;
      basis.add([for (final v in row) v / after]);
      along.add(off / after);
    }
    if (solution != null) {
      for (final (n, b) in basis.indexed) {
        for (var i = 0; i < size; i++) {
          solution[i] += along[n] * b[i];
        }
      }
    }
    return basis;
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

  /// With the relations and the three sizes of the real one, but one relation for each axis.
  Sketch3DState _box(Sketch3DState now, Sketch3DStep s, List<String> made) {
    final at = s['at'] as String, reach = [for (final key in ['width', 'height', 'depth']) (s[key] as num).toDouble()];
    if (reach.any((v) => v == 0)) throw Refused('invalid_step', '$s');
    final from = now.placeOf(at)!, corners = <int, String>{0: at};
    Vector3 place(int c) => from + Vector3(c & 1 == 0 ? 0 : reach[0], c & 2 == 0 ? 0 : reach[1], c & 4 == 0 ? 0 : reach[2]);
    String id() {
      made.add('server${_made++}');
      return made.last;
    }

    for (var c = 1; c < 8; c++) {
      if (now.pointAt(place(c), samePlace) case final there?) {
        corners[c] = there;
        continue;
      }
      corners[c] = id();
      now = withDrawn(now, [addPoint(corners[c]!, place(c))])!;
    }
    for (var c = 0; c < 8; c++) {
      for (var k = 0; k < 3; k++) {
        if (c & (1 << k) != 0 || !(s['feet'] as bool) && k != 1 && c & 2 == 0) continue;
        if (now.lines.any((l) => [c, c | 1 << k].every((e) => placeOnPiece(place(e), now.placeOf(l.a)!, now.placeOf(l.b)!) != null))) continue;
        now = withDrawn(now, [addLine(id(), corners[c]!, corners[c | 1 << k]!)])!;
      }
    }
    for (var c = 1; c < 8; c++) {
      for (var k = 0; k < 3; k++) {
        final source = c & (1 << k) == 0 ? at : corners[1 << k]!;
        if (source != corners[c]) now = withDrawn(now, [addRelation(Sketch3DRelation(id: id(), kind: 'same', points: [source, corners[c]!], axes: 'xyz'[k]))])!;
      }
    }
    for (var k = 0; k < 3; k++) {
      now = withDrawn(now, [addSize(Sketch3DSize(id: id(), kind: 'along', points: [at, corners[1 << k]!], axis: 'xyz'[k], value: reach[k].abs()))])!;
    }
    return now;
  }

  Sketch3DState _split(Sketch3DState now, Sketch3DStep s, List<String> made) {
    final l = now.lineById(s['line_id'] as String)!, a = now.placeOf(l.a)!, b = now.placeOf(l.b)!;
    final parts = s['parts'] as int? ?? (a.distanceTo(b) / (s['spacing'] as num) - 1e-6).ceil();
    String id() {
      made.add('server${_made++}');
      return made.last;
    }

    final row = [l.a];
    for (var n = 1; n < parts; n++) {
      final at = a + (b - a) * (n / parts);
      row.add(now.pointAt(at, samePlace) ?? id());
      if (now.placeOf(row.last) == null) now = withDrawn(now, [addPoint(row.last, at)])!;
    }
    row.add(l.b);
    for (var n = 1; n < parts; n++) {
      now = withDrawn(now, [
        if (parts == 2) addRelation(Sketch3DRelation(id: id(), kind: 'middle', points: [row[n]], lines: [l.id])),
        if (parts > 2) ...[
          addRelation(Sketch3DRelation(id: id(), kind: 'on_line', points: [row[n]], lines: [l.id])),
          addRelation(Sketch3DRelation(id: id(), kind: 'middle', points: [row[n], row[n - 1], row[n + 1]])),
        ],
      ])!;
    }
    return now;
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
