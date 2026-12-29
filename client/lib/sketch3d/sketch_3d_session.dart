import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' show Offset, Rect;
import 'package:vector_math/vector_math_64.dart';

import '../api/sketch_3d_api.dart';
import '../api/sketch_api_client.dart' show ApiException;
import 'drawing.dart';
import 'geometry.dart';
import 'notes.dart';
import 'part_offers.dart';
import 'part_shapes.dart';
import 'pointer.dart';
import 'point_drag.dart';
import 'preview.dart';
import 'proposal.dart';
import 'sketch_3d_state.dart';
import 'sketch_3d_steps.dart';
import 'targets.dart';
import 'things.dart';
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

/// A size being typed: a new one, or one that is there.
class Sizing {
  Sizing(this.size, {required this.isNew});

  /// As it is now: the server's answer may change it while it is typed.
  Sketch3DSize size;
  final bool isNew;
  String digits = '';
}

/// One open 3D sketch: the [drawing], the finger or mouse on it, and the server. Everything the user does shows at once and is sent in order,
/// one call at a time; what the server refuses is taken back.
class Sketch3DSession extends ChangeNotifier {
  Sketch3DSession({required this.api, required this.partId, required Sketch3DAnswer opened, this.onPart = false, bool snap = true, bool infer = true, String Function()? newId})
      : featureId = opened.id,
        _opened = opened.state,
        _answer = opened,
        drawing = Drawing(state: opened.state, newId: newId, startsAtOrigin: !onPart) {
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
    _notes = null;
    if (_pointer case final p?) {
      p.view = view;
    } else {
      _pointer = DrawingPointer(drawing, view);
    }
  }

  /// The user has moved the view by hand, so it stays where it is as long as what is being drawn is in sight.
  bool viewByHand = false;

  ({Aimed? proposal, String says, String keeps, Preview preview})? _looked;

  /// What the next tap does, and the words for it. Worked out once for every change.
  ({Aimed? proposal, String says, String keeps, Preview preview}) get look => _looked ??= _look();

  ({Aimed? proposal, String says, String keeps, Preview preview}) _look() {
    final p = _pointer;
    const none = Preview.nothing;
    if (p == null) return (proposal: null, says: '', keeps: '', preview: none);
    if (mode == Sketch3DMode.select) return (proposal: null, says: _saysSelected(), keeps: _keepsSelected(), preview: none);
    if (mode == Sketch3DMode.turn) return (proposal: null, says: 'Swipe to turn the view', keeps: '', preview: none);
    if (pickingPlane) {
      final says = drawing.note.isNotEmpty ? drawing.note : '${drawing.pointing.click} a flat face or a plane to draw on';
      return (proposal: null, says: says, keeps: '', preview: none);
    }
    final next = _proposalOnPart(p), note = drawing.note;
    return (
      proposal: next,
      says: note.isNotEmpty ? note : drawing.sayOf(next, p.aim),
      keeps: note.isEmpty && drawing.isDrawing && next is Proposal ? next.keepsWords : drawing.makes(next),
      preview: drawing.previewOf(next),
    );
  }

  // The part.

  /// The bodies that can be seen, to draw on and to.
  PartShapes get part => _part;
  PartShapes _part = PartShapes.none;

  /// The plane features that can be seen.
  List<PartPlane> _planes = const [];

  /// Tells nobody, as [viewChanged].
  void showPart(PartShapes part, List<PartPlane> planes) {
    if (!identical(part, _part)) _toPart = null;
    _part = part;
    _planes = planes;
    _looked = null;
    if (!canPickPlane) _pickingPlane = false;
  }

  /// What the next tap does, with what of the part is near where it goes.
  Aimed? _proposalOnPart(DrawingPointer p) {
    drawing.part = PartTargets.none;
    final first = p.proposal;
    if (part.isEmpty) return first;
    drawing.part = part.near(p.view, drawing.aimMeant(p.aim), from: drawing.base, to: first is Proposal ? first.end : null);
    return p.proposal;
  }

  bool get canPickPlane => !part.isEmpty || _planes.isNotEmpty;

  /// The next tap picks a plane or a flat face to draw on.
  bool get pickingPlane => _pickingPlane;
  bool _pickingPlane = false;
  set pickingPlane(bool to) {
    _pickingPlane = to && canPickPlane && mode == Sketch3DMode.draw;
    drawing.note = '';
    _aimedByFinger = false;
    _changed();
  }

  /// Half the side of the square a plane feature is shown as.
  double get _halfPlane => view == null ? 0 : math.min(view!.width, view!.height) * 0.22 * view!.mmPerPixel;

