import 'package:uuid/uuid.dart';
import 'package:vector_math/vector_math_64.dart';

import 'aim.dart';
import 'bends.dart' as bends;
import 'geometry.dart';
import 'preview.dart';
import 'proposal.dart';
import 'sketch_3d_state.dart';
import 'sketch_3d_steps.dart';
import 'targets.dart';

/// What a tap makes. All but [draw] are for one step, and then [draw] is back.
enum DrawTool {
  draw('Draw'),
  pull('Pull', aims: true),
  mirror('Mirror', aims: true),
  box('Box frame'),
  split('Split'),
  bend('Bend');

  const DrawTool(this.words, {this.aims = false});

  final String words;

  /// The cursor shows where it goes, along an axis. The others only want numbers.
  final bool aims;
}

/// How the user points, for the words.
enum Pointing {
  finger('Tap', 'Swipe'),
  mouse('Click', 'Move'),
  controller('Pull the trigger', 'Point');

  const Pointing(this.click, this.move);

  final String click;
  final String move;
}

/// Everything about the drawing that Undo puts back.
class DrawingSnapshot {
  const DrawingSnapshot._(this.state, this._from, this._walked, this._run, this._firstId, this._loose, this.selection, this._last, this._onPicked, this._beforeRun, this._picks);

  final Sketch3DState state;
  final DrawFrom? _from;
  final List<(Vector3, Vector3)> _walked;
  final List<String> _run;
  final String? _firstId;
  final Set<String> _loose;
  final Set<String> selection;
  final String _last;
  final bool _onPicked;
  final (String, bool) _beforeRun;
  final int _picks;

  DrawingSnapshot _on(Sketch3DState state) =>
      DrawingSnapshot._(state, _from, _walked, _run, _firstId, _loose, selection, _last, _onPicked, _beforeRun, _picks);
}

/// One call to `/edit`. It remembers what to go back to when it is refused or undone.
class DrawingEdit {
  DrawingEdit._(this.steps, this._before, {this.moved = const {}, this.guessed = false, this.picks, this.preview = Preview.nothing});

  final List<Sketch3DStep> steps;

  /// Where a drag left the points: shown there until the server says where they are.
  final Map<String, Vector3> moved;

  /// The server may make something else of it than is shown.
  final bool guessed;

  /// For one whose result is selected: which selection it was done with ([Drawing._picks]).
  final int? picks;

  /// What the server will make of it, to show until it has.
  final Preview preview;

  /// Until the edits sent before this one are answered, their answers go in here too.
  DrawingSnapshot get before => _before;
  DrawingSnapshot _before;
}

/// Drawing in 3D, step by step: what a tap, a digit and each button do. It knows only an [Aim]; `pointer.dart` turns a finger or a mouse into
/// one.
///
/// Whatever returns a [DrawingEdit] wants it sent to `/edit`. Lines are shown before the server answers, so the next one can be drawn at
/// once: send the edits one after another, each when the one before it is answered, and pass every answer to [accepted] or [refused].
class Drawing {
  Drawing({Sketch3DState? state, String Function()? newId, this.part = PartTargets.none, this.pointing = Pointing.finger, this.startsAtOrigin = true})
      : _state = state ?? Sketch3DState(),
        _newId = newId ?? const Uuid().v4 {
    if (startsAtOrigin && _state.points.isEmpty) _startAt(originId);
  }

  /// An empty sketch has only the origin to start from, unless there is a part.
  final bool startsAtOrigin;

  final String Function() _newId;

  /// Where the last action ended: a finger's cursor goes there.
  Vector3 cursorPlace = Vector3.zero();

  Sketch3DState _state;
  Sketch3DState get state => _state;

  /// What of the part can be caught. The screen keeps it up to date.
  PartTargets part;

  Pointing pointing;

  DrawTool _tool = DrawTool.draw;
  DrawTool get tool => _tool;

  DrawFrom? _from;

  /// Drawing a run: a line goes on from [base].
  bool get isDrawing => _tool == DrawTool.draw && _from != null;
  String? get startId => _from?.startId;

  /// Where the next piece goes on from, or a pull starts. Null between runs.
  Vector3? get base => _tool == DrawTool.pull ? _pullBase : _from?.base;
  Vector3? get _pullBase => _pullFrom == null ? null : _state.placeOf(_pullFrom!);

  /// Each walk since the last line, from where to where.
  List<(Vector3, Vector3)> get walked => List.unmodifiable(_walked);
  List<(Vector3, Vector3)> _walked = [];

  /// The lines of the run so far, and its first point: going back to that one closes it.
  List<String> _run = [];
  String? _firstId;

  /// Points this run made without a line. Those still without one when it ends are taken away again.
  Set<String> _loose = {};

  /// What is selected: lines and points, or else one relation or size. A finished run is selected.
  Set<String> get selection => _selection;
  Set<String> _selection = {};
  set selection(Set<String> to) {
    _selection = to;
    _picks++;
  }

  /// Changes with every new selection.
  int _picks = 0;

  /// The lines Pull and Mirror work on.
  Set<String> get selectedLines => {for (final id in selection) if (_state.lineById(id) != null) id};

  /// An id for something the user makes without drawing it.
  String newId() => _newId();

  /// What the last action has to say. Gone with the next move.
  String note = '';

  // Modes.

  SketchPlane? _plane;
  SketchPlane? get plane => _plane;

