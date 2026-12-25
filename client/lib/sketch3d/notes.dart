import 'dart:math' as math;

import 'package:flutter/painting.dart';
import 'package:vector_math/vector_math_64.dart' show Vector3;

import 'geometry.dart';
import 'sketch_3d_state.dart';
import 'things.dart';
import 'view_fit.dart';

/// What a relation's mark shows. [letters] are the words of a `same`; the others are small pictures.
enum MarkPicture { letters, parallel, square, equal, inLine, onLine, middle, pinned, mirror, part }

/// The label of a size or the mark of a relation, where it is on the screen. A relation can have a mark on each line it holds.
class Note {
  Note._(this.id, this.text, this.picture, this.middle, this.half, this.angle, this.guides);

  final String id;
  final String text;

  /// Null for a size.
  final MarkPicture? picture;
  final Offset middle;

  /// Half its width and height.
  final Offset half;

  /// How far it is turned, to lie along its line.
  final double angle;

  /// Lines to draw with a size that is not a line of the sketch.
  final List<(Vector3, Vector3)> guides;

  bool get isSize => picture == null;

  late final Offset _along = Offset(math.cos(angle), math.sin(angle)), _up = Offset(-_along.dy, _along.dx);

  bool contains(Offset at, [double slack = 0]) {
    final d = at - middle;
    return _dot(d, _along).abs() <= half.dx + slack && _dot(d, _up).abs() <= half.dy + slack;
  }

  static double _dot(Offset a, Offset b) => a.dx * b.dx + a.dy * b.dy;

  Rect get _bounds {
    final w = _along.dx.abs() * half.dx + _up.dx.abs() * half.dy, h = _along.dy.abs() * half.dx + _up.dy.abs() * half.dy;
    return Rect.fromCenter(center: middle, width: 2 * w, height: 2 * h);
  }

  /// Two turned boxes are apart when they are along one of their four directions.
  bool _meets(Note other) {
    final d = other.middle - middle;
    for (final way in [_along, _up, other._along, other._up]) {
      double reach(Note n) => _dot(n._along, way).abs() * n.half.dx + _dot(n._up, way).abs() * n.half.dy;
      if (_dot(d, way).abs() >= reach(this) + reach(other)) return false;
    }
    return true;
  }
}

/// Places the labels of the sizes and the marks of the relations: beside what they are about, never over each other, and none where the line is
/// too short on the screen for it. Those in [keep] (selected, or to blame) are always there. The sizes go first.
List<Note> placeNotes(
  Sketch3DState state,
  SketchView view, {
  bool sizes = true,
  bool relations = true,
  Set<String> keep = const {},
  Sketch3DSize? added,
  bool ratio = false,
  double scale = 1,
}) =>
    _Placing(state, view, keep, ratio, scale).run(sizes: sizes, relations: relations, added: added);

class _Placing {
  _Placing(this.state, this.view, this.keep, this.ratio, this.scale);

  final Sketch3DState state;
  final SketchView view;
  final Set<String> keep;
  final bool ratio;
  final double scale;

  final List<Note> _placed = [];
  final Map<(int, int), List<Note>> _cells = {};
  static const double _cell = 64;

  /// Past this many the rest only clutters, and costs time in every frame.
  static const int _most = 400;

  late final Rect _screen = Offset.zero & Size(view.width, view.height);

  List<Note> run({required bool sizes, required bool relations, Sketch3DSize? added}) {
    // What must be there gets its place first.
    for (final must in [true, false]) {
      if (sizes) {
        if (must && added != null) _size(added, true);
        for (final z in state.sizes) {
          if (keep.contains(z.id) == must) _size(z, must);
        }
      }
      if (relations) {
        for (final r in state.relations) {
          if (keep.contains(r.id) == must) _relation(r, must);
        }
      }
    }
    return _placed;
  }

  Offset? _at(Vector3 p) {
    final q = view.toScreen(p);
    return q == null ? null : Offset(q.x, q.y);
  }

  Iterable<(int, int)> _cellsOf(Rect r) sync* {
    for (var i = (r.left / _cell).floor(); i <= (r.right / _cell).floor(); i++) {
      for (var j = (r.top / _cell).floor(); j <= (r.bottom / _cell).floor(); j++) {
        yield (i, j);
      }
    }
  }

  /// Puts the first of [candidates] that has room there, or with [must] the first.
  void _put(Iterable<Note> candidates, bool must) {
    if (!must && _placed.length >= _most) return;
    Note? first, found;
    for (final n in candidates) {
      if (!_screen.overlaps(n._bounds)) continue;
      first ??= n;
      if (_cellsOf(n._bounds).any((c) => _cells[c]?.any(n._meets) ?? false)) continue;
      found = n;
      break;
    }
    final n = found ?? (must ? first : null);
    if (n == null) return;
    _placed.add(n);
    for (final c in _cellsOf(n._bounds)) {
      (_cells[c] ??= []).add(n);
    }
  }

  // Sizes.