  /// The plane features to choose from, each as its corners.
  List<List<Vector3>> get planesShown => pickingPlane ? [for (final p in _planes) p.corners(_halfPlane)] : const [];

  void _pickPlane(Vector2? finger) {
    final p = _pointer!, direct = finger != null && !p.isMouse && !_aimedByFinger;
    final found = planeAt(part, _planes, view!.aimAt(direct ? finger : p.at), _halfPlane);
    _letGo();
    final face = found?.face, plane = found?.plane;
    if (face == null && plane == null) {
      drawing.note = found == null ? 'Nothing there. ${drawing.pointing.click} a flat face or a plane' : 'That face is not flat';
      return _changed();
    }
    _pickingPlane = false;
    // A plane goes through where a run is. The run that an empty sketch starts with is not the user's.
    if (drawing.startsAtOrigin && drawing.state.points.isEmpty && drawing.walked.isEmpty) drawing.finish();
    var at = plane?.at ?? found!.at;
    // Numbers on a face go from its nearest corner.
    if (face != null && face.corners.isNotEmpty) at = face.corners.reduce((a, b) => b.distanceTo(found!.at) < a.distanceTo(found.at) ? b : a);
    set((d) => d.setPlane(SketchPlane.picked(at: at, normal: plane?.normal ?? face!.normal, ref: plane?.ref ?? face!.plane)));
  }

  /// What of the part was tapped in Select, for the point or line that is selected. It goes with that.
  Caught? get toPart => _toPart;
  Caught? _toPart;

  /// What of the part a tap would take now.
  Caught? get partPointed {
    final p = _pointer;
    if (p == null || part.isEmpty) return null;
    if (pickingPlane) {
      final found = planeAt(part, _planes, view!.aimAt(p.at), _halfPlane);
      return found?.face == null ? null : Caught(found!.at, face: found.face);
    }
    return mode == Sketch3DMode.select && _drag == null && _box == null && drawing.selection.isNotEmpty && pointed == null ? part.at(view!, p.at) : null;
  }

  ({List<Sketch3DRelation> relations, List<Sketch3DSize> sizes}) get _offeredToPart {
    final old = toReplace(drawing.state, drawing.selection);
    final (:points, :lines) = partsOf(drawing.state, drawing.selection);
    return offeredToPart(drawing.state, old?.points ?? points, old?.lines ?? [for (final l in lines) l.id], _toPart!,
        isFree: old != null || !isSettled ? null : answer.freePointIds.contains, value: old?.value);
  }

  /// What a new relation or size to the part takes the place of, if anything.
  Sketch3DStep? get _replaced => switch (_toPart == null ? null : toReplace(drawing.state, drawing.selection)) { final old? => delete([old.id]), _ => null };

  Sketch3DMode _mode = Sketch3DMode.draw;

  /// What is selected comes from drawing, not from Select.
  bool _runSelected = true;

  Sketch3DMode get mode => _mode;
  set mode(Sketch3DMode to) {
    // Turning the view leaves a tool as it is.
    if (to == Sketch3DMode.select) _closeTool();
    // Drawing leaves its run selected, for Pull and Mirror. A tap in Select would take a line off that.
    if (to == Sketch3DMode.select && _runSelected) drawing.selection = {};
    if (tool == DrawTool.draw) _runSelected = to == Sketch3DMode.draw || _runSelected && to == Sketch3DMode.turn;
    _mode = to;
    _toPart = null;
    _pickingPlane = false;
    _letGo();
    _sizing = null;
    _forgetRefusal();
    _changed();
    if (to == Sketch3DMode.select) _fit();
  }

  // The tools for one step: Pull, Mirror, Box frame, Split, Bend. The pointer and the pad are theirs until it is done.

  /// The mode to go back to after the tool.
  Sketch3DMode? _toolFrom;

  DrawTool get tool => drawing.tool;

  bool canStart(DrawTool tool) {
    if (_pointer == null || mode == Sketch3DMode.turn && drawing.tool == DrawTool.draw) return false;
    return drawing.canStart(tool) && (tool != DrawTool.box || (_toolFrom ?? mode) == Sketch3DMode.draw);
  }

  void startTool(DrawTool tool) {
    // From Turn, back to what was going on.
    if (tool == drawing.tool) {
      _mode = Sketch3DMode.draw;
      return _changed();
    }
    if (!canStart(tool)) return;
    final from = _toolFrom ?? _mode;
    _letGo();
    _sizing = null;
    _toPart = null;
    _pickingPlane = false;
    _forgetRefusal();
    _toolFrom = from;
    _mode = Sketch3DMode.draw;
    _doAndSit(() {
      if (tool == DrawTool.pull) return _pointer!.startPull();
      if (tool == DrawTool.mirror) return drawing.startMirror();
      drawing.startNumbers(tool);
      return null;
    });
  }

