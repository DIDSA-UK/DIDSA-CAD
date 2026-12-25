import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:vector_math/vector_math_64.dart';

import '../api/sketch_3d_api.dart';
import '../api/sketch_api_client.dart' show ApiException;
import 'drawing.dart';
import 'geometry.dart';
import 'pointer.dart';
import 'proposal.dart';
import 'sketch_3d_state.dart';
import 'sketch_3d_steps.dart';
import 'targets.dart';
import 'view_fit.dart';

enum Sketch3DMode { draw, select, turn }

/// One thing the user did, for Undo.
class _Did {
  _Did(this.before, this.edit);

  final DrawingSnapshot before;

  /// Null for a start or a walk, which the server does not know of.
  final DrawingEdit? edit;

  /// How things were when it was undone, for Redo.
  DrawingSnapshot? after;
}

/// One open 3D sketch: the [drawing], the finger or mouse on it, and the server. Everything the user does shows at once and is sent in order,
/// one call at a time; what the server refuses is taken back.
class Sketch3DSession extends ChangeNotifier {
  Sketch3DSession({required this.api, required this.partId, required Sketch3DAnswer opened, this.onPart = false, bool snap = true, bool infer = true, String Function()? newId})
      : featureId = opened.id,
        _opened = opened.state,
        _answer = opened,
        drawing = Drawing(state: opened.state, newId: newId) {
    drawing.offersCopies = false;
    if (!snap) drawing.toggleSnap();
    if (!infer) drawing.toggleInfer();
    drawing.note = '';
  }

  final Sketch3DApi api;
  final String partId;
  final String featureId;
  final Drawing drawing;

  /// There are bodies to see beside the sketch.
  final bool onPart;

  final Sketch3DState _opened;

  /// The last answer that still holds: which points are free, and the warnings.
  Sketch3DAnswer get answer => _answer;
  Sketch3DAnswer _answer;

  /// Asked for after an action: the view should go there.
  void Function(ViewFit to)? onFit;

  /// The view should show the part: there is no sketch to see yet.
  void Function()? onFitPart;

  // Looking.

  DrawingPointer? _pointer;

  /// Null until the view is there.
  DrawingPointer? get pointer => _pointer;

  SketchView? get view => _pointer?.view;

  /// The view moved: see `SpaceCursor.viewChanged`. Tells nobody; the caller rebuilds what shows words when it can.
  void viewChanged(SketchView view) {
    _looked = null;
    if (_pointer case final p?) {
      p.view = view;
    } else {
      _pointer = DrawingPointer(drawing, view);
    }
  }

  /// The user has moved the view by hand, so it stays where it is as long as what is being drawn is in sight.
  bool viewByHand = false;

  ({Aimed? proposal, String says, String keeps})? _looked;

  /// What the next tap does, and the words for it. Worked out once for every change.
  ({Aimed? proposal, String says, String keeps}) get look => _looked ??= _look();

  ({Aimed? proposal, String says, String keeps}) _look() {
    final p = _pointer;
    if (p == null) return (proposal: null, says: '', keeps: '');
    if (mode == Sketch3DMode.select) return (proposal: null, says: _saysSelected(), keeps: '');
    if (mode == Sketch3DMode.turn) return (proposal: null, says: 'Swipe to turn the view', keeps: '');
    final next = p.proposal, note = drawing.note;
    return (
      proposal: next,
      says: note.isNotEmpty ? note : drawing.sayOf(next, p.aim),
      keeps: note.isEmpty && drawing.isDrawing && next is Proposal ? next.keepsWords : '',
    );
  }

  Sketch3DMode _mode = Sketch3DMode.draw;
  Sketch3DMode get mode => _mode;
  set mode(Sketch3DMode to) {
    _mode = to;
    _changed();
  }

  /// What went wrong last, for a while: unlike `drawing.note` it does not go with the next move.
  String get notice => _notice;
  String _notice = '';
  Timer? _noticeEnds;

