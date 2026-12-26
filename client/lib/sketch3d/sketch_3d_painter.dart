import 'dart:math' as math;
import 'dart:ui' show PointMode;

import 'package:flutter/rendering.dart';
import 'package:vector_math/vector_math_64.dart' show Vector3;

import '../sketch/marquee_selection.dart' show kCrossingBoxColor;
import '../viewport3d/triad.dart' show triadColorX, triadColorY, triadColorZ;
import 'bends.dart';
import 'drawing.dart' show DrawTool;
import 'geometry.dart';
import 'notes.dart';
import 'part_shapes.dart';
import 'preview.dart';
import 'proposal.dart';
import 'sketch_3d_session.dart';
import 'sketch_3d_state.dart';
import 'targets.dart';
import 'view_fit.dart';

const List<Color> axisColors = [triadColorX, triadColorY, triadColorZ];

/// The colour of what the 2D sketcher shows as fully held (`SketchCanvas`).
const Color _held = Color(0xFF2E7D32);
const Color _selected = Color(0xFF9C27B0);

/// A relation or size that does not go with the others.
const Color _wrong = Color(0xFFD32F2F);
const Color _noteInk = Color(0xFF1A1C1E);

/// What the next tap goes to, or is level with.
const Color _caught = Color(0xFFFF8F00);

/// Paints an open 3D sketch: axes, the plane, the lines and points, and what the next tap will do. [ink] is what reads well on the background.
class Sketch3DPainter extends CustomPainter {
  Sketch3DPainter(this.session, {required this.ink});

  final Sketch3DSession session;
  final Color ink;

  @override
  bool shouldRepaint(Sketch3DPainter old) => true;

  late Canvas _canvas;
  late SketchView _view;
  late Rect _screen;

  @override
  void paint(Canvas canvas, Size size) {
    final view = session.view;
    if (view == null) return;
    _canvas = canvas;
    _view = view;
    _screen = Offset.zero & size;
    canvas.clipRect(_screen);
    _ground();
    for (var k = 0; k < 3; k++) {
      _line(axisVector(k, -_far), axisVector(k, _far), axisColors[k].withValues(alpha: 0.5), 1, dash: (1.5, 5));
    }
    final drawing = session.drawing, drawingNow = session.mode == Sketch3DMode.draw;
    if (drawingNow && drawing.tool == DrawTool.draw && drawing.plane != null) _sheet(drawing.plane!, drawing.planeAt);
    if (drawingNow && drawing.base != null) _rails(drawing.base!);
    _axisNames(drawingNow ? drawing.base ?? Vector3.zero() : Vector3.zero());
    for (final (a, b) in drawing.walked) {
      _line(a, b, ink.withValues(alpha: 0.6), 1.5, dash: (2, 4));
    }
    _planes();
    _ofPart(session.toPart ?? session.partPointed, session.toPart == null ? _caught : _selected);
    _sketch(session.shown);
    _notes();
    drawing.making.forEach(_preview);
    if (drawingNow && session.pickingPlane) {
      _cursor();
    } else if (drawingNow) {
      _preview(session.look.preview);
      switch (session.look.proposal) {
        case final Proposal next:
          _next(next);
        case final MirrorProposal next:
          if (_at(next.at) case final at?) _ring(at);
        default:
          if (drawing.tool == DrawTool.box) _boxSizes(drawing.base!, drawing.boxReach);
      }
      if (drawing.tool == DrawTool.draw || drawing.tool.aims) _cursor();
    } else if (session.mode == Sketch3DMode.select) {
      _cursor();
      _box();
    }
  }

  /// What a tool will make, or the server is making.
  void _preview(Preview made) {
    for (final (a, b) in made.lines) {
      final k = axisOf(b - a);
      _line(a, b, k == null ? ink : axisColors[k], 2.5, dash: (8, 5));
    }
    for (final p in made.points) {
      if (_at(p) case final at?) _canvas.drawCircle(at, 5, Paint()..color = _selected);
    }
  }