  /// Draw, from anywhere: a tool is left.
  void draw() {
    _closeTool();
    mode = Sketch3DMode.draw;
  }

  void _closeTool() {
    if (tool == DrawTool.draw) return;
    drawing.cancelTool();
    _backFromTool();
  }

  void _backFromTool() {
    if (_mode != Sketch3DMode.turn) _mode = _toolFrom ?? _mode;
    _toolFrom = null;
  }

  /// Takes the bend off that is open.
  void unbend() => _do(drawing.unbend);

  /// How much of the view's height the bar of what is selected takes. In Select the sketch is kept clear of it, so that the view does not have to
  /// move when the bar comes.
  double barHeight = 0;
  double get _covered => mode == Sketch3DMode.select && view != null ? math.min(barHeight, view!.height * 0.4) : 0;

  /// What went wrong last, for a while: unlike `drawing.note` it does not go with the next move.
  String get notice => _notice;
  String _notice = '';
  Timer? _noticeEnds;

  void _tell(String words, {bool stays = false}) {
    _notice = words;
    _noticeEnds?.cancel();
    if (stays) return;
    _noticeEnds = Timer(const Duration(seconds: 8), () {
      _forgetRefusal();
      _notice = '';
      _changed();
    });
  }

  /// The last thing the server refused, until the user goes on: what is to blame, and what could be done instead.
  Sketch3DRefused? _refused;

  /// For a size that can not be 0: the relation that means the same, and the size it would take the place of.
  Sketch3DRelation? get instead => _instead;
  Sketch3DRelation? _instead;
  String? _insteadOf;

  void _forgetRefusal() {
    if (_refused == null) return;
    _noticeEnds?.cancel();
    _notice = '';
    _refused = null;
    _instead = null;
    _insteadOf = null;
  }

  /// The relations and sizes that do not go together, as the server says.
  Set<String> get blamed => {
        for (final id in [...?_refused?.blamed, for (final w in answer.warnings) ...w.blamed, ...lost])
          if (drawing.state.has(id)) id,
      };

  /// The relations and sizes whose thing of the part is gone.
  Set<String> get lost => {for (final w in answer.warnings) if (w.type == 'lost_reference' && w.id != null) w.id!};

  void _changed() {
    if (_toolFrom != null && tool == DrawTool.draw) _backFromTool();
    if (drawing.selection.isEmpty) _toPart = null;
    _looked = null;
    _notes = null;
    if (_sizing case final z?) {
      if (!_isThere(z)) {
        _sizing = null;
      } else {
        z.size = z.isNew ? z.size.withValue(_measured(z.size) ?? z.size.value) : drawing.state.sizeById(z.size.id)!;
      }
    }
    // The server, or Delete, may have taken the point away under the finger.
    if (dragged ?? _grabbed case final id? when drawing.state.placeOf(id) == null) _letGo();
    if (!_disposed) notifyListeners();
  }

  /// What a new size is now. One to the part that takes the place of another keeps the value of that.
  double? _measured(Sketch3DSize size) {
    if (_toPart?.face case final f? when size.part != null) {
      final at = size.points.isEmpty ? null : drawing.state.placeOf(size.points.single);
      return at == null || toReplace(drawing.state, drawing.selection) != null ? null : (at - f.at).dot(f.normal).abs();
    }
    return measured(drawing.state, size);
  }

  /// As [_changed] when only the pointer did: the labels stay where they are.
  void _pointerMoved() {
    _looked = null;
    if (!_disposed) notifyListeners();
  }

  bool _isThere(Sizing z) => z.isNew ? [...z.size.points, ...z.size.lines].every(drawing.state.has) : drawing.state.sizeById(z.size.id) != null;

  // Pointing. In Select a finger that starts on a point, or a mouse button pressed on one, drags it.

  /// Where the finger or the button went down.
  Vector2? _pressed;

  /// The point that will move once the pointer has.
  String? _grabbed;
  PointDrag? _drag;

  /// The point that is being dragged.
  String? get dragged => _drag?.pointId;

  /// The box a mouse draws, from where it was pressed.
  Rect? get box => _box;
  Rect? _box;

  /// Drawn from right to left, a box takes what it touches; the other way only what is inside it. As everywhere in the app.
  bool get boxCrosses => _box != null && _pressed != null && _pointer != null && _pointer!.at.x < _pressed!.x;

