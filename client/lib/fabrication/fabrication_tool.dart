import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';

import '../api/fabrication_api.dart';
import '../api/sketch_api_client.dart' show ApiException;
import 'fabrication_state.dart';

/// What the panel is about besides the frame as a whole.
sealed class FrameFocus {
  const FrameFocus();
}

/// Where these [ends] of members meet.
class JointFocus extends FrameFocus {
  const JointFocus(this.ends);

  final List<String> ends;
}

/// Lines that are members, by their member ids: never none.
class MemberFocus extends FrameFocus {
  const MemberFocus(this.ids);

  final Set<String> ids;
}

/// The cut list and the bars to buy.
class CutListFocus extends FrameFocus {
  const CutListFocus();
}

/// One run of the Fabrication tool: the frame as the user wants it, and the calls that bring the server's to it. `PartScreen` owns one for
/// its whole life; it decides when the tool opens and closes, and draws the members.
///
/// A tap changes [state] at once. One call is on its way at a time; what is tapped meanwhile goes together in the next one, and an answer
/// never undoes a newer tap.
class FabricationTool extends ChangeNotifier {
  FabricationTool({
    required this.api,
    required this.onMade,
    required this.onTaken,
    required this.findMade,
    required this.delete,
    this.firstLeft,
    String Function()? newId,
  }) : newId = newId ?? const Uuid().v4;

  final FabricationApi api;
  final String Function() newId;

  /// The feature was made (or found, see [findMade]).
  final void Function(String featureId) onMade;

  /// The server took a change: the members can be drawn again.
  final Future<void> Function() onTaken;

  /// Looks in the part for the fabrication that has any of these sources: one whose making was never answered.
  final Future<FabricationAnswer?> Function(String partId, Set<String> sourceIds) findMade;

  /// False when the user would not have it: something else is built on the frame, and would go too.
  final Future<bool> Function(String partId, String featureId) delete;

  /// The first of these features that the part still has. A frame that has to be made again goes before it: edges go by their number, and
  /// what comes after the frame may have changed the numbers.
  final Future<String?> Function(String partId, List<String> featureIds)? firstLeft;

  /// The features that came after the frame when it was opened.
  List<String> _after = const [];
  String? _insertBefore;

  String? _partId;
  bool get active => _partId != null;
  String? get partId => _partId;

  String? featureId;

  /// Whether the frame was there before this run.
  bool get editing => _before != null;
  FabricationState? _before;

  /// What lines tapped next are made of.
  SectionChoice? section;

  /// Waiting for a tap on the sketch that is to be taken whole.
  bool pickingSketch = false;

  /// The frame as the user has it.
  FabricationState get state => _state;
  FabricationState _state = FabricationState.empty;

  /// The newest answer: what of [state] is built.
  FabricationAnswer? answer;
  FabricationState _accepted = FabricationState.empty;

  final List<FabricationState> _undo = [];
  final List<FabricationState> _redo = [];
  bool get canUndo => _undo.isNotEmpty && !closing;
  bool get canRedo => _redo.isNotEmpty && !closing;

  /// Why the last change was not taken; [canRetry] when it still can be.
  String? error;
  bool canRetry = false;

  /// Why the last tap did nothing: until the next one that does.
  String? hint;

  /// What is being changed or looked at: null for the frame itself, with taps that add lines.
  FrameFocus? get focus => _focus;
  FrameFocus? _focus;

  void setFocus(FrameFocus? to) {
    if (!active || closing || identical(to, _focus)) return;
    _focus = to is MemberFocus && to.ids.isEmpty ? null : to;
    _step = null;
    hint = null;
    pickingSketch = false;
    notifyListeners();
  }

  /// Done or Cancel is under way.
  bool closing = false;
  bool _cancelling = false;

  // A call got no answer, so it may have been done all the same.
  bool _unsure = false;
  Set<String> _sentIds = {};

  Future<void>? _run;
  bool get working => _run != null;
  int _opened = 0;

  void open(String partId, SectionChoice section, {FabricationAnswer? edit, List<String> after = const []}) {
    close();
    _after = after;
    _partId = partId;
    this.section = section;
    if (edit != null) {
      featureId = edit.id;
      answer = edit;
      _before = _accepted = _state = edit.state;
    }
    notifyListeners();
  }

  void close() {
    _opened++;
    _partId = null;
    featureId = null;
    _before = null;
    section = null;
    pickingSketch = false;
    _focus = null;
    _step = null;
    _state = _accepted = FabricationState.empty;
    answer = null;
    _undo.clear();
    _redo.clear();
    error = hint = null;
    canRetry = closing = _cancelling = _unsure = false;
    _sentIds = {};
    _after = const [];
    _insertBefore = null;
  }

  bool _disposed = false;

  @override
  void dispose() {
    close();
    _disposed = true;
    super.dispose();
  }

