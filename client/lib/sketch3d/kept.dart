import 'package:vector_math/vector_math_64.dart';

import 'geometry.dart';
import 'sketch_3d_state.dart';
import 'targets.dart';

/// Stand for the point and the line a tap will make, until they have ids. A real id never holds a star.
const String newPoint = '*point';
const String newLine = '*line';

/// How one coordinate of a place is fixed: [offset] mm (0: the very same) from that of [point].
class AxisHold {
  const AxisHold(this.point, [this.offset = 0, this.typed = false]);

  final String point;
  final double offset;

  /// The user typed it, so it is kept with Infer off too.
  final bool typed;

  AxisHold plus(double distance) => AxisHold(point, offset + distance, true);
}

/// The holds on x, y and z; null where nothing fixes it.
typedef Holds = List<AxisHold?>;

const Holds noHolds = [null, null, null];

/// Gathers the relations and sizes of one new end, each only if it fixes something nothing before it does.
class Kept {
  Kept(this._state, this.at, {this.startId, this.endId, this.over, required bool infer, this.drawnOn}) : _infer = infer;

  final Sketch3DState _state;
  final Vector3 at;

  /// The point the line starts at, or null for a first point.
  final String? startId;

  /// The point [at] is, when it is there already.
  final String? endId;

  /// The existing line that the way there lies on.
  final String? over;
  final bool _infer;

  /// The plane that is on, for the words.
  final SketchPlane? drawnOn;

  final HeldDirections _held = HeldDirections();
  final List<Sketch3DRelation> _first = [], _after = [];
  final List<Sketch3DSize> sizes = [];
  final Map<String, Set<int>> _same = {};

  /// Coordinates that are held to the start without anything more being kept.
  final Set<int> _heldAlready = {};
  final List<String> _firstWords = [], _planeWords = [], _afterWords = [], _sizeWords = [];

  /// For each axis, a point whose coordinate the thing that was caught gives the end, if there is one.
  final List<String?> _through = [null, null, null];

  String get _end => endId ?? newPoint;

  void caught(Caught? c) {
    if (endId != null) {
      _firstWords.add('joined');
      return;
    }
    if (!_infer) return;
    void full(String kind, String words, {List<String> lines = const [], Sketch3DPart? part}) {
      _first.add(Sketch3DRelation(kind: kind, points: const [newPoint], lines: lines, part: part, inferred: true));
      for (var k = 0; k < 3; k++) {
        _held.add(axisVector(k));
      }
      _firstWords.add(words);
    }

    void onLine(Sketch3DLine l) {
      _first.add(Sketch3DRelation(kind: 'on_line', points: const [newPoint], lines: [l.id], inferred: true));
      final a = _state.placeOf(l.a)!, b = _state.placeOf(l.b)!;
      squareTo(b - a).forEach(_held.add);
      for (var k = 0; k < 3; k++) {
        if ((a[k] - b[k]).abs() <= samePlace) _through[k] = l.a;
      }
      _firstWords.add('on that line');
    }

    if (c?.middleOf case final l?) {
      full('middle', 'on the middle', lines: [l.id]);
      final a = _state.placeOf(l.a)!, b = _state.placeOf(l.b)!;
      for (var k = 0; k < 3; k++) {
        if ((a[k] - b[k]).abs() <= samePlace || _state.fixed.known(k, l.a, l.b)) _through[k] = l.a;
      }
    } else if (c?.partPoint case final p?) {
      full('follow', switch (p.kind) { PartPointKind.corner => 'on the corner', PartPointKind.centre => 'on the centre', PartPointKind.middle => 'on the middle of the edge' },
          part: p.part);
      _through.fillRange(0, 3, originId);
    } else if (c?.piece?.line case final l?) {
      onLine(l);
    } else if (c?.piece?.edge case final e?) {
      _first.add(Sketch3DRelation(kind: 'on_edge', points: const [newPoint], part: Sketch3DPart(edge: e.ref), inferred: true));
      squareTo(e.b - e.a).forEach(_held.add);
      for (var k = 0; k < 3; k++) {
        if ((e.a[k] - e.b[k]).abs() <= samePlace) _through[k] = originId;
      }
      _firstWords.add('on that edge');
    } else if (c?.face case final f?) {
      _first.add(Sketch3DRelation(kind: 'in_plane', points: const [newPoint], part: Sketch3DPart(plane: f.plane), inferred: true));
      _held.add(f.normal);
      if (axisOf(f.normal, 1e-6) case final k?) _through[k] = originId;
      _firstWords.add('on that face');
    } else if (over case final id?) {
      onLine(_state.lineById(id)!);
      _through.fillRange(0, 3, null);
    }
  }