  /// A finger has put the cursor somewhere since the last tap, so the tap is for what is there. If not, it is for what the finger is on.
  bool _aimedByFinger = false;

  /// As far as the viewport lets a tap move.
  static const double _tapSlop = 10;

  /// A finger hides what it is on, so it may be this much further off than a cursor.
  static const double _fingerSlack = 8;

  void _letGo() {
    _pressed = null;
    _grabbed = null;
    _drag = null;
    _box = null;
    _onHeldPoint = false;
    _aimedByFinger = false;
  }

  String? _pointToDrag(Vector2 at, double slack) {
    final id = _pointAt(at, slack);
    return id != null && PointDrag.canMove(answer.shared, id) ? id : null;
  }

  void fingerDown([Vector2? at]) {
    _pointer?.fingerDown();
    _pressed = at;
    _grabbed = at == null || mode != Sketch3DMode.select ? null : _pointToDrag(at, _fingerSlack);
    _changed();
  }

  /// [at]: where the finger is now. The cursor goes slower than that.
  void swiped(double dx, double dy, [Vector2? at]) {
    if (_grabbed != null && at != null) return _dragTo(at);
    if (mode == Sketch3DMode.select || pickingPlane) {
      // A finger is never quite still in a tap.
      if (!_aimedByFinger && at != null && _pressed != null && _pressed!.distanceTo(at) <= _tapSlop) return;
      _aimedByFinger = true;
    }
    _pointer?.swipe(dx, dy);
    _pointerMoved();
  }

  void mouseDown(Vector2 at) {
    if (mode != Sketch3DMode.select) return;
    _pressed = at;
    _grabbed = _pointToDrag(at, 0);
    final id = _grabbed == null ? _pointAt(at, 0) : null;
    _onHeldPoint = id != null && id != originId;
  }

  /// The mouse was pressed on a point that can not move: pulling at it says why nothing happens.
  bool _onHeldPoint = false;

  void mouseAt(double x, double y) {
    _pointer?.mouseTo(x, y);
    final from = _pressed, at = Vector2(x, y);
    if (from == null || mode != Sketch3DMode.select) return _pointerMoved();
    if (_grabbed != null) return _dragTo(at);
    if (_onHeldPoint) {
      if (from.distanceTo(at) > _tapSlop) {
        _onHeldPoint = false;
        _pressed = null;
        _tell('That point can not move: its sizes and relations hold it');
      }
    } else if (_box != null || from.distanceTo(at) > _tapSlop) {
      _box = Rect.fromPoints(Offset(from.x, from.y), Offset(x, y));
    }
    _pointerMoved();
  }

  void _dragTo(Vector2 at) {
    final v = view, from = _pressed;
    if (v == null || from == null) return;
    if (_drag == null) {
      if (from.distanceTo(at) <= _tapSlop) return;
      _sizing = null;
      _forgetRefusal();
      _drag = PointDrag(drawing.state, _grabbed!, answer.shared);
    }
    // The point keeps the place it was taken at under the finger.
    if (v.toScreen(_drag!.from) case final start?) _drag!.moveTo(v.aimAt(start + (at - from)), snap: drawing.snap);
    _changed();
  }

  /// The finger or the button is up after a drag.
  void released() {
    final drag = _drag, box = _box, crosses = boxCrosses;
    final aimed = _aimedByFinger;
    _letGo();
    _aimedByFinger = aimed;
    if (drag != null) {
      final places = drag.places;
      if (places.isNotEmpty) _do(() => drawing.change([move({drag.pointId: drag.to})], moved: places));
    }
    if (box != null) _selectIn(box, crosses);
    _changed();
  }

  /// A second finger came, or the pointer was taken away: what it was doing does not count.
  void interrupted() {
    _letGo();
    _changed();
  }

  /// The sketch as it is shown: with the points where a drag has them.
  Sketch3DState get shown => switch (_drag) { final d? => _shownDrag(d), _ => drawing.state };
  Sketch3DState _shownDrag(PointDrag d) => _dragged?.$1 == d.to && identical(_dragged?.$2, drawing.state) ? _dragged!.$3 : (_dragged = (d.to, drawing.state, drawing.state.moved(d.places))).$3;
  (Vector3, Sketch3DState, Sketch3DState)? _dragged;

  /// A tap anywhere, a click, Enter or the big button. [at]: where the finger was.
  void tap([Vector2? at]) {
    final p = _pointer;
    if (p == null) return;
    if (mode == Sketch3DMode.select) return _select(at);
    if (mode != Sketch3DMode.draw) return;
    if (pickingPlane) return _pickPlane(at);
    _lookNow();
    _do(p.tap);
  }