  /// The numbers of a box frame, on the lines from its start.
  void _boxSizes(Vector3 from, Vector3 reach) {
    for (var k = 0; k < 3; k++) {
      if (reach[k] == 0) continue;
      if (_at(from + axisVector(k, reach[k] / 2)) case final at?) _label('${plainNumber(reach[k].abs(), 2)} mm', at, axisColors[k]);
    }
  }

  void _ring(Offset at) => _canvas.drawCircle(
      at,
      11,
      Paint()
        ..color = _caught
        ..strokeWidth = 2
        ..style = PaintingStyle.stroke);

  /// The plane features to choose from.
  void _planes() {
    for (final corners in session.planesShown) {
      final at = [for (final c in corners) _at(c)];
      if (at.contains(null)) continue;
      final outline = Path()..addPolygon([for (final c in at) c!], true);
      _canvas.drawPath(outline, Paint()..color = _caught.withValues(alpha: 0.12));
      _canvas.drawPath(
          outline,
          Paint()
            ..color = _caught
            ..style = PaintingStyle.stroke);
    }
  }

  /// Shows an edge or a corner of the part, or the borders of a face.
  void _ofPart(Caught? c, Color color) {
    if (c?.piece?.edge case final e?) _line(e.a, e.b, color.withValues(alpha: 0.6), 5);
    if (c?.face case final MeshFace f) {
      for (final (a, b) in f.borders) {
        _line(a, b, color.withValues(alpha: 0.8), 3);
      }
    }
    if (c?.partPoint == null) return;
    if (_at(c!.at) case final at?) _canvas.drawCircle(at, 9, Paint()..color = color.withValues(alpha: 0.5));
  }

  /// The box a mouse draws to select in.
  void _box() {
    final box = session.box;
    if (box == null) return;
    final color = session.boxCrosses ? kCrossingBoxColor : _selected;
    _canvas.drawRect(box, Paint()..color = color.withValues(alpha: 0.12));
    _canvas.drawRect(
        box,
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke);
  }

  /// Longer than anything in sight.
  double get _far => _view.mmPerPixel * (_screen.width + _screen.height) * 2 + _view.middle.length;

  Offset? _at(Vector3 p) {
    final q = _view.toScreen(p);
    return q == null ? null : Offset(q.x, q.y);
  }

  void _line(Vector3 a, Vector3 b, Color color, double width, {(double, double)? dash}) {
    var p = _at(a), q = _at(b);
    if (p == null && q == null) {
      // Both ends are behind the viewer. What is between may not be.
      final m = (a + b) * 0.5;
      if (_at(m) == null) return;
      _line(a, m, color, width, dash: dash);
      _line(m, b, color, width, dash: dash);
      return;
    }
    // The part in front of the viewer.
    if (p == null || q == null) {
      var seen = p == null ? b : a, unseen = p == null ? a : b;
      for (var i = 0; i < 24; i++) {
        final m = (seen + unseen) * 0.5;
        _at(m) == null ? unseen = m : seen = m;
      }
      p ??= _at(seen);
      q ??= _at(seen);
    }
    final piece = clipToRect(p!, q!, _screen.inflate(8));
    if (piece == null) return;
    final paint = Paint()
      ..color = color
      ..strokeWidth = width
      ..strokeCap = StrokeCap.round;
    if (dash == null) {
      _canvas.drawLine(piece.$1, piece.$2, paint);
      return;
    }
    final length = (piece.$2 - piece.$1).distance;
    if (length < 0.1) return;
    // Counted from the line's own start, so that the dashes do not run along it while the view moves.
    final way = (piece.$2 - piece.$1) / length, step = dash.$1 + dash.$2;
    final marks = <Offset>[];
    for (var t = -((piece.$1 - p).distance % step); t < length; t += step) {
      final from = math.max(t, 0.0), to = math.min(t + dash.$1, length);
      if (to > from) marks.addAll([piece.$1 + way * from, piece.$1 + way * to]);
    }
    _canvas.drawPoints(PointMode.lines, marks, paint);
  }