  /// The first plane Tab turned on: back at it, the next Tab goes to the axes.
  SketchPlane? _firstPlane;

  /// Where the user was drawing last.
  String _last = originId;

  /// A picked plane was turned on between runs, and nothing has been drawn since.
  bool _onPicked = false;

  /// [_last] and [_onPicked] before this run, for one that comes to nothing.
  (String, bool) _beforeRun = (originId, false);

  /// The point the plane goes through between runs. Null for a picked plane, which is where it is until something is drawn on it.
  String? get _through => _onPicked && _plane?.at != null ? null : _last;

  /// Where the plane is drawn.
  Vector3 get planeAt => _from?.base ?? (_through == null ? _plane?.at : _state.placeOf(_through!)) ?? Vector3.zero();

  int? _lock;
  int? get lock => _lock;

  bool _snap = true;
  bool get snap => _snap;
  bool _infer = true;
  bool get infer => _infer;
  bool _other = false;

  int _copies = 1;
  int get copies => _copies;
  bool _join = true;
  bool get join => _join;

  /// The point a pull starts from.
  String? _pullFrom;

  /// The next digit begins the number of copies again.
  bool _freshCopies = true;

  /// Box frame: which way it goes from the start along X, Y and Z. Back into the view, as frames are drawn.
  final List<int> _signs = [1, 1, -1];
  List<int> get boxSigns => List.unmodifiable(_signs);
  bool _feet = true;

  /// Box frame: with the four lines at the bottom.
  bool get feet => _feet;

  // Digits.

  final List<String> _digits = ['', '', ''];
  int _field = 0;
  int get field => fields > 1 ? _field : 0;

  /// How many number boxes there are. Pull: the distance and the copies. Box frame: width, depth, height. Split: bays, or the widest they may be.
  int get fields => switch (_tool) {
        DrawTool.draw => hasTwoFields ? 2 : 1,
        DrawTool.pull || DrawTool.split => 2,
        DrawTool.mirror => 0,
        DrawTool.box => 3,
        DrawTool.bend => 1,
      };
  bool _acrossUp = false;

  /// The first direction that was typed for, kept while the aim stays near it.
  Aim? _latched;
  Vector2? _latchedFrom;

  /// The number boxes: length and angle, or across and up. On the axes only the first. A tool has its own ([fields]).
  List<String> get digits => List.unmodifiable(_digits.take(_tool == DrawTool.box ? 3 : 2));
  bool get hasDigits => _digits.any((d) => d.isNotEmpty);
  bool get hasTwoFields => _tool == DrawTool.draw && _plane != null && !_measuresLine;

  /// Digits for a first point on a line are the distance from its nearer end, with a plane on too.
  bool get _measuresLine {
    if (_tool != DrawTool.draw) return false;
    final at = _latched;
    if (at == null || _from != null || _plane == null || !hasDigits) return false;
    // Any length will do that no line is shorter than.
    final next = propose(_state, at, mode: mode, typed: const Typed(length: samePlace * 2), part: part, through: _through);
    return next is Proposal && next.fromEnd != null;
  }

  /// A first point has no line to measure a length or an angle on.
  bool get acrossUp => hasTwoFields && (_acrossUp || _from == null);

  Typed get typed {
    double? one(int i) => _digits[i].isEmpty ? null : double.parse(_digits[i]);
    if (!hasTwoFields) return Typed(length: one(0));
    return acrossUp ? Typed(across: one(0), up: one(1)) : Typed(length: one(0), angle: one(1));
  }

  DrawMode get mode => DrawMode(plane: _plane, lock: _lock, snap: _snap, infer: _infer, other: _other);

  // Looking.

  /// Where the next tap goes: [aim], or while digits are typed the way that was meant then.
  Aim aimMeant(Aim aim) => hasDigits ? _latched ?? aim : aim;

  /// What the next tap does. Null when [aim] points nowhere, and when it is [still] on the end of the line just drawn.
  Aimed? proposal(Aim aim, {bool still = false, bool walking = false}) {
    if (still) return null;
    final at = aimMeant(aim);
    switch (_tool) {
      case DrawTool.draw:
        return propose(_state, at, from: _from, mode: mode, typed: typed, part: part, through: _through, walking: walking);
      case DrawTool.pull:
        return proposePull(_state, at, _pullBase!, lock: _lock, typed: typed.length, snap: _snap, lines: selectedLines.length, part: part);
      case DrawTool.mirror:
        return proposeMirror(_state, at, selectedLines, lock: _lock);
      case DrawTool.box || DrawTool.split || DrawTool.bend:
        return null;
    }
  }

  /// What a tap makes besides one line: the copies [next] leads to, or what the numbers say.
  Preview previewOf(Aimed? next) {
    final key = (_state, _tool, selection, next, _digits.join(' '), _copies, _join, _feet, _signs.join(' '), startId);
    if (_previewed?.$1 != key) _previewed = (key, _preview(next));
    return _previewed!.$2;
  }

  (Object, Preview)? _previewed;