  void _size(Sketch3DSize z, bool must) {
    final text = sizeValue(z, ratio: ratio), size = _sizeOf(text, scale), half = Offset(size.width / 2 + 4, size.height / 2 + 1);
    Note note(Offset at, double angle, List<(Vector3, Vector3)> guides) => Note._(z.id, text, null, at, half, angle, guides);
    void along(Vector3 a, Vector3 b, {List<(Vector3, Vector3)> guides = const [], bool below = false}) {
      final p = _at(a), q = _at(b);
      if (p == null || q == null || !must && (q - p).distance < 2 * half.dx) return;
      _put([for (final (at, angle) in _beside(p, q, half.dy + 4, below: below)) note(at, angle, guides)], must);
    }

    final points = [for (final id in z.points) state.placeOf(id)], lines = [for (final id in z.lines) state.lineById(id)];
    if (points.contains(null) || lines.contains(null)) return;
    Vector3 a(int i) => state.placeOf(lines[i]!.a)!;
    Vector3 b(int i) => state.placeOf(lines[i]!.b)!;
    switch (z.kind) {
      case 'length':
        along(a(0), b(0));
      case 'slope':
        along(a(0), b(0), below: true);
      case 'along':
        final k = axisKeys.indexOf(z.axis), from = points[0]!, to = points[1]!, corner = from.clone()..[k] = to[k];
        final level = corner.distanceTo(to) <= samePlace;
        along(from, corner, guides: level && state.lineBetween(z.points[0], z.points[1]) != null ? const [] : [(from, corner), if (!level) (corner, to)]);
      case 'to_line':
        final foot = footOn(points[0]!, a(0), b(0));
        along(points[0]!, foot, guides: [
          (points[0]!, foot),
          // The line may stop short of there.
          if (placeOnPiece(foot, a(0), b(0)) == null) (foot, foot.distanceTo(a(0)) < foot.distanceTo(b(0)) ? a(0) : b(0)),
        ]);
      case 'to_plane':
        final k = fixedPlaneAxis(z);
        if (k != null) {
          final foot = points[0]!.clone()..[k] = 0;
          along(points[0]!, foot, guides: [(points[0]!, foot)]);
        } else if (_at(points[0]!) case final p?) {
          _put([for (final way in _ways) note(p + _off(way, half + const Offset(8, 8)), 0, const [])], must);
        }
      case 'angle':
        _angle(note, lines[0]!, lines[1]!, half, must);
    }
  }

  /// An arc at the corner two lines share. Lines that do not meet get a thread between them.
  void _angle(Note Function(Offset, double, List<(Vector3, Vector3)>) note, Sketch3DLine one, Sketch3DLine two, Offset half, bool must) {
    final (first, second) = outward(one, two);
    final corner = state.placeOf(first.$1)!, d = state.placeOf(first.$2)! - corner, e = state.placeOf(second.$2)! - state.placeOf(second.$1)!;
    if (first.$1 != second.$1) {
      final m = corner + d * 0.5, n = state.placeOf(second.$1)! + e * 0.5, p = _at((m + n) * 0.5);
      if (p != null) _put([for (final way in [Offset.zero, ..._ways]) note(p + _off(way, half * 2), 0, [(m, n)])], must);
      return;
    }
    final r = math.min(math.min(d.length, e.length) * 0.4, 44 * scale * view.mmPerPixel);
    if (!must && r < 14 * view.mmPerPixel) return;
    final u = d.normalized();
    var v = e - u * u.dot(e);
    // In one line there is no telling which way round.
    v = v.length <= samePlace ? squareTo(u).first : v.normalized();
    final all = math.atan2(d.cross(e).length, d.dot(e));
    Vector3 on(double t, double r) => corner + (u * math.cos(all * t) + v * math.sin(all * t)) * r;
    const pieces = 12;
    final arc = [for (var i = 0; i < pieces; i++) (on(i / pieces, r), on((i + 1) / pieces, r))];
    final p = _at(corner), q = _at(on(0.5, r));
    if (p == null || q == null) return;
    final way = (q - p).distance < 1 ? const Offset(0, -1) : (q - p) / (q - p).distance;
    _put([for (final far in [0.0, 14.0, -30.0]) note(q + _off(way, half + const Offset(4, 4)) + way * far, 0, arc)], must);
  }

  /// Far enough that way for a box of [half] to be clear of where it started.
  static Offset _off(Offset way, Offset half) {
    if (way == Offset.zero) return way;
    final w = way.dx.abs() < 1e-9 ? double.infinity : half.dx / way.dx.abs(), h = way.dy.abs() < 1e-9 ? double.infinity : half.dy / way.dy.abs();
    return way * math.min(w, h);
  }