  /// A line, or one with part of a bend at an end.
  void _curve(List<Vector3> places, Color color, double width, {(double, double)? dash}) {
    final at = [for (final p in places) _at(p)];
    if (places.length > 2 && dash == null && !at.contains(null)) {
      // In one go: where pieces of a pale line lie over each other it would be darker.
      _canvas.drawPath(
          Path()..addPolygon([for (final p in at) p!], false),
          Paint()
            ..color = color
            ..strokeWidth = width
            ..strokeCap = StrokeCap.round
            ..strokeJoin = StrokeJoin.round
            ..style = PaintingStyle.stroke);
      return;
    }
    for (var i = 1; i < places.length; i++) {
      _line(places[i - 1], places[i], color, width, dash: dash);
    }
  }

  /// The radius of a bend, inside it. None where it is too small.
  void _radius(RoundCorner c) {
    final on = _at(c.middle), centre = _at(c.centre), from = _at(c.arc.first), to = _at(c.arc.last);
    if (on == null || centre == null || from == null || to == null || (to - from).distance < 14) return;
    final way = centre - on, scale = session.noteScale;
    _words('R ${plainNumber(c.radius, 2)}', on + (way.distance < 1 ? Offset.zero : way / way.distance * 18 * scale), null, scale);
  }

  /// Faint lines on the ground (Y is up), to see depth by.
  void _ground() {
    final step = niceStep(48 * _view.mmPerPixel), faint = ink.withValues(alpha: 0.09);
    const n = 12;
    // Nearly edge on it is only a smear.
    if (_view.up.y.abs() > 0.995) return;
    for (var i = -n; i <= n; i++) {
      if (i == 0) continue;
      _line(Vector3(i * step, 0, -n * step), Vector3(i * step, 0, n * step), faint, 1);
      _line(Vector3(-n * step, 0, i * step), Vector3(n * step, 0, i * step), faint, 1);
    }
  }

  void _sheet(SketchPlane plane, Vector3 at) {
    final half = math.min(_screen.width, _screen.height) * 0.42 * _view.mmPerPixel;
    final corners = [
      for (final (x, y) in const [(-1.0, -1.0), (1.0, -1.0), (1.0, 1.0), (-1.0, 1.0)]) _at(at + plane.across * (x * half) + plane.up * (y * half)),
    ];
    if (corners.contains(null)) return;
    final k = plane.axis, color = k == null ? ink : axisColors[k];
    final outline = Path()..addPolygon([for (final c in corners) c!], true);
    _canvas.drawPath(outline, Paint()..color = color.withValues(alpha: 0.10));
    _canvas.drawPath(
        outline,
        Paint()
          ..color = color.withValues(alpha: 0.45)
          ..style = PaintingStyle.stroke);
  }

  void _rails(Vector3 base) {
    final plane = session.drawing.tool == DrawTool.draw ? session.drawing.plane : null;
    if (plane != null) {
      for (final way in [plane.across, plane.up]) {
        final k = axisOf(way, 1e-6);
        _line(base - way * _far, base + way * _far, (k == null ? ink : axisColors[k]).withValues(alpha: 0.7), 1, dash: (4, 4));
      }
      return;
    }
    final lock = session.drawing.lock;
    for (var k = 0; k < 3; k++) {
      final alpha = lock == null ? 0.7 : (lock == k ? 1.0 : 0.15);
      _line(base - axisVector(k, _far), base + axisVector(k, _far), axisColors[k].withValues(alpha: alpha), lock == k ? 2 : 1, dash: (4, 4));
    }
  }