  void _tell(String words) {
    _notice = words;
    _noticeEnds?.cancel();
    _noticeEnds = Timer(const Duration(seconds: 8), () {
      _notice = '';
      notifyListeners();
    });
  }

  void _changed() {
    _looked = null;
    if (!_disposed) notifyListeners();
  }

  // Pointing.

  void fingerDown() {
    _pointer?.fingerDown();
    _changed();
  }

  void swiped(double dx, double dy) {
    _pointer?.swipe(dx, dy);
    _changed();
  }

  void mouseAt(double x, double y) {
    _pointer?.mouseTo(x, y);
    _changed();
  }

  /// A tap anywhere, a click, Enter or the big button.
  void tap() {
    final p = _pointer;
    if (p == null) return;
    if (mode == Sketch3DMode.select) return _select();
    if (mode == Sketch3DMode.draw) _do(p.tap);
  }

  // Selecting.

  /// The line under the cursor in Select.
  String? get pointedLine {
    final p = _pointer;
    if (p == null || mode != Sketch3DMode.select) return null;
    return Targets(drawing.state, PartTargets.none, p.aim).onPiece()?.piece?.line?.id;
  }

  void _select() {
    final id = pointedLine, now = drawing.selection;
    drawing.selection = id == null
        ? {}
        : now.contains(id)
            ? ({...now}..remove(id))
            : {...now, id};
    _changed();
  }

  void clearSelection() {
    drawing.selection = {};
    _changed();
  }

  void deleteSelection() {
    if (drawing.selection.isEmpty) return;
    final lines = drawing.selection;
    _do(() => drawing.change([delete(lines)]));
  }

  String _saysSelected() {
    final lines = [for (final id in drawing.selection) if (drawing.state.lineById(id) case final l?) l];
    if (lines.isEmpty) return '${drawing.pointing.click} a line to select it';
    var length = 0.0;
    int? axis;
    for (final l in lines) {
      final way = drawing.state.placeOf(l.b)! - drawing.state.placeOf(l.a)!;
      length += way.length;
      axis = axisOf(way);
    }
    final mm = '${plainNumber(length, 2)} mm';
    if (lines.length > 1) return '${lines.length} lines, $mm in all';
    return axis == null ? 'A sloping line, $mm' : 'A line along ${axisNames[axis]}, $mm';
  }

  // Drawing.

  void key(String k) {
    if (mode != Sketch3DMode.draw) return;
    _pointer?.key(k);
    _changed();
    _fit();
  }

  void walk() {
    if (mode != Sketch3DMode.draw) return;
    _do(() {
      _pointer?.walk();
      return null;
    });
  }

  void startHere() => _doAndSit(drawing.startHere);

  /// Done: the run ends.
  void finishRun() => _doAndSit(drawing.finish);

  /// A change of how the next line is drawn: a plane, a lock, a box, a switch.
  void set(void Function(Drawing drawing) how) {
    how(drawing);
    _changed();
  }

  void togglePlane() => set((d) => d.togglePlane(_pointer!.aim));

  void nextPlane() => set((d) => d.tab(_pointer!.aim));

  /// An action that is not the pointer's own: a finger's cursor goes to where it ended.
  void _doAndSit(DrawingEdit? Function() action) => _do(() {
        final edit = action();
        _pointer?.drawingChanged();
        return edit;
      });

  /// Does [action], remembers it for Undo and sends what it gives.
  void _do(DrawingEdit? Function() action) {
    final before = drawing.snapshot, edit = action();
    if (edit != null || drawing.movedOnSince(before)) {
      _done.add(_Did(before, edit));
      _undone.clear();
      _redoWhenSettled = 0;
    }
    if (edit != null) _send(edit);
    _changed();
    _fit();
  }

  void _fit() {
    final p = _pointer;
    if (p == null) return;
    if (viewByHand && _isSeen(drawing.cursorPlace) && !drawing.hasDigits) return;
    if (onPart && p.isBlank && !drawing.hasDigits) return _fitPart();
    final to = p.fit();
    if (to == null) return;
    viewByHand = false;
    _goTo(to);
  }