  /// What a tap does goes by what of the part is near the cursor now, also when nothing was painted since it moved.
  void _lookNow() => look;

  // Selecting.

  /// How large labels and marks are drawn.
  double noteScale = 1;

  List<Note>? _notes;

  /// The labels of the sizes and the marks of the relations, as they are on the screen now.
  List<Note> get notes => _notes ??= _placeNotes();

  List<Note> _placeNotes() {
    final v = view;
    if (v == null) return const [];
    final select = mode == Sketch3DMode.select;
    return placeNotes(shown, v,
        relations: select, keep: {if (select) ...drawing.selection, ...blamed}, added: _sizing?.isNew ?? false ? _sizing!.size : null, ratio: slopeAsRatio, scale: noteScale);
  }

  static const double _pointReach = 16, _lineReach = 11;

  /// The point nearest to [at]; of two behind each other the one in front.
  String? _pointAt(Vector2 at, double slack) {
    final v = view;
    if (v == null) return null;
    return _nearest([
      for (final p in drawing.state.places)
        if (v.toScreen(p.value) case final q?) (p.key, q.distanceTo(at), p.value),
    ], _pointReach + slack);
  }

  String? _nearest(List<(String, double, Vector3)> all, double within) {
    final towards = view!.aimAt(Vector2(view!.width / 2, view!.height / 2)).direction;
    (String, double, Vector3)? best;
    for (final one in all) {
      if (one.$2 > within) continue;
      final gap = best == null ? -1.0 : one.$2 - best.$2;
      if (gap < -0.5 || gap <= 0.5 && one.$3.dot(towards) < best!.$3.dot(towards) - samePlace) best = one;
    }
    return best?.$1;
  }

  String? _lineAt(Vector2 at, double slack) {
    final found = <(String, double, Vector3)>[];
    for (final l in drawing.state.lines) {
      final a = drawing.state.placeOf(l.a), b = drawing.state.placeOf(l.b);
      if (a == null || b == null) continue;
      final p = view!.toScreen(a), q = view!.toScreen(b);
      if (p == null || q == null) continue;
      final d = q - p, t = d.length2 == 0 ? 0.0 : ((at - p).dot(d) / d.length2).clamp(0.0, 1.0);
      found.add((l.id, (p + d * t).distanceTo(at), a + (b - a) * t));
    }
    return _nearest(found, _lineReach + slack);
  }

  /// What a pointer at [at] is on: a label or a mark, then a point, then a line. Close to a label is only on it when there is nothing else: they
  /// lie beside their lines.
  String? _thingAt(Vector2 at, [double slack = 0]) {
    if (view == null) return null;
    String? noteAt(double slack) {
      for (final n in notes) {
        if (drawing.state.has(n.id) && n.contains(Offset(at.x, at.y), slack)) return n.id;
      }
      return null;
    }

    return noteAt(0) ?? _pointAt(at, slack) ?? _lineAt(at, slack) ?? (slack > 0 ? noteAt(slack) : null);
  }

  /// What is under the cursor in Select.
  String? get pointed {
    final p = _pointer;
    return p == null || mode != Sketch3DMode.select || _drag != null || _box != null ? null : _thingAt(p.at);
  }

  bool _isLineOrPoint(String id) => drawing.state.placeOf(id) != null || drawing.state.lineById(id) != null;

  void _select(Vector2? finger) {
    final direct = finger != null && !_pointer!.isMouse && !_aimedByFinger;
    final id = direct ? _thingAt(finger, _fingerSlack) : pointed;
    final ofPart = id != null || drawing.selection.isEmpty ? null : part.at(view!, direct ? finger : _pointer!.at, slack: direct ? _fingerSlack : 0);
    _letGo();
    if (ofPart != null) {
      _sizing = null;
      _forgetRefusal();
      _toPart = ofPart;
      return _changed();
    }
    if (id == null) return clearSelection();
    choose(id);
  }

  /// A tap on [id]. Lines and points add up, a relation or a size is alone; a second tap takes it off again. A size opens for typing, and then
  /// what it is about stays selected.
  void choose(String id) {
    if (drawing.state.sizeById(id) case final z? when aboutSelection(drawing.state, drawing.selection).sizes.contains(z)) {
      return _sizing?.size.id == id ? cancelSize() : startSize(z);
    }
    final had = drawing.selection.contains(id);
    _sizing = null;
    _forgetRefusal();
    if (_isLineOrPoint(id)) {
      final now = {for (final s in drawing.selection) if (_isLineOrPoint(s)) s};
      drawing.selection = had ? (now..remove(id)) : {...now, id};
    } else {
      drawing.selection = had ? {} : {id};
      _toPart = null;
      if (drawing.state.sizeById(id) case final z? when !had) _sizing = Sizing(z, isNew: false);
    }
    _changed();
  }