  /// Whether holding coordinate [k] to [point] fixes something new: about the end, or about how [point] lies to what caught the end.
  bool _fixes(int k, String point) {
    if (endId != null) return !_state.fixed.known(k, point, endId!);
    if (_held.add(axisVector(k))) return true;
    final to = _through[k];
    return to != null && !_state.fixed.known(k, point, to);
  }

  void holds(Holds holds) {
    for (var k = 0; k < 3; k++) {
      final h = holds[k];
      if (h == null || h.point == endId) continue;
      if (h.offset.abs() <= samePlace) {
        if (!_infer && !h.typed) continue;
        if (_fixes(k, h.point)) {
          (_same[h.point] ??= {}).add(k);
        } else if (h.point == startId && (endId != null || _through[k] != null)) {
          _heldAlready.add(k);
        }
      } else if (endId != null ? !_state.fixed.measures(h.point, endId!, axisVector(k)) : _fixes(k, h.point)) {
        sizes.add(Sketch3DSize(kind: 'along', points: [h.point, _end], axis: axisKeys[k], value: _typed(h.offset.abs())));
        if (!_sizeWords.contains('the distance')) _sizeWords.add('the distance');
      }
    }
  }

  static double _typed(double v) => double.parse(v.toStringAsFixed(6));

  void plane(SketchPlane? plane, Vector3? start) {
    if (plane == null || endId != null || !_infer) return;
    if (plane.holds(at, plane.at!)) {
      if (!_held.add(plane.normal)) return;
      _after.add(Sketch3DRelation(kind: 'in_plane', points: const [newPoint], part: Sketch3DPart(plane: plane.ref), inferred: true));
      _planeWords.add('on that plane');
    } else if (start != null && over == null && plane.holds(at, start) && _held.add(plane.normal)) {
      _after.add(Sketch3DRelation(kind: 'beside', lines: const [newLine], part: Sketch3DPart(plane: plane.ref), inferred: true));
      _planeWords.add('parallel to that plane');
    }
  }

  /// Whether coordinate [k] of the point that is there already is held to the start, by the sketch or by what is being kept now.
  bool _known(int k) => _state.fixed.known(k, startId!, endId!) || (_same[startId]?.contains(k) ?? false);

  void length(Vector3 start, double value) {
    if (endId != null ? _state.fixed.measures(startId!, endId!, at - start) : !_held.add(at - start)) return;
    sizes.add(Sketch3DSize(kind: 'length', lines: const [newLine], value: value));
    _sizeWords.add('the length');
  }

  /// [normal]: the axis square to the plane it is measured in.
  void slope(Vector3 start, int normal, double value) {
    final flat = [0, 1, 2]..remove(normal);
    if (endId != null ? flat.every(_known) : !_held.add(axisVector(normal).cross(at - start))) return;
    sizes.add(Sketch3DSize(kind: 'slope', lines: const [newLine], plane: planeNames[normal], value: value));
    _sizeWords.add('the angle');
  }

  void like(Piece piece, bool square, Vector3 direction) {
    if (endId != null || !_infer) return;
    final fixes = square ? _held.add(piece.direction) : [for (final d in squareTo(direction)) _held.add(d)].contains(true);
    if (!fixes) return;
    _after.add(Sketch3DRelation(kind: square ? 'square' : 'parallel', lines: [newLine, piece.line!.id], inferred: true));
    _afterWords.add(square ? 'square' : 'parallel');
  }

  List<Sketch3DRelation> get relations {
    Sketch3DRelation same(String point) => Sketch3DRelation(
        kind: 'same', points: [point, _end], axes: [for (final k in _same[point]!.toList()..sort()) axisKeys[k]].join(), inferred: true);
    return [
      ..._first,
      if (_same.containsKey(startId)) same(startId!),
      ..._after.where((r) => r.kind == 'in_plane' || r.kind == 'beside'),
      for (final point in _same.keys)
        if (point != startId) same(point),
      ..._after.where((r) => r.kind != 'in_plane' && r.kind != 'beside'),
    ];
  }

  List<String> words(Vector3? start) {
    final from = <String>[], level = <String>[];
    _same.forEach((point, axes) {
      if (point == startId) {
        // Along an axis only if both the other coordinates are held.
        final along = axes.union(_heldAlready).length > 1 ? axisOf(at - start!) : null;
        from.add(along != null ? 'along ${axisNames[along]}' : 'on the ${_planeOf(axes.first)} plane');
      } else if (startId == null && axes.length == 1 && drawnOn?.at == null && drawnOn?.axis == axes.first) {
        from.add('on the ${_planeOf(axes.first)} plane');
      } else {
        level.add(axes.length == 1 ? 'level with the point' : 'in line with the point');
      }
    });
    return [..._firstWords, ...from, ..._planeWords, ...level.toSet(), ..._afterWords, ..._sizeWords];
  }

  static String _planeOf(int axis) => SketchPlane.main.firstWhere((p) => p.axis == axis).name;
}
