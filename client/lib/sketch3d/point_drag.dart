import 'package:vector_math/vector_math_64.dart';

import 'aim.dart';
import 'geometry.dart';
import 'sketch_3d_state.dart';

/// One point being dragged. A pointer has two directions and a point up to three: it moves in the plane that faces the user most of those it is
/// free in, or along its one free axis. What shares a coordinate with it moves along at once (`shared` in the server's answer); all other sizes and
/// relations are the server's when it is let go.
class PointDrag {
  PointDrag(this._state, this.pointId, this._shared) : from = _state.placeOf(pointId)!;

  final Sketch3DState _state;
  final String pointId;

  /// As the server gave it: equal numbers are one coordinate, 0 can not move. A point that is not in it is free.
  final Map<String, List<int>> _shared;
  final Vector3 from;

  late Vector3 to = from;

  static List<int> _freeAxes(Map<String, List<int>> shared, String pointId) {
    final numbers = shared[pointId];
    return [for (var k = 0; k < 3; k++) if (numbers == null || numbers[k] != 0) k];
  }

  static bool canMove(Map<String, List<int>> shared, String pointId) => pointId != originId && _freeAxes(shared, pointId).isNotEmpty;

  /// A plane less open to the viewer than this is as good as edge on: a small move of the pointer would be a very long one in it.
  static const double _edgeOn = 0.12;

  void moveTo(Aim aim, {required bool snap}) {
    final free = _freeAxes(_shared, pointId);
    double seen(int k) => aim.direction[k].abs();
    if (free.length == 3) free.remove([0, 1, 2].reduce((a, b) => seen(b) > seen(a) ? b : a));
    // Along the one of the two that shows most.
    if (free.length == 2 && seen(3 - free[0] - free[1]) < _edgeOn) free.remove(seen(free[0]) > seen(free[1]) ? free[0] : free[1]);
    final at = from.clone();
    if (free.length == 1) {
      final unit = axisVector(free.single);
      // It points at the viewer, so nothing can be told from the pointer.
      if (aim.seen(unit).length < _edgeOn) return;
      at[free.single] += aim.along(from, unit);
    } else {
      final k = 3 - free[0] - free[1];
      final hit = aim.origin + aim.direction * ((from[k] - aim.origin[k]) / aim.direction[k]);
      for (final j in free) {
        at[j] = hit[j];
      }
    }
    final step = niceStep(Reach.step * aim.reachAt(from));
    for (final j in free) {
      at[j] = (at[j] - from[j]).abs() < step / 2 ? from[j] : (snap ? roundTo(at[j], step) : at[j]);
    }
    to = at;
  }

  /// Where it leaves the points that move.
  Map<String, Vector3> get places {
    if (to == from) return const {};
    final by = {
      for (var k = 0; k < 3; k++)
        if (_shared[pointId] case final numbers? when to[k] != from[k]) numbers[k]: to[k] - from[k],
    };
    return {
      for (final p in _state.points)
        if (_shared[p.id] case final numbers? when p.id != pointId && numbers.any(by.containsKey))
          p.id: Vector3(p.at.x + (by[numbers[0]] ?? 0), p.at.y + (by[numbers[1]] ?? 0), p.at.z + (by[numbers[2]] ?? 0)),
      pointId: to,
    };
  }
}