  void clearSelection() {
    // A tool works on what is selected.
    _closeTool();
    drawing.selection = {};
    _sizing = null;
    _forgetRefusal();
    _changed();
  }

  /// Every line. Points come with them.
  void selectAll() {
    if (mode != Sketch3DMode.select) return;
    _toPart = null;
    drawing.selection = {for (final l in drawing.state.lines) l.id};
    _sizing = null;
    _forgetRefusal();
    _changed();
  }

  /// Adds the lines in [box], or where there are none the points.
  void _selectIn(Rect box, bool crosses) {
    final v = view!, state = drawing.state;
    Offset? at(String id) => switch (v.toScreen(state.placeOf(id)!)) { final q? => Offset(q.x, q.y), _ => null };
    final found = <String>{};
    for (final l in state.lines) {
      final a = at(l.a), b = at(l.b);
      if (a == null || b == null) continue;
      final inside = box.contains(a) && box.contains(b);
      if (inside || crosses && (box.contains(a) || box.contains(b) || clipToRect(a, b, box) != null)) found.add(l.id);
    }
    if (found.isEmpty) {
      for (final p in state.places) {
        if (at(p.key) case final q? when box.contains(q)) found.add(p.key);
      }
    }
    _sizing = null;
    _forgetRefusal();
    drawing.selection = {for (final id in drawing.selection) if (_isLineOrPoint(id)) id, ...found};
  }

  /// What Delete takes: the size that is open, or else what is selected.
  Set<String> get _toDelete => switch (_sizing) { final z? when !z.isNew => {z.size.id}, _ => {...drawing.selection}..remove(originId) };

  bool get canDelete => _toDelete.isNotEmpty;

  void deleteSelection() {
    final ids = _toDelete;
    if (ids.isEmpty) return;
    _do(() => drawing.change([delete(ids)]));
  }

  /// Whether all the selected lines are for construction; null when no line is selected.
  bool? get isConstruction {
    final lines = partsOf(drawing.state, drawing.selection).lines;
    return lines.isEmpty ? null : lines.every((l) => l.construction);
  }

  void toggleConstruction() {
    final to = isConstruction;
    if (to == null) return;
    _do(() => drawing.change([
          for (final l in partsOf(drawing.state, drawing.selection).lines)
            if (l.construction == to) setLine(l.id, construction: !to),
        ]));
  }

  String _saysSelected() {
    final state = shown;
    String place(Vector3 p) => [for (var k = 0; k < 3; k++) '${axisNames[k]} ${plainNumber(p[k])}'].join(', ');
    if (_drag case final d?) return place(d.to);
    if (_sizing case final z? when !z.isNew) return sizeWords(z.size, ratio: slopeAsRatio);
    final chosen = drawing.selection;
    if (chosen.isEmpty) return '${drawing.pointing.click} a line or a point to select it';
    if (_toPart case final to?) {
      final (:relations, :sizes) = _offeredToPart;
      return 'With ${partWords(to)}${relations.isEmpty && sizes.isEmpty ? ': nothing to add' : ''}';
    }
    if (lost.contains(chosen.first)) return 'What this follows of the part is gone. ${drawing.pointing.click} something else of the part, or delete it';
    if (state.relationById(chosen.first) case final r?) return relationWords(state, r);
    if (state.sizeById(chosen.first) case final z?) return sizeWords(z, ratio: slopeAsRatio);
    final (:points, :lines) = partsOf(state, chosen);
    if (lines.isEmpty) {
      if (points.length == 1) return points.single == originId ? 'The origin' : 'A point at ${place(state.placeOf(points.single)!)}';
      if (points.length > 2) return '${points.length} points';
      return '2 points, ${plainNumber(state.placeOf(points[0])!.distanceTo(state.placeOf(points[1])!), 2)} mm apart';
    }
    if (points.isNotEmpty) return '${_count(lines.length, 'line')} and ${_count(points.length, 'point')}';
    var length = 0.0;
    int? axis;
    for (final l in lines) {
      final way = state.placeOf(l.b)! - state.placeOf(l.a)!;
      length += way.length;
      axis = axisOf(way);
    }
    final mm = '${plainNumber(length, 2)} mm';
    if (lines.length > 1) return '${lines.length} lines, $mm in all';
    return axis == null ? 'A sloping line, $mm' : 'A line along ${axisNames[axis]}, $mm';
  }