  /// X, Y and Z, each on the side of [from] where it grows.
  void _axisNames(Vector3 from) {
    final at = _at(from);
    if (at == null) return;
    for (var k = 0; k < 3; k++) {
      final on = _at(from + axisVector(k, 60 * _view.mmPerPixel));
      if (on == null || (on - at).distance < 12) continue;
      final way = (on - at) / (on - at).distance;
      _words(axisNames[k], at + way * 74 + Offset(way.dy.abs(), -way.dx.abs()) * 11, axisColors[k]);
    }
  }

  void _sketch(Sketch3DState state) {
    final chosen = session.drawing.selection, pointed = session.pointed, blamed = session.blamed;
    // A relation or a size shows what it is about.
    final about = <String>{}, wrong = <String>{};
    for (final (ids, on) in [({...chosen, if (pointed != null) pointed}, about), (blamed, wrong)]) {
      for (final id in ids) {
        final r = state.relationById(id), z = state.sizeById(id);
        final points = r?.points ?? z?.points ?? const <String>[];
        on.addAll([...points, ...?r?.lines, ...?z?.lines]);
        if (points.length == 2) {
          if (state.lineBetween(points[0], points[1]) case final l?) on.add(l.id);
        }
      }
    }
    final corners = roundCorners(state), bent = bentLines(state, corners);
    for (final c in corners) {
      // Where the lines would meet: the point is still there, to select and to measure from.
      final corner = state.placeOf(c.pointId)!;
      for (final end in [c.arc.first, c.arc.last]) {
        _line(corner, end, ink.withValues(alpha: 0.35), 1, dash: (3, 4));
      }
    }
    for (final l in state.lines) {
      final a = state.placeOf(l.a), b = state.placeOf(l.b);
      if (a == null || b == null) continue;
      final k = axisOf(b - a), dash = l.construction ? (8.0, 6.0) : null;
      if (chosen.contains(l.id) || l.id == pointed) {
        _curve(bent[l.id] ?? [a, b], _selected.withValues(alpha: chosen.contains(l.id) ? 0.6 : 0.35), 9);
      } else if (wrong.contains(l.id) || about.contains(l.id)) {
        _curve(bent[l.id] ?? [a, b], (wrong.contains(l.id) ? _wrong : _selected).withValues(alpha: 0.35), 9);
      }
      _curve(bent[l.id] ?? [a, b], k == null ? ink : axisColors[k], l.construction ? 1.5 : 3, dash: dash);
    }
    corners.forEach(_radius);
    final free = session.answer.freePointIds.toSet(), known = {for (final p in session.answer.state.points) p.id};
    void ring(String id, Offset at) {
      final strong = chosen.contains(id) || id == session.dragged, on = strong || id == pointed;
      if (!on && !about.contains(id) && !wrong.contains(id)) return;
      _canvas.drawCircle(at, 9, Paint()..color = (on || !wrong.contains(id) ? _selected : _wrong).withValues(alpha: strong ? 0.6 : 0.35));
    }

    for (final p in state.points) {
      final at = _at(p.at);
      if (at == null) continue;
      ring(p.id, at);
      // One the server has not answered about yet counts as free.
      _canvas.drawCircle(at, 4.5, Paint()..color = known.contains(p.id) && !free.contains(p.id) ? _held : ink);
    }
    for (final w in session.answer.warnings) {
      final place = w.pointId == null ? null : state.placeOf(w.pointId!), at = place == null ? null : _at(place);
      if (at == null) continue;
      _canvas.drawCircle(
          at,
          11,
          Paint()
            ..color = _wrong
            ..strokeWidth = 2
            ..style = PaintingStyle.stroke);
      _words(w.shortWords, at + const Offset(0, -20), _wrong, session.noteScale);
    }
    if (_at(Vector3.zero()) case final at?) {
      ring(originId, at);
      _canvas.drawCircle(at, 5, Paint()..color = _held);
      _canvas.drawCircle(
          at,
          8,
          Paint()
            ..color = ink.withValues(alpha: 0.6)
            ..style = PaintingStyle.stroke);
      if (state.points.isEmpty) _words('Origin', at + const Offset(-34, 14));
    }
  }