  /// Places beside the middle of a line on the screen, then nearer its ends, and how to turn what lies along it so that it reads.
  Iterable<(Offset, double)> _beside(Offset p, Offset q, double off, {bool below = false}) sync* {
    final piece = clipToRect(p, q, _screen);
    if (piece == null) return;
    final d = piece.$2 - piece.$1, l = d.distance;
    var angle = l < 1 ? 0.0 : math.atan2(d.dy, d.dx);
    if (angle > math.pi / 2 + 1e-6) angle -= math.pi;
    if (angle <= -math.pi / 2 + 1e-6) angle += math.pi;
    final up = Offset(math.sin(angle), -math.cos(angle)) * (below ? -off : off);
    for (final t in const [0.5, 0.3, 0.7, 0.15, 0.85]) {
      final at = piece.$1 + d * t;
      yield (at + up, angle);
      yield (at - up, angle);
    }
  }

  static final List<Offset> _ways = [
    for (final turn in const [-1, -3, 1, 3, -2, 0, 2, 4]) Offset(math.cos(turn * math.pi / 4), math.sin(turn * math.pi / 4)),
  ];

  // Relations.

  void _relation(Sketch3DRelation r, bool must) {
    final (picture, text) = _pictureOf(r);
    final wide = text.isEmpty ? 0.0 : _sizeOf(text, scale * _markText).width;
    final half = Offset(math.max(8 * scale, wide / 2 + 3), 8 * scale);
    void onLine(Sketch3DLine? l) {
      final a = state.placeOf(l?.a ?? ''), b = state.placeOf(l?.b ?? '');
      final p = a == null ? null : _at(a), q = b == null ? null : _at(b);
      if (p == null || q == null || !must && (q - p).distance < 3 * half.dx) return;
      _put([for (final (at, _) in _beside(p, q, half.dy + 5, below: true)) Note._(r.id, text, picture, at, half, 0, const [])], must);
    }

    void atPoint(String id) {
      final place = state.placeOf(id), p = place == null ? null : _at(place);
      if (p == null) return;
      _put([
        for (final far in const [8.0, 24.0])
          for (final way in _ways) Note._(r.id, text, picture, p + _off(way, half + Offset(far, far)), half, 0, const []),
      ], must);
    }

    if (r.kind == 'same' && r.points.length == 2) {
      final l = state.lineBetween(r.points[0], r.points[1]);
      if (l != null) return onLine(l);
      return atPoint(r.points[1] == originId ? r.points[0] : r.points[1]);
    }
    if (r.points.isNotEmpty) {
      // The last of a mirror is the middle, and the first of the others is what is held.
      return atPoint(r.kind == 'mirror' ? r.points[1 % r.points.length] : r.points.first);
    }
    for (final id in r.lines) {
      onLine(state.lineById(id));
    }
  }

  static (MarkPicture, String) _pictureOf(Sketch3DRelation r) {
    switch (r.kind) {
      case 'same':
        final axes = [for (var k = 0; k < 3; k++) if (r.axes.contains(axisKeys[k])) k];
        return (MarkPicture.letters, switch (axes.length) { 1 => planeWords[axes[0]], 2 => axisNames[3 - axes[0] - axes[1]], _ => 'XYZ' });
      case 'parallel' || 'beside':
        return (MarkPicture.parallel, '');
      case 'square' || 'square_to':
        return (MarkPicture.square, '');
      case 'equal':
        return (MarkPicture.equal, '');
      case 'in_line':
        return (MarkPicture.inLine, '');
      case 'on_line' || 'on_edge':
        return (MarkPicture.onLine, '');
      case 'middle':
        return (MarkPicture.middle, '');
      case 'pinned':
        return (MarkPicture.pinned, '');
      case 'mirror':
        return (MarkPicture.mirror, '');
      default:
        return (MarkPicture.part, '');
    }
  }

  // Text.

  static const double _markText = 0.85;
  static final Map<(String, double), Size> _sizes = {};

  static Size _sizeOf(String text, double scale) {
    if (_sizes.length > 2000) _sizes.clear();
    return _sizes[(text, scale)] ??= () {
      final p = noteText(text, const Color(0xFF000000), scale), size = p.size;
      p.dispose();
      return size;
    }();
  }
}

/// The text of a size's label. The letters of a mark are a little smaller.
TextPainter noteText(String text, Color color, double scale) => TextPainter(
      text: TextSpan(text: text, style: TextStyle(color: color, fontSize: 12 * scale, fontWeight: FontWeight.w600)),
      textDirection: TextDirection.ltr,
    )..layout();

TextPainter markText(String text, Color color, double scale) => noteText(text, color, scale * _Placing._markText);

/// The part of the line from [a] to [b] inside [box], or null.
(Offset, Offset)? clipToRect(Offset a, Offset b, Rect box) {
  var from = 0.0, to = 1.0;
  final d = b - a;
  for (final (way, room) in [(-d.dx, a.dx - box.left), (d.dx, box.right - a.dx), (-d.dy, a.dy - box.top), (d.dy, box.bottom - a.dy)]) {
    if (way == 0) {
      if (room < 0) return null;
      continue;
    }
    final t = room / way;
    way < 0 ? from = math.max(from, t) : to = math.min(to, t);
  }
  return from >= to ? null : (a + d * from, a + d * to);
}