  Preview _preview(Aimed? next) {
    switch (_tool) {
      case DrawTool.pull when next is Proposal:
        return pulled(_state, selectedLines, next.end - _pullBase!, copies: _copies, join: _join);
      case DrawTool.mirror when next is MirrorProposal:
        return mirrored(_state, selectedLines, next.axis, next.at);
      case DrawTool.box:
        return boxed(_state, _from!.base, boxReach, feet: _feet);
      case DrawTool.split:
        final l = _state.lineById(selectedLines.single)!, bays = _bays;
        return bays == null || bays > _mostBays ? Preview.nothing : splitInto(_state.placeOf(l.a)!, _state.placeOf(l.b)!, bays);
      case DrawTool.bend:
        final arc = _number(0) == null ? null : bends.roundCorner(_state, selection.single, _number(0)!)?.arc;
        return arc == null || _whyNot(next) != null ? Preview.nothing : Preview(lines: [for (var i = 1; i < arc.length; i++) (arc[i - 1], arc[i])]);
      default:
        return Preview.nothing;
    }
  }

  double? _number(int i) => _digits[i].isEmpty ? null : double.parse(_digits[i]);

  /// Box frame: how far it goes along X, Y and Z. 0 for what is not typed yet.
  Vector3 get boxReach => Vector3((_number(0) ?? 0) * _signs[0], (_number(2) ?? 0) * _signs[1], (_number(1) ?? 0) * _signs[2]);

  /// Split: how many bays the numbers come to.
  int? get _bays {
    final l = _state.lineById(selectedLines.single)!, widest = _number(1);
    if (widest != null) return widest <= samePlace ? null : baysFor(_state.placeOf(l.a)!.distanceTo(_state.placeOf(l.b)!), widest);
    return _number(0)?.toInt();
  }

  static const int _mostBays = 200;

  /// Why the tool can not do what [next] or the numbers say, or null.
  String? _whyNot(Aimed? next) {
    if (next is CannotAim) return next.words;
    switch (_tool) {
      case DrawTool.draw:
        return null;
      case DrawTool.pull || DrawTool.mirror:
        if (next == null) return null;
        final made = previewOf(next).lines.length;
        if (_state.lines.length + made > mostLines) return 'That is more than $mostLines lines, the most a 3D sketch can have';
        return made == 0 ? 'Nothing new there: the lines are there already' : null;
      case DrawTool.box:
        for (final (i, name) in boxNames.indexed) {
          final v = _number(i);
          if (v != null && v <= samePlace) return 'Type a ${name.toLowerCase()} more than 0';
        }
        return isTyped && previewOf(next).isEmpty ? 'Nothing new there: the lines are there already' : null;
      case DrawTool.split:
        if (!hasDigits) return null;
        final bays = _bays;
        if (bays == null) return 'Type a width more than 0';
        if (bays > _mostBays) return 'That is more than $_mostBays bays';
        if (bays > 1) return null;
        return _digits[1].isEmpty ? 'Type 2 bays or more' : 'The whole line is no wider than that';
      case DrawTool.bend:
        final r = _number(0), most = bends.largestBend(_state, selection.single);
        if (most == null) return 'No corner of two lines any more: the bend can only be taken off';
        if (r == null) return null;
        if (r <= samePlace) return 'Type a radius more than 0';
        return r <= most * (1 + 1e-9) ? null : 'The lines are too short for that: ${plainNumber((most * 10 + 1e-6).floor() / 10)} mm at most';
    }
  }

  static const List<String> boxNames = ['Width', 'Depth', 'Height'];

  /// The numbers the tool wants are there, so a tap makes something.
  bool get isTyped => _tool == DrawTool.box ? _digits.every((d) => d.isNotEmpty) : hasDigits;

  /// Box frame: the first number that is missing, from the one being typed on. Null when all are there.
  int? get _nextBox => [for (var i = 0; i < 3; i++) (_field + i) % 3].where((i) => _digits[i].isEmpty).firstOrNull;

  /// What a tool that wants numbers says.
  String _sayTool() {
    if (!isTyped) {
      return switch (_tool) {
        DrawTool.box when _digits[_field].isEmpty => 'Type the ${boxNames[_field].toLowerCase()} of the frame',
        DrawTool.box => 'Next: the ${boxNames[_nextBox!].toLowerCase()}',
        DrawTool.split => 'Type how many bays, or how wide they may be',
        _ => 'Type the radius of the bend',
      };
    }
    String mm(double v) => plainNumber(v.abs(), 2);
    switch (_tool) {
      case DrawTool.box:
        return 'box frame, ${[for (var i = 0; i < 3; i++) mm(_number(i)!)].join(' by ')}';
      case DrawTool.split:
        final l = _state.lineById(selectedLines.single)!, n = _bays!;
        return 'split into $n bays of ${mm(_state.placeOf(l.a)!.distanceTo(_state.placeOf(l.b)!) / n)} mm';
      default:
        return 'bend with a radius of ${mm(_number(0)!)} mm';
    }
  }

  /// How many lines a tap makes, for Pull, Mirror and Box frame.
  String makes(Aimed? next) {
    if (note.isNotEmpty || _tool == DrawTool.draw || _tool == DrawTool.bend || _whyNot(next) != null) return '';
    final n = previewOf(next).lines.length;
    return n == 0 || _tool == DrawTool.box && !isTyped ? '' : 'Will make ${n == 1 ? '1 line' : '$n lines'}';
  }

  /// What the view says: the last [note], or what the next tap does.
  String say(Aim aim, {bool still = false}) => note.isNotEmpty ? note : sayOf(proposal(aim, still: still), aim);