  /// The labels of the sizes and the marks of the relations.
  void _notes() {
    final chosen = session.mode == Sketch3DMode.select ? session.drawing.selection : const <String>{};
    final pointed = session.pointed, blamed = session.blamed, scale = session.noteScale, open = session.sizing?.size.id;
    for (final n in session.notes) {
      final on = chosen.contains(n.id) || n.id == open, wrong = blamed.contains(n.id);
      final color = wrong ? _wrong : on || n.id == pointed ? _selected : _noteInk;
      for (final (a, b) in n.guides) {
        _line(a, b, (wrong || on ? color : ink).withValues(alpha: wrong || on ? 1 : 0.45), 1, dash: (3, 3));
      }
      _canvas.save();
      _canvas.translate(n.middle.dx, n.middle.dy);
      _canvas.rotate(n.angle);
      final box = RRect.fromRectAndRadius(Rect.fromCenter(center: Offset.zero, width: n.half.dx * 2, height: n.half.dy * 2), const Radius.circular(4));
      final strong = wrong || on || n.id == pointed;
      _canvas.drawRRect(box, Paint()..color = (n.isSize ? const Color(0xFFFFFFFF) : const Color(0xFFFFF3D6)).withValues(alpha: strong ? 1 : 0.92));
      _canvas.drawRRect(
          box,
          Paint()
            ..color = strong ? color : const Color(0xFF9E9E9E)
            ..strokeWidth = strong ? 2 : 1
            ..style = PaintingStyle.stroke);
      if (n.isSize || n.picture == MarkPicture.letters) {
        final text = n.isSize ? noteText(n.text, color, scale) : markText(n.text, color, scale);
        text.paint(_canvas, Offset(-text.width / 2, -text.height / 2));
        text.dispose();
      } else {
        _canvas.scale(scale);
        _picture(n.picture!, color);
      }
      _canvas.restore();
    }
  }

  /// A relation's small picture, 12 by 12 around the middle.
  void _picture(MarkPicture picture, Color color) {
    final pen = Paint()
      ..color = color
      ..strokeWidth = 1.5
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    void line(double x, double y, double u, double v) => _canvas.drawLine(Offset(x, y), Offset(u, v), pen);
    void dot(double x, double y) => _canvas.drawCircle(Offset(x, y), 2, Paint()..color = color);
    switch (picture) {
      case MarkPicture.letters:
        break;
      case MarkPicture.parallel:
        line(-4, 4, 0, -4);
        line(0, 4, 4, -4);
      case MarkPicture.square:
        line(-4, 4, 4, 4);
        line(0, 4, 0, -4);
      case MarkPicture.equal:
        line(-4, -2, 4, -2);
        line(-4, 2, 4, 2);
      case MarkPicture.inLine:
        line(-5, 0, -1.5, 0);
        line(1.5, 0, 5, 0);
      case MarkPicture.onLine:
        line(-5, 4, 5, -4);
        dot(0, 0);
      case MarkPicture.middle:
        line(-5, 0, 5, 0);
        line(-5, -3, -5, 3);
        line(5, -3, 5, 3);
        dot(0, 0);
      case MarkPicture.pinned:
        dot(0, -3);
        line(0, -1, 0, 5);
      case MarkPicture.mirror:
        line(0, -5, 0, 5);
        _canvas.drawPath(Path()..addPolygon(const [Offset(-2, 0), Offset(-5, -3), Offset(-5, 3)], true), pen);
        _canvas.drawPath(Path()..addPolygon(const [Offset(2, 0), Offset(5, -3), Offset(5, 3)], true), pen);
      case MarkPicture.part:
        _canvas.drawRect(const Rect.fromLTRB(-4, -4, 4, 4), pen);
        dot(4, -4);
    }
  }