  // An answer can come after the end.
  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  // What the last change was a part of.
  Object? _step;

  /// Makes [next] the frame. False when it is that already. Changes one after the other with the same [step] (a number as it is typed) are
  /// undone together.
  bool change(FabricationState next, {Object? step}) {
    if (!active || closing || next == _state) return false;
    if (step == null || step != _step || _undo.isEmpty) _undo.add(_state);
    _step = step;
    _steps++;
    _redo.clear();
    _set(next);
    return true;
  }

  /// Goes up with every step made, undone, redone or refused.
  int get steps => _steps;
  int _steps = 0;

  /// [forget]: as if the step had never been made, so there is no Redo of it.
  void undo({bool forget = false}) {
    if (!canUndo) return;
    _step = null;
    _steps++;
    if (!forget) _redo.add(_state);
    _set(_undo.removeLast());
  }

  void redo() {
    if (!canRedo) return;
    _step = null;
    _steps++;
    _undo.add(_state);
    _set(_redo.removeLast());
  }

  void setSection(SectionChoice choice) {
    section = choice;
    notifyListeners();
  }

  void setPickingSketch(bool on) {
    pickingSketch = on;
    hint = null;
    notifyListeners();
  }

  void say(String why) {
    hint = why;
    notifyListeners();
  }

  void retry() => _set(_state);

  void _set(FabricationState next) {
    _state = next;
    error = hint = null;
    canRetry = false;
    _start();
    notifyListeners();
  }

  /// The server does not have, or may not have, all that was asked for.
  bool get unsent => active && (_run != null || canRetry || _unsure || _behind);

  // Unsure whether the last call was done: the frame is sent again even when it is back to what was taken before.
  bool get _behind => featureId == null ? !_state.isEmpty : _unsure || _state != _accepted;

  void _start() {
    if (_run != null || !_behind) return;
    _run = _catchUp(_opened).whenComplete(() {
      _run = null;
      notifyListeners();
      if (active && !_cancelling && !canRetry) _start();
    });
  }

  /// [opened]: the run it is for. What is answered after that has ended is nobody's.
  Future<void> _catchUp(int opened) async {
    while (opened == _opened && active && !_cancelling && !canRetry && _behind) {
      final sent = _state;
      try {
        await _send(sent);
        if (opened != _opened) return;
      } on ApiException catch (e) {
        if (opened != _opened) return;
        if (e is FabricationRefused) {
          _takeRefusal(e, sent);
        } else {
          _unsure = true;
          error = e.message;
          canRetry = true;
        }
        notifyListeners();
        continue;
      }
      // Something was tapped meanwhile: what the server filled in is for an older frame.
      if (_state == sent) _state = _accepted;
      notifyListeners();
      if (!_cancelling) await onTaken();
    }
  }

  Future<void> _send(FabricationState sent) async {
    final partId = _partId!;
    final opened = _opened;
    if (featureId == null && _unsure) await _lookForMade(partId);
    if (opened != _opened) return;
    final id = featureId;
    if (id == null) {
      _sentIds = {..._sentIds, for (final s in sent.sources) s.id};
      final made = await api.create(partId, sent, insertBefore: _insertBefore);
      if (opened != _opened) return;
      _take(made);
      onMade(made.id);
    } else {
      final FabricationAnswer changed;
      try {
        changed = await api.putState(partId, id, sent);
      } on ApiException catch (e) {
        if (e.statusCode != 404 || opened != _opened) rethrow;
        // Deleted meanwhile, on another device: the user goes on with it here, so it is made again.
        final before = _after.isEmpty ? null : await firstLeft?.call(partId, _after);
        if (opened != _opened) return;
        _insertBefore = before;
        featureId = null;
        _unsure = false;
        if (_cancelling) return; // After Cancel it stays as the other device left it.
        return _send(sent);
      }
      if (opened != _opened) return;
      _take(changed);
    }
    _unsure = false;
  }

  Future<void> _lookForMade(String partId) async {
    final made = await findMade(partId, _sentIds);
    if (made == null || _partId != partId) return;
    _take(made);
    onMade(made.id);
  }

  void _take(FabricationAnswer taken) {
    featureId = taken.id;
    answer = taken;
    _accepted = taken.state;
    _focus = _stillThere(_focus, taken);
  }

  /// A member can be gone, and a joint can have lost or gained an end.
  static FrameFocus? _stillThere(FrameFocus? focus, FabricationAnswer answer) {
    switch (focus) {
      case MemberFocus(:final ids):
        final here = {for (final m in answer.members) ...m.lineIds}, left = ids.intersection(here);
        return left.isEmpty ? null : (left.length == ids.length ? focus : MemberFocus(left));
      case JointFocus(:final ends):
        FrameJoint? best;
        var most = 1;
        for (final j in answer.joints) {
          final shared = j.ends.where(ends.contains).length;
          if (shared > most) (best, most) = (j, shared);
        }
        if (best == null) return null;
        return best.ends.length == ends.length && most == ends.length ? focus : JointFocus(best.ends);
      case CutListFocus() || null:
        return focus;
    }
  }