  String sayOf(Aimed? next, Aim aim) {
    final click = pointing.click;
    if (_whyNot(next) case final why?) return why;
    if (_tool != DrawTool.draw && !_tool.aims) return isTyped ? '$click: ${_sayTool()}' : _sayTool();
    if (next is Proposal && next.free && selectedLines.isNotEmpty) return 'Pull or Mirror these, or ${click.toLowerCase()} to start here';
    if (next != null) return '$click: ${next.words}';
    if (_tool == DrawTool.mirror) return 'Move onto the point to mirror about';
    if (_tool == DrawTool.pull) return '${pointing.move} the way to pull';
    if (_from == null) return selectedLines.isNotEmpty ? 'Pull or Mirror these, or move onto a point to draw more' : 'Move onto a point or a line to start';
    if (_plane != null && isEdgeOn(_plane!, aim)) return edgeOn(_plane!);
    if (hasDigits) return 'Now move in a direction';
    return _canFinish ? '$click: finish here' : '${pointing.move} in a direction, then type a length';
  }

  /// "Will keep: along X, the length".
  String keeps(Aim aim, {bool still = false}) =>
      note.isEmpty && isDrawing ? switch (proposal(aim, still: still)) { final Proposal p => p.keepsWords, _ => '' } : '';

  bool get _canFinish => _run.isNotEmpty || _state.points.isNotEmpty;

  // The aim moved.

  /// The user moved the cursor: what was typed keeps its direction until it has moved far enough to mean another.
  void moved(Aim aim) {
    note = '';
    final b = base ?? planeAt;
    if (hasDigits) {
      final from = _latchedFrom;
      if (from == null || aim.seenFrom(b).distanceTo(from) > Reach.turns) {
        _latched = aim;
        // It follows the cursor from here on.
        _latchedFrom = null;
      }
    }
    if (_other) {
      final next = proposal(aim);
      if (next is! Proposal || next.offPoint == null) _other = false;
    }
  }

  /// The view moved under the cursor: nothing the user did, so nothing typed changes direction.
  void viewChanged(Aim aim) {
    final b = base ?? planeAt, latched = _latched;
    if (hasDigits && latched != null && latched.gap(b) >= Reach.still) _latchedFrom = aim.seenFrom(b);
  }

  // Digits.

  /// 0 to 9, a point, or `<` to take the last one off.
  void key(String k, Aim aim, {bool still = false}) {
    if (_tool == DrawTool.mirror) return;
    note = '';
    if (_tool == DrawTool.pull && field == 1) return _typeCopies(k);
    final had = hasDigits;
    final box = field;
    var d = _digits[box];
    if (k == '<') {
      if (d.isNotEmpty) d = d.substring(0, d.length - 1);
    } else if (k == '.') {
      if (d.contains('.') || d.length >= 7 || _tool == DrawTool.split && box == 0) return;
      d = d.isEmpty ? '0.' : '$d.';
    } else if (k.length == 1 && '0123456789'.contains(k)) {
      if (d.length >= 7) return;
      d = '$d$k';
    } else {
      return;
    }
    _digits[box] = d;
    // Bays, or how wide: not both.
    if (_tool == DrawTool.split && d.isNotEmpty) _digits[1 - box] = '';
    if (_tool != DrawTool.draw && !_tool.aims) return;
    if (!hasDigits) {
      _unlatch();
    } else if (!had && !still) {
      final b = base ?? planeAt;
      _latched = aim;
      _latchedFrom = aim.gap(b) < Reach.still && _from != null ? null : aim.seenFrom(b);
    }
  }

  void _typeCopies(String k) {
    final d = int.tryParse(k);
    if (k == '<') {
      _freshCopies = _copies < 10;
      _copies = _freshCopies ? 1 : _copies ~/ 10;
    } else if (d != null) {
      final n = _freshCopies ? d : _copies * 10 + d;
      if (n > mostCopies) {
        note = '$mostCopies copies at most';
      } else if (n > 0) {
        _copies = n;
        _freshCopies = false;
      }
    }
  }

  void _unlatch() {
    _latched = null;
    _latchedFrom = null;
  }

  void setField(int i) {
    if (i < 0 || i >= fields) return;
    _field = i;
    _freshCopies = true;
  }

  void swapFields() {
    _acrossUp = !_acrossUp;
    _clear();
  }

  void _clear() {
    _other = false;
    _digits.fillRange(0, _digits.length, '');
    _field = 0;
    _unlatch();
  }

  // Switches.

  void toggleSnap() {
    _snap = !_snap;
    _other = false;
    note = _snap ? 'Snap on' : 'Snap off. Lines still follow the axes or the plane';
  }

  void toggleInfer() {
    _infer = !_infer;
    note = _infer ? 'Infer on' : 'Infer off. Only what you type is kept';
  }

  /// G: go to the point, or stay on the plane or the locked axis.
  void toggleOther() {
    _other = !_other;
    note = '';
  }

  /// What G does now, for its button: null when there is no such choice.
  String? otherWords(Aimed? next) {
    if (_tool != DrawTool.draw || next is! Proposal || next.offPoint == null) return null;
    if (_plane != null) return _other ? 'Go to the point' : 'Stay on the plane';
    return _other ? 'Stay on the axis' : 'Go to the point';
  }

  /// For one line. Null: whichever axis is nearest.
  void setLock(int? axis) {
    note = '';
    if (_plane != null && _tool == DrawTool.draw) return;
    _lock = axis;
    _other = false;
  }