  /// What a tap will do.
  void _next(Proposal next) {
    final drawing = session.drawing, base = drawing.base, end = _at(next.end);
    final color = next.axis == null ? ink : axisColors[next.axis!];
    if (base != null) {
      _line(base, next.end, color, next.overLine == null ? 3 : 1.5, dash: (9, 6));
      final from = _at(base);
      if (from != null && end != null) {
        final piece = clipToRect(from, end, _screen.deflate(24));
        if (piece != null) {
          // On a line too short for it, it goes above.
          final short = (piece.$2 - piece.$1).distance < 90;
          _label(_measure(next), (piece.$1 + piece.$2) / 2 - Offset(0, short ? 34 : 0), color);
        }
      }
    } else if (next.fromEnd case final d? when end != null) {
      _label('${plainNumber(d, 2)} mm from the end', end + const Offset(0, -26), ink);
    }
    _ofPart(next.caught, _caught);
    if (end == null) return;
    _canvas.drawCircle(end, 5, Paint()..color = color);
    // What it goes to or is level with.
    final rings = {
      if (next.endId != null || next.caught != null) next.end,
      if (next.offPoint case final p?) p,
      for (final h in next.holds)
        if (h != null && h.point != drawing.startId && h.point != newPoint)
          if (drawing.state.placeOf(h.point) case final p?) p,
    };
    for (final p in rings) {
      final at = _at(p);
      if (at == null) continue;
      _ring(at);
      if (p != next.end) _line(p, next.end, _caught.withValues(alpha: 0.7), 1, dash: (3, 4));
    }
  }

  String _measure(Proposal next) {
    final drawing = session.drawing, across = next.across, up = next.up;
    if (drawing.tool == DrawTool.pull) return '${plainNumber(next.length, 2)} mm${drawing.copies > 1 ? ' × ${drawing.copies}' : ''}';
    if (drawing.plane == null || across == null || up == null) return '${plainNumber(next.length, 2)} mm';
    if (drawing.acrossUp) return '${plainNumber(across.abs(), 2)} across, ${plainNumber(up.abs(), 2)} up';
    final angle = next.angle;
    return '${plainNumber(next.length, 2)} mm${angle == null ? '' : ', ${plainNumber(angle, 1)}°'}';
  }

  /// A finger's cursor. A mouse has its own.
  void _cursor() {
    final p = session.pointer;
    if (p == null || p.isMouse) return;
    final at = Offset(p.at.x, p.at.y);
    for (final (color, width) in [(ink.computeLuminance() > 0.5 ? const Color(0xFF000000) : const Color(0xFFFFFFFF), 4.0), (ink, 1.8)]) {
      final paint = Paint()
        ..color = color
        ..strokeWidth = width;
      for (final way in const [Offset(1, 0), Offset(-1, 0), Offset(0, 1), Offset(0, -1)]) {
        _canvas.drawLine(at + way * 7, at + way * 18, paint);
      }
    }
  }

  TextPainter _text(String words, Color color, [double size = 13]) => TextPainter(
        text: TextSpan(text: words, style: TextStyle(color: color, fontSize: size, fontWeight: FontWeight.w600)),
        textDirection: TextDirection.ltr,
      )..layout();

  void _words(String words, Offset middle, [Color? color, double scale = 1]) {
    final text = _text(words, color ?? ink.withValues(alpha: 0.7), 12 * scale);
    text.paint(_canvas, middle - Offset(text.width / 2, text.height / 2));
    text.dispose();
  }

  void _label(String words, Offset middle, Color edge) {
    final text = _text(words, const Color(0xFF1A1C1E));
    final box = RRect.fromRectAndRadius(Rect.fromCenter(center: middle, width: text.width + 16, height: text.height + 8), const Radius.circular(5));
    _canvas.drawRRect(box, Paint()..color = const Color(0xFFFFFFFF));
    _canvas.drawRRect(
        box,
        Paint()
          ..color = edge
          ..strokeWidth = 2
          ..style = PaintingStyle.stroke);
    text.paint(_canvas, middle - Offset(text.width / 2, text.height / 2));
    text.dispose();
  }
}