  /// The joint in [focus], as it is built.
  FrameJoint? get focusedJoint => switch (_focus) {
        JointFocus(:final ends) => answer?.joints.where((j) => j.ends.length == ends.length && j.ends.every(ends.contains)).firstOrNull,
        _ => null,
      };

  /// Leaves out what the server will not have of [sent], here and in the history. What was tapped since then stays, and is sent next.
  void _takeRefusal(FabricationRefused refused, FabricationState sent) {
    error = refused.message;
    _step = null; // Its step goes: what is typed next is one of its own.
    _steps++;
    final taken = {for (final s in _accepted.sources) s.id};
    final named = sent.sources.where((s) => s.id == refused.sourceId).toList();
    final bad = named.isNotEmpty ? named : [for (final s in sent.sources) if (!taken.contains(s.id)) s];
    final ids = {for (final s in bad) s.id};
    FabricationState without(FabricationState state) => ids.fold(state, (left, id) => left.withoutSource(id));
    // A frame that another device deleted is being made again: the server has none to go back to, and what it took last may be what it refuses now.
    final again = featureId == null && !_accepted.isEmpty;
    if (again && named.isEmpty && sent == _accepted) {
      canRetry = true;
      return;
    }
    if (again && named.isNotEmpty) _accepted = without(_accepted);
    if (bad.isNotEmpty && (again && named.isNotEmpty || !bad.any((s) => s.isWholeSketch))) {
      _state = without(_state);
      for (final history in [_undo, _redo]) {
        for (var i = 0; i < history.length; i++) {
          history[i] = without(history[i]);
        }
      }
    } else {
      // A whole sketch took the place of its single lines, and a change to one names no source: back to what the server took last.
      final asked = _state;
      _state = _accepted.withChanges(sent, asked, not: ids);
      // What came after it has it, too.
      for (var i = _undo.lastIndexOf(sent) + 1; i > 0 && i < _undo.length; i++) {
        _undo[i] = _accepted.withChanges(sent, _undo[i], not: ids);
      }
      for (final history in [_undo, _redo]) {
        history.removeWhere((state) => state == sent || state.sources.any((s) => ids.contains(s.id)));
      }
    }
    // A step that changes nothing any more is no step.
    while (_undo.isNotEmpty && _undo.last == _state) {
      _undo.removeLast();
    }
    while (_redo.isNotEmpty && _redo.last == _state) {
      _redo.removeLast();
    }
  }

  /// All that was asked for has been answered.
  Future<void> settled() async {
    while (_run != null) {
      await _run;
    }
  }

  /// Done. False when the server does not have the frame as it is: it stays open, with [error].
  Future<bool> finish() async {
    if (!active || closing) return false;
    closing = true;
    canRetry = false;
    error = null;
    _start();
    notifyListeners();
    await settled();
    // An error by now is about the last taps: the user is to see it.
    if (error == null && !_behind && await _tried(_dropEmpty)) return true;
    closing = false;
    notifyListeners();
    return false;
  }

  /// A frame without lines is no feature.
  Future<bool> _dropEmpty() async {
    if (!_state.isEmpty) return true;
    if (featureId == null && _unsure) await _lookForMade(_partId!);
    final id = featureId;
    return id == null || await _deleted(id);
  }

  /// Cancel: a new frame goes, one that was there is put back. False when the server could not be reached: it stays open, with [error].
  Future<bool> cancel() async {
    if (!active || closing) return false;
    closing = _cancelling = true;
    notifyListeners();
    await settled();
    final partId = _partId!;
    final before = _before;
    final done = await _tried(() async {
      if (featureId == null && _unsure) await _lookForMade(partId);
      if (before != null) {
        if (featureId case final id? when _accepted != before || _unsure) {
          try {
            _take(await api.putState(partId, id, before));
          } on ApiException catch (e) {
            if (e.statusCode != 404) rethrow; // Deleted on another device: then it stays so.
          }
        }
      } else {
        if (featureId case final id?) return _deleted(id);
      }
      return true;
    });
    if (!done) {
      closing = _cancelling = false;
      notifyListeners();
    }
    return done;
  }

  Future<bool> _deleted(String id) async {
    try {
      return await delete(_partId!, id);
    } on ApiException catch (e) {
      if (e.statusCode != 404) rethrow;
      return true; // Gone already.
    }
  }

  Future<bool> _tried(Future<bool> Function() job) async {
    try {
      return await job();
    } on ApiException catch (e) {
      error = e.message;
      return false;
    }
  }
}