  /// Null: along the axes.
  void setPlane(SketchPlane? plane) {
    note = '';
    _plane = plane;
    _firstPlane = plane;
    _lock = null;
    _clear();
    _onPicked = plane?.at != null && _from == null;
  }

  /// Plane: on, starting with the one that faces the user most, and off.
  void togglePlane(Aim aim) => setPlane(_plane == null ? facing(aim) : null);

  /// Tab: the plane that faces the user most, the other two, then the axes again. With digits typed it goes to the other box.
  void tab(Aim aim) {
    if (_tool != DrawTool.draw) {
      if (fields > 1) setField((_field + 1) % fields);
      return;
    }
    if (_plane != null && hasDigits) {
      if (hasTwoFields) _field = 1 - _field;
      return;
    }
    final now = _plane;
    if (now == null || now.at != null) return setPlane(facing(aim));
    final next = SketchPlane.main[(SketchPlane.main.indexOf(now) + 1) % 3], first = _firstPlane;
    setPlane(identical(next, first) ? null : next);
    if (_plane != null) _firstPlane = first;
  }

  static SketchPlane facing(Aim aim) =>
      SketchPlane.main.reduce((a, b) => b.normal.dot(aim.direction).abs() > a.normal.dot(aim.direction).abs() + 1e-9 ? b : a);

  // Doing.

  /// The tap, the trigger, Enter or the big button.
  DrawingEdit? tap(Aim aim, {bool still = false}) {
    note = '';
    final next = proposal(aim, still: still);
    if (_whyNot(next) case final why?) {
      note = why;
      return null;
    }
    switch (_tool) {
      case DrawTool.box:
        // The next number first.
        if (_nextBox case final next?) {
          setField(next);
          return null;
        }
        return _makeBox();
      case DrawTool.split || DrawTool.bend when !isTyped:
        note = _sayTool();
        return null;
      case DrawTool.split:
        return _copy(split(selectedLines.single, parts: _bays), 'Split into $_bays bays', next);
      case DrawTool.bend:
        return _setBend(_number(0), 'Bent');
      case DrawTool.mirror:
        if (next is! MirrorProposal) {
          note = 'Move onto a point to mirror about';
          return null;
        }
        cursorPlace = next.at;
        return _copy(mirror(selectedLines, axisKeys[next.axis], pointId: next.pointId, lineId: next.lineId), 'Mirrored', next);
      case DrawTool.pull:
        if (next is! Proposal) {
          note = moveFirst;
          return null;
        }
        cursorPlace = next.end;
        final k = next.axis!, distance = double.parse((next.end[k] - _pullBase![k]).toStringAsFixed(6));
        return _copy(pull(selectedLines, axisKeys[k], distance, copies: _copies, join: _join), 'Pulled', next);
      case DrawTool.draw:
    }
    if (_from == null) {
      if (next is! Proposal) {
        note = 'Nothing here yet. Move onto a point or a line to start from.';
        return null;
      }
      return _start(next);
    }
    if (next is! Proposal) {
      if (!hasDigits && _canFinish) return finish();
      note = moveFirst;
      return null;
    }
    return _line(next);
  }

  DrawingEdit? _start(Proposal at) {
    final before = _snapshot(), steps = at.steps(newId: _newId), id = at.endId ?? steps.first['id'] as String;
    if (steps.isNotEmpty) _add(steps);
    _beforeRun = (_last, _onPicked);
    _startAt(id);
    if (at.endId == null) _loose = {id};
    selection = {};
    _clear();
    return steps.isEmpty ? null : _edit(steps, before);
  }

  void _startAt(String id) {
    _from = DrawFrom.point(id, _state.placeOf(id)!);
    _firstId = id;
    _run = [];
    _walked = [];
    _loose = {};
    _last = id;
    _onPicked = false;
    cursorPlace = _from!.base;
  }

  DrawingEdit? _line(Proposal to) {
    final before = _snapshot(), steps = to.steps(startId: _from!.startId, newId: _newId);
    final id = to.endId ?? steps.first['id'] as String;
    if (steps.isNotEmpty) _add(steps);
    final drawn = [for (final s in steps) if (s['op'] == 'add_line') s['id'] as String];
    _run = [..._run, ...drawn];
    if (to.overLine != null && to.endId == null) _loose = {..._loose, id};
    _from = DrawFrom.point(id, _state.placeOf(id)!);
    _walked = [];
    _last = id;
    _lock = null;
    _clear();
    cursorPlace = _from!.base;
    // Going back over lines that are there closes nothing.
    if (drawn.isNotEmpty && _run.length > 1 && id == _firstId) {
      steps.addAll(_finishRun());
      note = 'Closed. The lines you just drew are selected.';
    }
    return steps.isEmpty ? null : _edit(steps, before);
  }

  /// Move without drawing. Nothing is sent: the line that follows keeps what was typed on the way.
  void walk(Aim aim, {bool still = false}) {
    note = '';
    if (!isDrawing) return;
    final next = proposal(aim, still: still, walking: true);
    if (next is! Proposal) {
      note = next?.words ?? moveFirst;
      return;
    }
    _walked = [..._walked, (_from!.base, next.end)];
    _from = DrawFrom(_from!.startId, next.end, next.holds, walked: true, caught: next.caught, onPlane: next.onPlane);
    cursorPlace = next.end;
    _lock = null;
    _clear();
  }

