import 'package:vector_math/vector_math_64.dart';

import 'geometry.dart';
import 'sketch_3d_state.dart';

/// Which coordinates of which points the sketch already holds to each other. Used to keep only what fixes something new; the server has the
/// last word (it drops an inferred relation that turns out to be implied), so this may miss a case but must never claim one that is not so.
///
/// Two points are [shared] on an axis when relations make that coordinate one and the same, and [known] when the distance between them along
/// that axis is fixed, by the same or by sizes. A point that follows the part, or is pinned, is known from the origin.
///
/// [measures] asks less: whether one more size of that distance would say what is said already, where the points are now. The length of a line
/// that lies along an axis is one, whether or not anything keeps the line there.
class FixedCoordinates {
  FixedCoordinates(Sketch3DState state) {
    final mirrored = <(int, List<String>)>[];
    for (final r in state.relations) {
      switch (r.kind) {
        case 'same' when r.points.length == 2:
          for (final k in _axes(r.axes)) {
            _share(k, r.points[0], r.points[1]);
          }
        case 'mirror' when r.points.length == 3:
          for (var k = 0; k < 3; k++) {
            if (_axes(r.axes).contains(k)) {
              mirrored.add((k, r.points));
              continue;
            }
            _share(k, r.points[0], r.points[1]);
            _share(k, r.points[0], r.points[2]);
          }
        case 'pinned' || 'follow' when r.points.length == 1:
          for (var k = 0; k < 3; k++) {
            _know(k, r.points[0], originId);
          }
      }
    }
    for (final s in state.sizes) {
      if (s.kind != 'along' || s.points.length != 2) continue;
      for (final k in _axes(s.axis)) {
        _know(k, s.points[0], s.points[1]);
      }
    }
    final lengths = <String>{}, slopes = <String, int>{};
    for (final s in state.sizes) {
      if (s.lines.length != 1) continue;
      if (s.kind == 'length') lengths.add(s.lines[0]);
      if (s.kind == 'slope') {
        final n = planeNames.indexOf(s.plane);
        if (n >= 0) slopes[s.lines[0]] = n;
      }
    }
    final onLines = [
      for (final r in state.relations)
        if ((r.kind == 'on_line' || r.kind == 'middle') && r.points.length == 1 && r.lines.length == 1)
          if (state.lineById(r.lines[0]) case final l?) (r.points[0], l, r.kind == 'middle')
    ];
    // One thing being held can make another held, so again until nothing changes.
    do {
      _changed = false;
      for (final id in {...lengths, ...slopes.keys}) {
        final l = state.lineById(id);
        if (l == null) continue;
        final n = slopes[id];
        if (n != null) {
          final flat = [0, 1, 2]..remove(n);
          final either = flat.any((k) => known(k, l.a, l.b));
          if (either || lengths.contains(id) && known(n, l.a, l.b)) {
            for (final k in flat) {
              _know(k, l.a, l.b);
            }
          }
        }
        if (lengths.contains(id) && [0, 1, 2].where((k) => known(k, l.a, l.b)).length == 2) {
          for (var k = 0; k < 3; k++) {
            _know(k, l.a, l.b);
          }
        }
      }
      for (final (p, l, middle) in onLines) {
        for (var k = 0; k < 3; k++) {
          if (shared(k, l.a, l.b)) _share(k, p, l.a);
          if (middle && known(k, l.a, l.b)) _know(k, p, l.a);
        }
      }
      for (final (k, points) in mirrored) {
        final [a, b, c] = points;
        if (known(k, a, b) || known(k, a, c) || known(k, b, c)) {
          _know(k, a, b);
          _know(k, a, c);
        }
      }
    } while (_changed);
    for (var k = 0; k < 3; k++) {
      _measuredUp[k].addAll(_knownUp[k]);
    }
    for (final id in lengths) {
      final l = state.lineById(id), a = state.placeOf(l?.a ?? ''), b = state.placeOf(l?.b ?? '');
      if (l == null || a == null || b == null) continue;
      if (axisOf(b - a) case final k?) _join(_measuredUp[k], l.a, l.b);
    }
  }

  final List<Map<String, String>> _sharedUp = [{}, {}, {}];
  final List<Map<String, String>> _knownUp = [{}, {}, {}];
  final List<Map<String, String>> _measuredUp = [{}, {}, {}];
  bool _changed = false;

  bool shared(int axis, String a, String b) => _top(_sharedUp[axis], a) == _top(_sharedUp[axis], b);

  bool known(int axis, String a, String b) => _top(_knownUp[axis], a) == _top(_knownUp[axis], b);

  /// Whether the distance between [a] and [b], which lie [apart], is fixed as they are now.
  bool measures(String a, String b, Vector3 apart) =>
      [for (var k = 0; k < 3; k++) if (apart[k].abs() > samePlace) k].every((k) => _top(_measuredUp[k], a) == _top(_measuredUp[k], b));

  static List<int> _axes(String names) => [for (var k = 0; k < 3; k++) if (names.contains(axisKeys[k])) k];

  static String _top(Map<String, String> up, String id) {
    var top = id;
    while (up[top] != null) {
      top = up[top]!;
    }
    // Shorten the way for the next time.
    for (var at = id; at != top;) {
      final next = up[at]!;
      up[at] = top;
      at = next;
    }
    return top;
  }

  void _join(Map<String, String> up, String a, String b) {
    final x = _top(up, a), y = _top(up, b);
    if (x == y) return;
    up[x] = y;
    _changed = true;
  }

  void _share(int k, String a, String b) {
    _join(_sharedUp[k], a, b);
    _know(k, a, b);
  }

  void _know(int k, String a, String b) => _join(_knownUp[k], a, b);
}
