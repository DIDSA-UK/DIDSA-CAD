import 'package:didsa_cad_client/sketch3d/drawing.dart';
import 'package:didsa_cad_client/sketch3d/pointer.dart';
import 'package:didsa_cad_client/sketch3d/sketch_3d_state.dart';
import 'package:didsa_cad_client/sketch3d/targets.dart';
import 'package:didsa_cad_client/sketch3d/view_fit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math_64.dart';

import 'fake_sketch_server.dart';

/// A user with a finger or a mouse, a screen that zooms by itself, and a server that may answer late.
class Hand {
  Hand({double width = 390, double height = 600, Sketch3DState? state, PartTargets part = PartTargets.none, Map<String, List<Vector3>> parts = const {}, this.late = 0})
      : server = FakeSketchServer(state, parts) {
    final blank = blankFit(width, height);
    var n = 0;
    drawing = Drawing(state: state, part: part, newId: () => 'n${n++}');
    pointer = DrawingPointer(drawing, FlatView(width: width, height: height, middle: blank.middle, mmPerPixel: blank.mmPerPixel));
    see(always: true);
  }

  final FakeSketchServer server;
  late final Drawing drawing;
  late final DrawingPointer pointer;

  /// How many edits may be on their way before the first is answered.
  final int late;
  final List<DrawingEdit> _sent = [];

  /// Every edit there was, for Undo.
  final List<DrawingEdit> edits = [];

  void send(DrawingEdit? edit) {
    if (edit != null) {
      edits.add(edit);
      _sent.add(edit);
    }
    answer(late);
    see();
  }

  void answer([int left = 0]) {
    while (_sent.length > left) {
      final edit = _sent.removeAt(0);
      final (:state, :made) = server.edit(edit.steps);
      drawing.accepted(edit, state, made: made);
    }
  }

  /// The view goes where the pointer says it should, in a few frames.
  void see({bool always = false}) {
    final to = pointer.fit(always: always), from = pointer.view;
    if (to == null) return;
    for (final share in [0.3, 0.7, 1.0]) {
      final now = to.from(from, share);
      pointer.view = (from as FlatView).at(middle: now.middle, mmPerPixel: now.mmPerPixel);
    }
  }

  Vector2 screen(Vector3 p) => pointer.view.toScreen(p)!;

  /// A finger, by [pixels] the way [direction] looks, from wherever the cursor is.
  void towards(Vector3 direction, [double pixels = 60]) {
    final d = screen(drawing.cursorPlace + direction.normalized() * 100) - screen(drawing.cursorPlace);
    // In a few bites, as a swipe comes.
    for (var i = 0; i < 4; i++) {
      pointer.swipe(d.x / d.length * pixels / 4, d.y / d.length * pixels / 4);
    }
  }

  void swipeTo(Vector3 p) {
    pointer.fingerDown();
    final to = screen(p) - pointer.at;
    for (var i = 0; i < 4; i++) {
      pointer.swipe(to.x / 4, to.y / 4);
    }
  }

  void mouseTo(Vector3 p) {
    final to = screen(p);
    pointer.mouseTo(to.x + 9, to.y - 9);
    pointer.mouseTo(to.x, to.y);
  }

  void type(String digits) {
    for (final k in digits.split('')) {
      pointer.key(k);
      see();
    }
  }

  void tap() => send(pointer.tap());

  void walk() {
    pointer.walk();
    see();
  }

  void finish() {
    final edit = drawing.finish();
    pointer.drawingChanged();
    send(edit);
  }

  void undo() {
    final edit = edits.removeLast();
    _sent.remove(edit);
    drawing.undo(edit);
    if (drawing.waiting == 0) server.state = drawing.state;
    pointer.drawingChanged();
    see();
  }

  Sketch3DState get state => drawing.state;

  /// The lines as pairs of whole-number places, for comparing.
  Set<String> get lines => {for (final l in state.lines) piece(state.placeOf(l.a)!, state.placeOf(l.b)!)};
}

String piece(Vector3 a, Vector3 b) {
  String one(Vector3 p) => p.storage.map((v) => v.toStringAsFixed(1).replaceFirst(RegExp(r'^-0\.0$'), '0.0')).join(' ');
  final ends = [one(a), one(b)]..sort();
  return ends.join(' to ');
}

Set<String> pieces(List<(List<num>, List<num>)> all) {
  Vector3 v(List<num> p) => Vector3(p[0].toDouble(), p[1].toDouble(), p[2].toDouble());
  return {for (final (a, b) in all) piece(v(a), v(b))};
}

Matcher near(Vector3 p, [double within = 0.01]) =>
    predicate<Vector3>((v) => v.distanceTo(p) <= within, 'within $within of $p');

final Vector3 x = Vector3(1, 0, 0), y = Vector3(0, 1, 0), z = Vector3(0, 0, 1);