  /// Start a new run where the walk has come to.
  DrawingEdit? startHere() {
    if (!isDrawing || !_from!.walked) return null;
    note = '';
    final before = _snapshot(), at = placeHere(_state, _from!, infer: _infer);
    final steps = at.steps(newId: _newId), id = at.endId ?? steps.first['id'] as String;
    if (steps.isNotEmpty) _add(steps);
    // The new point may be measured from the one the walk began at, which then has to stay.
    if (at.endId == null) _loose = {..._loose, id};
    final loose = {..._loose};
    steps.addAll(_finishRun(keep: id));
    _beforeRun = (_last, _onPicked);
    _startAt(id);
    _loose = {for (final p in loose) if (_state.placeOf(p) != null) p};
    selection = {};
    return steps.isEmpty ? null : _edit(steps, before);
  }

  /// Done, Esc, or a tap on the spot. The run stays selected for Pull or Mirror. Gives an edit only to take loose points away.
  DrawingEdit? finish() {
    note = '';
    if (_tool != DrawTool.draw) {
      cancelTool();
      return null;
    }
    if (_from == null) return null;
    final before = _snapshot(), steps = _finishRun();
    return steps.isEmpty ? null : _edit(steps, before);
  }

  /// Ends the run and gives the step that takes away the points nothing came of, all but [keep].
  List<Sketch3DStep> _finishRun({String? keep}) {
    final gone = {for (final p in _loose) if (p != keep && _state.placeOf(p) != null && !_state.usesPoint(p)) p};
    // One that a point which stays is measured from (it comes first in the relation) stays too.
    bool holds(List<String> points) => points.length == 2 && gone.contains(points[0]) && !gone.contains(points[1]) && points[1] != originId;
    for (var again = true; again;) {
      again = false;
      for (final points in [for (final r in _state.relations) r.points, for (final s in _state.sizes) s.points]) {
        if (holds(points)) again = gone.remove(points[0]) || again;
      }
    }
    _last = _from?.startId ?? _last;
    cursorPlace = _from?.base ?? cursorPlace;
    _from = null;
    _walked = [];
    if (_run.isNotEmpty) selection = {..._run};
    _run = [];
    _firstId = null;
    _loose = {};
    _lock = null;
    _clear();
    if (gone.isEmpty) return [];
    final steps = [delete(gone)];
    _add(steps);
    if (gone.contains(_last)) {
      _last = _state.placeOf(_beforeRun.$1) == null ? originId : _beforeRun.$1;
      _onPicked = _beforeRun.$2;
    }
    return steps;
  }

  /// Puts points at [places], as they are typed by hand: free to move. Where there is one already, that one is used. [lines]: which of
  /// them to join, as places in the list; these lines are selected. A run that is open ends. Null when there is nothing new.
  DrawingEdit? addPlaces(List<Vector3> places, {List<(int, int)> lines = const []}) {
    cancelTool();
    final before = _snapshot(), steps = _finishRun();
    final known = [..._state.places], ids = <String>[], added = <Sketch3DStep>[], drawn = <String>[], pairs = <(String, String)>{};
    for (final at in places) {
      var id = known.where((p) => p.value.distanceTo(at) <= samePlace).firstOrNull?.key;
      if (id == null) {
        id = _newId();
        known.add(MapEntry(id, at));
        added.add(addPoint(id, at));
      }
      ids.add(id);
    }
    final newPoints = added.length;
    for (final (from, to) in lines) {
      final a = ids[from], b = ids[to];
      if (a == b || pairs.contains((b, a)) || !pairs.add((a, b)) || _state.lineBetween(a, b) != null) continue;
      final id = _newId();
      drawn.add(id);
      added.add(addLine(id, a, b));
    }
    _add(added);
    steps.addAll(added);
    selection = {...drawn};
    if (added.isNotEmpty) cursorPlace = _state.placeOf(ids.last)!;
    note = added.isEmpty ? 'All of it is there already' : 'Added $newPoints ${newPoints == 1 ? 'point' : 'points'}${lines.isNotEmpty ? ' and ${drawn.length} ${drawn.length == 1 ? 'line' : 'lines'}' : ''}';
    return steps.isEmpty ? null : _edit(steps, before);
  }

  // Pull and Mirror.

  /// Whether [tool] fits what is selected or, for a box frame, whether a run has a start and no line yet.
  bool canStart(DrawTool tool) => switch (tool) {
        DrawTool.draw => true,
        DrawTool.pull || DrawTool.mirror => selectedLines.isNotEmpty,
        DrawTool.box => _from != null && _run.isEmpty && !_from!.walked,
        DrawTool.split => selection.length == 1 && selectedLines.length == 1,
        // A bend whose corner has become straight can still be taken off.
        DrawTool.bend => selection.length == 1 &&
            (bends.cornerLines(_state, selection.single) != null || bends.bendRadius(_state, selection.single) != null),
      };

  /// One of the tools that take numbers. Nothing when it does not fit.
  void startNumbers(DrawTool tool) {
    if (tool.aims || !canStart(tool)) return;
    cancelTool();
    note = '';
    _tool = tool;
    _signs.setAll(0, const [1, 1, -1]);
    _feet = true;
  }

  /// The radius of the bend at the selected point, if it has one.
  double? get bendThere => _tool == DrawTool.bend ? bends.bendRadius(_state, selection.single) : null;