  static String _count(int n, String thing) => n == 1 ? '1 $thing' : '$n ${thing}s';

  /// What to do with the size that is open.
  String _keepsSelected() => switch (_sizing) {
        null => '',
        final z when z.isNew && z.digits.isEmpty => '${sizeName(z.size)}: type it, or Set to keep it as it is',
        final z => '${sizeName(z.size)}: type it, then Set',
      };

  // Sizes and relations by hand.

  Sizing? get sizing => _sizing;
  Sizing? _sizing;

  /// Slopes are shown and typed as "1 in n".
  bool get slopeAsRatio => _slopeAsRatio;
  bool _slopeAsRatio = false;
  set slopeAsRatio(bool to) {
    _slopeAsRatio = to;
    _sizing?.digits = '';
    _changed();
  }

  bool _ratioFor(Sketch3DSize z) => z.kind == 'slope' && slopeAsRatio;

  /// What can be given to what is selected.
  List<Sketch3DSize> get sizesToAdd => mode != Sketch3DMode.select
      ? const []
      : _toPart != null
          ? _offeredToPart.sizes
          : offeredSizes(drawing.state, drawing.selection);
  List<Sketch3DRelation> get relationsToAdd => mode == Sketch3DMode.select && _toPart != null
      ? _offeredToPart.relations
      : mode == Sketch3DMode.select ? offeredRelations(drawing.state, drawing.selection, isFree: (id) => !isSettled || answer.freePointIds.contains(id)) : const [];

  /// The size the digits are for: the open one, or the first that typing would open.
  Sketch3DSize? get sizeToType {
    if (mode != Sketch3DMode.select) return null;
    if (_sizing case final z?) return z.size;
    final (:points, :lines) = partsOf(drawing.state, drawing.selection);
    if (points.isEmpty && lines.length == 1) {
      for (final z in drawing.state.sizes) {
        if (z.kind == 'length' && z.lines.single == lines.single.id) return z;
      }
    }
    return sizesToAdd.firstOrNull;
  }

  /// Opens [size] for typing: one that is there, or one of [sizesToAdd].
  void startSize(Sketch3DSize size) {
    _forgetRefusal();
    _sizing = Sizing(size, isNew: drawing.state.sizeById(size.id) == null);
    _changed();
  }

  void cancelSize() {
    _sizing = null;
    _forgetRefusal();
    _changed();
  }

  void _typeSize(String k) {
    if (_sizing == null) {
      final z = sizeToType;
      if (z == null || k == '<') return;
      startSize(z);
    }
    final z = _sizing!, d = z.digits;
    if (k == '<') {
      if (d.isNotEmpty) z.digits = d.substring(0, d.length - 1);
    } else if (d.length < 9 && !(k == '.' && d.contains('.'))) {
      z.digits = k == '.' && d.isEmpty ? '0.' : '$d$k';
    }
    _changed();
  }

  /// Keeps the size that is open: as typed, or with nothing typed as it is now.
  void setSizing() {
    final z = _sizing;
    if (z == null) return;
    if (z.digits.isEmpty && !z.isNew) return cancelSize();
    if (z.digits.isEmpty && drawing.isGuessed) {
      // "As it is" is known when the server has answered. Never sent later by itself: the user may do something else first.
      _tell('The last change is still being worked out: press Set again in a moment');
      _changed();
      return;
    }
    var value = z.size.value;
    if (z.digits.isNotEmpty) {
      value = double.parse(z.digits);
      // "1 in 0" goes straight up.
      if (_ratioFor(z.size)) value = value == 0 ? 90 : degreesOf(value);
    }
    final size = z.size, old = z.isNew ? _replaced : null;
    _sizing = null;
    _toPart = null;
    if (!z.isNew) {
      _do(() => drawing.change([setSize(size.id, value)]));
      return;
    }
    final id = drawing.newId();
    _do(() => drawing.change([
          addSize(Sketch3DSize(id: id, kind: size.kind, points: size.points, lines: size.lines, axis: size.axis, plane: size.plane, part: size.part, value: value)),
          if (old != null) old,
        ]));
  }

  /// Puts one of [relationsToAdd] on, or [instead].
  void relate(Sketch3DRelation relation) {
    final id = drawing.newId(), gone = identical(relation, _instead) ? _insteadOf : null;
    final old = _replaced;
    _toPart = null;
    // The new one comes first: a point that nothing holds or uses is taken away with the old one.
    _do(() => drawing.change([addRelation(relation.named(id, (n) => n)), if (gone != null) delete([gone]) else if (old != null) old]));
  }