  /// The view went to the sketch, and so off the part.
  bool _leftPart = false;

  void _goTo(ViewFit to) {
    _leftPart = true;
    onFit?.call(to);
  }

  /// Back to the part when there is no sketch to see any more. Where it is already, the view is left alone.
  void _fitPart() {
    if (_leftPart) onFitPart?.call();
    _leftPart = false;
  }

  bool _isSeen(Vector3 place) {
    final v = view!, at = v.toScreen(place);
    return at != null && at.x > 0 && at.x < v.width && at.y > 0 && at.y < v.height;
  }

  /// To see all of the sketch, or the part while there is none.
  void fitAll() {
    viewByHand = false;
    if (onPart && (_pointer?.isBlank ?? false)) {
      _leftPart = true;
      return _fitPart();
    }
    final to = _pointer?.fit(always: true);
    if (to != null) _goTo(to);
  }

  // Undo and Redo.

  final List<_Did> _done = [], _undone = [];

  /// Redo asked for while the server was still busy: the state it puts back must not be overtaken by an older answer.
  int _redoWhenSettled = 0;

  bool get canUndo => _done.isNotEmpty;
  bool get canRedo => _undone.length > _redoWhenSettled;

  /// Whether the server was asked to change anything since the sketch was opened.
  bool _sentAnything = false;

  /// Whether [cancel] would lose anything. Undo alone does not say: its history goes when the server's sketch had to be taken over.
  bool get isChanged => canUndo || (_sentAnything && jsonEncode(drawing.state) != jsonEncode(_opened));

  void undo() {
    _redoWhenSettled = 0;
    if (_done.isEmpty) return;
    final did = _done.removeLast(), edit = did.edit;
    // Only what is known to be the server's sketch too can be put back.
    final known = edit == null || !drawing.isGuessed;
    did.after = drawing.snapshot;
    if (edit == null) {
      drawing.putRunBack(did.before);
    } else {
      final wasSent = !_calls.any((c) => c.edit == edit && !c.sent);
      drawing.undo(edit);
      _forgetTakenBack();
      if (wasSent) _putState();
    }
    known ? _undone.add(did) : _undone.clear();
    _pointer?.drawingChanged();
    _changed();
    _fit();
  }

  void redo() {
    if (!canRedo) return;
    if (!isSettled) {
      _redoWhenSettled++;
      return;
    }
    final did = _undone.removeLast();
    if (did.edit == null) {
      drawing.putRunBack(did.after!);
    } else {
      drawing.putBack(did.after!);
      _putState();
    }
    _done.add(did);
    _pointer?.drawingChanged();
    _changed();
    _fit();
  }

  // The server.

  /// What is still to be sent, and first the one that is on its way.
  final List<_Call> _calls = [];
  bool _busy = false;
  Completer<void>? _allAnswered;

  /// Everything the user did is on the server, or was taken back.
  bool get isSettled => _calls.isEmpty;
  Future<void> get settled => isSettled ? Future.value() : (_allAnswered ??= Completer()).future;

  /// A call failed and nobody knows whether the server did it: the whole sketch is sent before anything else is.
  bool _outOfStep = false;
  bool get isInStep => !_outOfStep;

  void _send(DrawingEdit edit) {
    if (_outOfStep) _calls.add(_Call(null));
    _outOfStep = false;
    _calls.add(_Call(edit));
    _sentAnything = true;
    unawaited(_run());
  }

  void _putState() {
    _outOfStep = false;
    // One that has not gone yet will take what the sketch is by then.
    if (_calls.isEmpty || _calls.last.edit != null || _calls.last.sent) _calls.add(_Call(null));
    _sentAnything = true;
    unawaited(_run());
  }

  void _forgetTakenBack() => _calls.removeWhere((c) => c.edit != null && !c.sent && !drawing.isWaiting(c.edit!));