  /// Takes the bend off.
  DrawingEdit? unbend() => bendThere == null ? null : _setBend(null, 'The corner is sharp again');

  DrawingEdit _setBend(double? radius, String done) {
    final before = _snapshot(), steps = [setBend(selection.single, radius)];
    cancelTool();
    _add(steps);
    note = done;
    return _edit(steps, before);
  }

  DrawingEdit _makeBox() {
    final before = _snapshot(), at = _from!.startId, reach = boxReach, preview = previewOf(null);
    final steps = [box(at, width: reach.x, depth: reach.z, height: reach.y, feet: _feet)];
    cancelTool();
    // The start stays: the frame stands on it.
    steps.addAll(_finishRun(keep: at));
    note = 'Box frame made';
    selection = {};
    return _edit(steps, before, picks: _picks, preview: preview);
  }

  /// Box frame: the other way along [axis].
  void flipBox(int axis) {
    note = '';
    _signs[axis] = -_signs[axis];
  }

  void toggleFeet() {
    note = '';
    _feet = !_feet;
  }

  /// Pull [selection], from its point nearest the user. Like [finish] it may give an edit to send.
  DrawingEdit? startPull(Aim aim) {
    if (selectedLines.isEmpty) return null;
    final edit = _endRun();
    _tool = DrawTool.pull;
    note = '';
    _copies = 1;
    _freshCopies = true;
    _join = true;
    _lock = null;
    _clear();
    Vector3? near;
    for (final id in selection) {
      final l = _state.lineById(id);
      if (l == null) continue;
      for (final end in [l.a, l.b]) {
        final p = _state.placeOf(end)!;
        if (near != null && p.dot(aim.direction) >= near.dot(aim.direction) - 1e-9) continue;
        near = p;
        _pullFrom = end;
      }
    }
    if (near == null) {
      _tool = DrawTool.draw;
    } else {
      cursorPlace = near;
    }
    return edit;
  }

  /// Mirror [selection]. Like [finish] it may give an edit to send.
  DrawingEdit? startMirror() {
    if (selectedLines.isEmpty) return null;
    final edit = _endRun();
    _pullFrom = null;
    _tool = DrawTool.mirror;
    note = '';
    _lock = null;
    _clear();
    return edit;
  }

  /// Before Pull and Mirror. What is selected stays: it may be other lines than those of the run.
  DrawingEdit? _endRun() {
    if (_tool != DrawTool.draw) return null;
    final chosen = selectedLines, edit = finish();
    selection = chosen;
    return edit;
  }

  void cancelTool() {
    _tool = DrawTool.draw;
    _pullFrom = null;
    _lock = null;
    _clear();
  }

  static const int mostCopies = 20;

  void setCopies(int n) => _copies = n.clamp(1, mostCopies);

  void toggleJoin() => _join = !_join;

  DrawingEdit _copy(Sketch3DStep step, String done, Aimed? next) {
    final before = _snapshot(), preview = previewOf(next);
    // The plane stays where the user was drawing: it does not follow the copies to the back of the frame.
    cancelTool();
    note = done;
    return _edit([step], before, picks: _picks, preview: preview);
  }

  // The server.

  final List<DrawingEdit> _waiting = [];

  /// Edits sent and not answered yet.
  int get waiting => _waiting.length;

  /// What the server is making just now.
  Iterable<Preview> get making => [for (final e in _waiting) e.preview];

  bool isWaiting(DrawingEdit edit) => _waiting.contains(edit);

  /// The sketch without what is waiting: what the server should have when everything before that is answered.
  Sketch3DState get settled => _waiting.isEmpty ? _state : _waiting.first._before.state;

  /// Whether what is waiting may come back as something else than is shown here: the server clears up after a deletion, and pulls by itself.
  bool get isGuessed => _waiting.any((e) => e.guessed || e.steps.any((s) => s['op'] == 'delete') || withDrawn(e._before.state, e.steps) == null);

  /// Steps that no cursor drew: a deletion, a size, a drag that left the points as in [moved]. They show at once where that needs no solving.
  DrawingEdit change(List<Sketch3DStep> steps, {Map<String, Vector3> moved = const {}}) {
    final before = _snapshot();
    note = '';
    final edit = _edit(steps, before, moved: moved, guessed: steps.any((s) => s['op'] != 'set_line' && s['op'] != 'set_bend'));
    _state = _shown(_state, edit);
    _followPoints();
    return edit;
  }

  /// The sketch and the run as they are, for [putBack] and [putRunBack].
  DrawingSnapshot get snapshot => _snapshot();

  /// Whether a start or a walk happened since [then], with or without an edit.
  bool movedOnSince(DrawingSnapshot then) => _from != null && !identical(_from, then._from);

  /// Redo: the sketch and the run as in [to]. Only when nothing is [waiting]. Put [state] on the server too.
  void putBack(DrawingSnapshot to) => _restore(to);

  /// Undo of a start or a walk, for which nothing was sent: the run as in [to], in the sketch as it is.
  void putRunBack(DrawingSnapshot to) {
    final waiting = [..._waiting], now = _state;
    _restore(to._on(now));
    _waiting.addAll(waiting);
  }

  /// [state] with [edit], as far as that can be told here.
  static Sketch3DState _shown(Sketch3DState state, DrawingEdit edit) => (withDrawn(state, edit.steps) ?? state).moved(edit.moved);

  void _add(List<Sketch3DStep> steps) => _state = withDrawn(_state, steps)!;