  // Drawing.

  void key(String k) {
    if (mode == Sketch3DMode.select) return _typeSize(k);
    if (mode != Sketch3DMode.draw || pickingPlane) return;
    _lookNow();
    _pointer?.key(k);
    _changed();
    _fit();
  }

  void walk() {
    if (mode != Sketch3DMode.draw || pickingPlane) return;
    _lookNow();
    _do(() {
      _pointer?.walk();
      return null;
    });
  }

  void startHere() => _doAndSit(drawing.startHere);

  /// Done: the run ends.
  void finishRun() {
    if (!pickingPlane) return _doAndSit(drawing.finish);
    pickingPlane = false;
  }

  /// Points from a file: see [Drawing.addPlaces].
  void addPlaces(List<Vector3> places, {List<(int, int)> lines = const []}) {
    draw();
    _doAndSit(() => drawing.addPlaces(places, lines: lines));
    fitAll();
  }

  /// A change of how the next line is drawn: a plane, a lock, a box, a switch.
  void set(void Function(Drawing drawing) how) {
    _pickingPlane = false;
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
    if (mode == Sketch3DMode.select) _forgetRefusal();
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
    final to = p.fit(covered: _covered);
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
    final to = _pointer?.fit(always: true, covered: _covered);
    if (to != null) return _goTo(to);
    // One point has no size.
    if (onPart && drawing.state.lines.isEmpty && !drawing.hasDigits) onFitPart?.call();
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
    _letGo();
    _sizing = null;
    _forgetRefusal();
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
    _letGo();
    _sizing = null;
    _forgetRefusal();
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
          // Not when another Undo waits to be sent: what is shown is newer than this, and goes next.
          if (_calls.every((c) => c.edit != null)) drawing.replaced(got.state);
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
        if (waited) _tellRefused(error, edit.steps);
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

  /// Why, with the names of what is to blame. In Select it stays until the user goes on, for there is something to look at or to choose.
  void _tellRefused(Sketch3DRefused error, List<Sketch3DStep> steps) {
    _forgetRefusal();
    _refused = error;
    final state = drawing.state, at = error.index, step = at != null && at >= 0 && at < steps.length ? steps[at] : null;
    var words = error.message;
    // What was to be replaced is back, and is selected as before.
    final old = steps.length < 2 ? null : [for (final s in steps) if (s['op'] == 'delete') ...(s['ids'] as List).cast<String>()].firstOrNull;
    if (mode == Sketch3DMode.select && drawing.selection.isEmpty && old != null && state.has(old)) drawing.selection = {old};
    final size = switch (step?['op']) {
      'add_size' => Sketch3DSize.fromJson(step!),
      'set_size' => state.sizeById(step!['id'] as String),
      _ => null,
    };
    if (error.wantsRelation && size != null) {
      _instead = relationInstead(state, size, (step!['value'] as num).toDouble());
      _insteadOf = step['op'] == 'set_size' ? size.id : old;
      words = isAngle(size)
          ? 'A size can not say that. ${_instead == null ? 'The line is held already' : 'Use a relation instead'}'
          : _instead == null
              ? 'That would make a line vanish'
              : words;
    } else if (error.measured case final now? when size != null) {
      final it = Sketch3DSize(kind: size.kind, points: size.points, lines: size.lines, axis: size.axis, plane: size.plane, value: now);
      words = 'The sketch already fixes that: ${sizeWords(it, ratio: slopeAsRatio)}';
    } else if (error.blamed.isNotEmpty) {
      final names = [
        for (final id in error.blamed)
          if (state.relationById(id) case final r?) relationWords(state, r) else if (state.sizeById(id) case final z?) sizeWords(z, ratio: slopeAsRatio),
      ];
      if (names.isNotEmpty) words = '$words: ${names.take(4).join('; ')}${names.length > 4 ? ' and ${names.length - 4} more' : ''}';
    }
    _tell(words, stays: mode == Sketch3DMode.select);
  }

  /// Whether [edit] was still there to take back, with all that came after it.
  bool _takeBack(DrawingEdit edit) {
    if (!drawing.isWaiting(edit)) return false;
    final chosen = drawing.selection;
    drawing.refused(edit, '');
    // What the user picked while it was on its way stays picked.
    if (!_runSelected) drawing.selection = {for (final id in chosen) if (drawing.state.has(id)) id};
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
    _pickingPlane = false;
    _closeTool();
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
