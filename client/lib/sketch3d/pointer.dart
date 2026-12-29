import 'package:vector_math/vector_math_64.dart';

import 'aim.dart';
import 'drawing.dart';
import 'proposal.dart';
import 'sketch_3d_state.dart' show originId;
import 'view_fit.dart';

/// One cursor for a finger and a mouse on a [Drawing]. A finger swipes it and taps anywhere; a mouse puts it where it points. Changing from one
/// to the other keeps the line and the digits.
///
/// The screen feeds it: [fingerDown], [swipe] and [tap] for a finger, [mouseTo] and [tap] for a mouse, and [view] each time its camera moves,
/// every frame of a zoom too. After each action it asks [fit] where the view should go.
class DrawingPointer {
  DrawingPointer(this.drawing, this._view) : _at = Vector2(_view.width / 2, _view.height / 2), _isMouse = drawing.pointing == Pointing.mouse;

  final Drawing drawing;

  /// Where the cursor is on the screen.
  Vector2 get at => (_sits ? _view.toScreen(drawing.cursorPlace) : null) ?? _at;
  Vector2 _at;

  bool get isMouse => _isMouse;
  bool _isMouse;

  /// A finger's cursor sits on the place the last action ended at, also when that moves, until it is swiped off.
  bool _sits = true;

  /// Where a mouse was when it drew the last line. Until it moves from there a click means finish: the view zooms under it, so it may no
  /// longer be on the end of that line.
  Vector2? _drewAt;

  /// The cursor stays this far inside the view.
  static const double _margin = 4;

  Aim get aim => _view.aimAt(at);
  bool get isStill => _drewAt != null;

  Aimed? get proposal => drawing.proposal(aim, still: isStill);
  String get says => drawing.say(aim, still: isStill);
  String get keeps => drawing.keeps(aim, still: isStill);

  SketchView get view => _view;
  SketchView _view;

  /// The view moved, or turned. A finger's cursor moves with it: a swipe made while it zooms must still go the way it was meant.
  set view(SketchView to) {
    if (!_isMouse && !_sits) {
      final by = drawing.base ?? drawing.cursorPlace, was = _view.toScreen(by), now = to.toScreen(by);
      if (now != null && was != null) _at = _at + (now - was);
    }
    _view = to;
    drawing.viewChanged(aim);
  }

  void _use({required bool mouse}) {
    _at = at;
    _sits = false;
    _isMouse = mouse;
    drawing.pointing = mouse ? Pointing.mouse : Pointing.finger;
  }

  /// A finger touches the view. After a mouse, the cursor comes back to the end of the line; with digits typed it stays where it showed the way.
  void fingerDown() {
    if (!_isMouse) return;
    _use(mouse: false);
    _drewAt = null;
    if (!drawing.hasDigits) _sits = true;
  }

  void swipe(double dx, double dy) {
    fingerDown();
    final from = at;
    _sits = false;
    _at = Vector2((from.x + dx).clamp(_margin, _view.width - _margin), (from.y + dy).clamp(_margin, _view.height - _margin));
    drawing.moved(aim);
  }

  void mouseTo(double x, double y) {
    if (!_isMouse) _use(mouse: true);
    _sits = false;
    _at = Vector2(x, y);
    if (_drewAt case final from?) {
      if (from.distanceTo(_at) < _margin) return;
      _drewAt = null;
    }
    drawing.moved(aim);
  }

  /// Something was done: a finger's cursor goes to where it ended, and a mouse that has not moved since has not pointed anywhere yet.
  void _done() {
    if (_isMouse) {
      _drewAt = drawing.isDrawing ? at.clone() : null;
    } else {
      _sits = true;
    }
  }

  /// Call after an action that is not one of this class: Undo, Done, a button of [drawing] that moves the drawing on.
  void drawingChanged() {
    _drewAt = null;
    if (!_isMouse) _sits = true;
  }

  DrawingEdit? tap() {
    final place = drawing.cursorPlace, base = drawing.base;
    final edit = drawing.tap(aim, still: isStill);
    if (edit != null || !identical(place, drawing.cursorPlace) || base != drawing.base) _done();
    return edit;
  }

  void walk() {
    final place = drawing.cursorPlace;
    drawing.walk(aim, still: isStill);
    if (!identical(place, drawing.cursorPlace)) _done();
  }

  void key(String k) => drawing.key(k, aim, still: isStill);

  DrawingEdit? startPull() {
    final edit = drawing.startPull(aim);
    drawingChanged();
    return edit;
  }

  /// On a part the origin may be far from the sketch, and is of no use until something is drawn from it.
  List<Vector3> get _points => [
        for (final p in drawing.state.places)
          if (p.key != originId || drawing.startsAtOrigin || drawing.state.usesPoint(originId)) p.value,
        if (drawing.base case final b?) b,
        for (final made in drawing.making) ...made.places,
      ];

  /// Every line there is, and every point as a line without length.
  Iterable<(Vector3, Vector3)> get drawn => [
        for (final l in drawing.state.lines)
          if ((drawing.state.placeOf(l.a), drawing.state.placeOf(l.b)) case (final a?, final b?)) (a, b),
        for (final made in drawing.making) ...made.lines,
        for (final p in _points) (p, p),
      ];

  /// Nothing is drawn, or walked to, away from the origin.
  bool get isBlank => _points.every((p) => p.length2 == 0);

  /// Where the view should go now, or null to stay: to hold the whole sketch, and the end of what is being typed when that is out of sight. On a
  /// part it goes no closer by itself, so that the part stays in view.
  ViewFit? fit({bool always = false, double covered = 0}) {
    final points = _points;
    if (drawing.hasDigits) {
      final next = proposal, ends = [if (next is Proposal) next.end, ...drawing.previewOf(next).places];
      const side = 20, top = 40;
      bool seen(Vector3 p) {
        final end = _view.toScreen(p);
        return end != null && end.x > side && end.x < _view.width - side && end.y > top && end.y < _view.height - top;
      }

      return ends.every(seen) ? null : fitView(_view, [...points, ...ends], always: true, closer: drawing.startsAtOrigin);
    }
    if (isBlank) return blankFit(_view.width, _view.height);
    return fitView(_view, points, always: always, closer: always || drawing.startsAtOrigin, covered: covered);
  }
}