  DrawingEdit _edit(List<Sketch3DStep> steps, DrawingSnapshot before, {Map<String, Vector3> moved = const {}, bool guessed = false, int? picks, Preview preview = Preview.nothing}) {
    final edit = DrawingEdit._(steps, before, moved: moved, guessed: guessed, picks: picks, preview: preview);
    _waiting.add(edit);
    return edit;
  }

  /// The server did [edit], and [state] is what it made of the sketch. [made]: the ids of what each step made. The answer to an edit that has
  /// been undone or refused meanwhile changes nothing.
  void accepted(DrawingEdit edit, Sketch3DState state, {Map<int, List<String>> made = const {}}) {
    if (!_waiting.contains(edit)) return;
    _waiting.removeRange(0, _waiting.indexOf(edit) + 1);
    _putUnder(state);
    final op = edit.steps.first['op'];
    // Not when the user has gone on to something else meanwhile.
    if (edit.picks == _picks && _tool == DrawTool.draw) {
      final now = made.values.expand((ids) => ids);
      final lines = {for (final id in now) if (_state.lineById(id) != null) id}, points = {for (final id in now) if (_state.placeOf(id) != null) id};
      // A split makes points only.
      _selection = op == 'split' ? (points.isEmpty ? selection : points) : {...selection, ...lines};
    }
    _follow();
  }

  /// The server refused [edit]: back to before it, and everything after it goes too. Do not send those. What was sent before it stays, as in
  /// [undo].
  void refused(DrawingEdit edit, String why) {
    if (!_waiting.contains(edit)) return;
    undo(edit);
    note = why;
  }

  /// Takes back [edit] and everything after it. Edits sent before it that are not answered yet stay: pass their answers to [accepted] as usual.
  /// When none is left ([waiting] is 0), put [state] back on the server.
  void undo(DrawingEdit edit) {
    final at = _waiting.indexOf(edit), earlier = at < 0 ? const <DrawingEdit>[] : _waiting.sublist(0, at);
    _restore(edit.before);
    _waiting.addAll(earlier);
  }

  /// The sketch changed some other way, such as a size or a drag. What was drawn since and is not answered yet stays.
  void replaced(Sketch3DState state) {
    _putUnder(state);
    _follow();
  }

  /// [state] is what the server has: the edits still waiting go on top of it.
  void _putUnder(Sketch3DState state) {
    var now = state;
    for (final later in _waiting) {
      later._before = later._before._on(now);
      now = _shown(now, later);
    }
    _state = now;
  }

  /// The points may have moved, or gone.
  void _follow() {
    _followPoints();
    if (startsAtOrigin && !_onPicked && _from == null && _tool == DrawTool.draw && _state.points.isEmpty && _waiting.isEmpty) _startAt(originId);
  }

  void _followPoints() {
    _selection = {for (final id in selection) if (_state.has(id)) id};
    _run = [for (final id in _run) if (_state.lineById(id) != null) id];
    if (_state.placeOf(_last) == null) _last = originId;
    _followRun();
    // What the tool works on may be gone.
    if (_tool != DrawTool.draw && (!canStart(_tool) || _tool == DrawTool.pull && _pullBase == null)) cancelTool();
  }

  void _followRun() {
    final f = _from;
    if (f == null) return;
    final at = _state.placeOf(f.startId);
    if (at == null) {
      _from = null;
      _walked = [];
      _loose = {};
      _clear();
    } else if (!f.walked || f.holds.any((h) => h != null && _state.placeOf(h.point) == null)) {
      if (f.walked || at.distanceTo(f.base) > samePlace) cursorPlace = at;
      _walked = [];
      _from = DrawFrom.point(f.startId, at);
    } else {
      _moveWalk(f, at);
    }
  }

  /// A walk goes with the points it is measured from.
  void _moveWalk(DrawFrom f, Vector3 start) {
    final base = f.base.clone();
    for (var k = 0; k < 3; k++) {
      if (f.holds[k] case final h?) base[k] = _state.placeOf(h.point)![k] + h.offset;
    }
    final by = base - f.base;
    if (by.length <= samePlace && start.distanceTo(_walked.first.$1) <= samePlace) return;
    _walked = [
      for (final (i, (a, b)) in _walked.indexed) (i == 0 ? start : a + by, b + by),
    ];
    // What it came to may not have moved the same way.
    _from = DrawFrom(f.startId, base, f.holds, walked: true, onPlane: f.onPlane);
    cursorPlace = base;
  }

  DrawingSnapshot _snapshot() =>
      DrawingSnapshot._(_state, _from, [..._walked], [..._run], _firstId, {..._loose}, {...selection}, _last, _onPicked, _beforeRun, _picks);

  /// The sketch and the run as they were.
  void _restore(DrawingSnapshot to) {
    _waiting.clear();
    _tool = DrawTool.draw;
    _pullFrom = null;
    _state = to.state;
    _from = to._from;
    _walked = [...to._walked];
    _run = [...to._run];
    _firstId = to._firstId;
    _loose = {...to._loose};
    _selection = {...to.selection};
    _picks = to._picks;
    _last = to._last;
    _onPicked = to._onPicked;
    _beforeRun = to._beforeRun;
    _lock = null;
    note = '';
    _clear();
    cursorPlace = planeAt;
    // The sketch in it may be newer than the run.
    _followPoints();
  }
}