  Future<void> _run() async {
    if (_busy) return;
    _busy = true;
    while (_calls.isNotEmpty && !_disposed) {
      final call = _calls.first..sent = true, edit = call.edit;
      try {
        final got = edit == null ? await api.putState(partId, featureId, drawing.settled) : await api.edit(partId, featureId, edit.steps);
        _calls.remove(call);
        _errorsInARow = 0;
        if (edit == null) {
          _answer = got;
          drawing.replaced(got.state);
        } else if (drawing.isWaiting(edit)) {
          _answer = got;
          drawing.accepted(edit, got.state, made: got.made);
        }
      } on Object catch (e) {
        _calls.remove(call);
        await _failed(edit, e);
      }
      while (_redoWhenSettled > 0 && isSettled) {
        _redoWhenSettled--;
        redo();
      }
      _changed();
    }
    _busy = false;
    _allAnswered?.complete();
    _allAnswered = null;
  }

  int _failures = 0;

  /// How often the server was there but could not take the whole sketch, since it last took anything.
  int _errorsInARow = 0;

  /// The server will not take it, however often it is sent. Another error may pass, but not when it comes twice.
  bool _isRefusal(Object error) {
    final code = error is ApiException ? error.statusCode : null;
    if (code == null) return false;
    return ++_errorsInARow > 1 || code >= 400 && code < 500 && code != 408 && code != 429;
  }

  Future<void> _failed(DrawingEdit? edit, Object error) async {
    _failures++;
    if (edit != null) {
      final waited = _takeBack(edit);
      if (error is Sketch3DRefused) {
        if (waited) _tell(error.message);
        return;
      }
    } else {
      if (_isRefusal(error)) {
        // The server does not want the sketch as it is here, so here it becomes as it is there.
        try {
          final got = await api.get(partId, featureId);
          _takeBackAll();
          _calls.clear();
          _answer = got;
          drawing.replaced(got.state);
          _done.clear();
          _undone.clear();
          _tell('That could not be put back: ${(error as ApiException).message}');
          return;
        } on Object {
          // It is as if the server was not there.
        }
      }
      // They were drawn on a sketch the server does not have.
      _takeBackAll();
    }
    _outOfStep = !_calls.any((c) => c.edit == null);
    _tell(error is ApiException && error.statusCode != null
        ? 'That was not saved: ${error.message}'
        : 'The server can not be reached. What you did last is not saved');
  }

  /// Whether [edit] was still there to take back, with all that came after it.
  bool _takeBack(DrawingEdit edit) {
    if (!drawing.isWaiting(edit)) return false;
    drawing.refused(edit, '');
    _forgetTakenBack();
    final at = _done.indexWhere((d) => d.edit == edit);
    if (at >= 0) _done.removeRange(at, _done.length);
    _undone.clear();
    _redoWhenSettled = 0;
    _pointer?.drawingChanged();
    return true;
  }

  /// Every edit that has not gone to the server.
  void _takeBackAll() {
    for (final c in [..._calls]) {
      if (c.edit case final edit? when !c.sent) _takeBack(edit);
    }
  }

  /// The user is done with the sketch: ends the run and waits for the server. False when the server does not have it all.
  Future<bool> save() async {
    final failures = _failures;
    finishRun();
    await settled;
    if (_outOfStep) {
      _putState();
      await settled;
    }
    // Something that was taken back just now is for the user to see first.
    return !_outOfStep && failures == _failures;
  }

  /// Puts the sketch back as it was when it was opened. False when the server did not: then what had not gone to it yet is no longer shown.
  Future<bool> cancel() async {
    _takeBackAll();
    _calls.removeWhere((c) => !c.sent);
    await settled;
    if (!_sentAnything) return true;
    try {
      await api.putState(partId, featureId, _opened);
      return true;
    } on Object catch (e) {
      _outOfStep = true;
      _tell(e is ApiException && e.statusCode != null ? e.message : 'The server can not be reached, so nothing was put back');
      _changed();
      return false;
    }
  }

  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    _noticeEnds?.cancel();
    super.dispose();
  }
}

/// A call to the server: [edit], or null to put the whole sketch there.
class _Call {
  _Call(this.edit);

  final DrawingEdit? edit;
  bool sent = false;
}
