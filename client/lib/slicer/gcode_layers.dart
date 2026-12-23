/// Reads a finished print file for the layer preview: where each layer's lines run, and what kind each is.
///
/// Only for drawing. It is not a check of the file, and must not be taken for one. No Flutter here, so that it runs in its own isolate.
///
/// A file may have millions of moves and the app runs on phones, so what is kept is bounded ([kMostPoints]): a file with more has its
/// finest detail left out, and says so ([GcodeLayers.thinned]).
library;

import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

/// What a line is, in the legend's words and order. [travel] is a move that lays nothing down.
enum LineKind {
  outerWall('Outer walls'),
  innerWall('Inner walls'),
  overhang('Overhangs and bridges'),
  infill('Infill'),
  solid('Top, bottom and solid'),
  support('Supports'),
  skirt('Skirt and brim'),
  other('Other'),
  travel('Travel moves');

  const LineKind(this.label);

  final String label;
}

/// The names OrcaSlicer writes after `;TYPE:` or `; FEATURE:`. Any other name is [LineKind.other].
const Map<String, LineKind> _kinds = {
  'Outer wall': LineKind.outerWall,
  'Inner wall': LineKind.innerWall,
  'Overhang wall': LineKind.overhang,
  'Bridge': LineKind.overhang,
  'Internal Bridge': LineKind.overhang,
  'Sparse infill': LineKind.infill,
  'Internal solid infill': LineKind.solid,
  'Top surface': LineKind.solid,
  'Bottom surface': LineKind.solid,
  'Gap infill': LineKind.solid,
  'Ironing': LineKind.solid,
  'Support': LineKind.support,
  'Support interface': LineKind.support,
  'Support transition': LineKind.support,
  'Skirt': LineKind.skirt,
  'Brim': LineKind.skirt,
  'Prime tower': LineKind.skirt,
};

/// How many points of lines are kept: 4 bytes each.
const int kMostPoints = 5000000;

/// A file that gives more layers than this has the rest added to its last: no printer has room for them.
const int kMostLayers = 30000;

/// Points are kept in whole steps of this: 0.05 mm reaches 1.6 m each way, further than any printer.
const double kPointStepMm = 0.05;

/// The lines of one print file, layer by layer. A line is a run of points joined up, all of one kind.
///
/// Layer `i` has the runs from `firstRun[i]` to `firstRun[i + 1]`; run `r` is of `LineKind.values[runKind[r]]` and has the points from
/// `runStart[r]` to `runStart[r + 1]`; point `p` is at `points[2p]`, `points[2p + 1]`, in steps of [kPointStepMm], in the printer's own
/// coordinates.
class GcodeLayers {
  const GcodeLayers({
    required this.z,
    required this.firstRun,
    required this.runKind,
    required this.runStart,
    required this.points,
    this.unreadable = 0,
    this.thinned = false,
  });

  /// How high each layer is printed, in mm.
  final Float32List z;
  final Int32List firstRun;
  final Uint8List runKind;
  final Int32List runStart;
  final Int16List points;

  /// Lines of the file that could not be read, and were skipped.
  final int unreadable;

  /// Detail was left out to keep within the limit.
  final bool thinned;

  int get layers => z.length;
  int get runs => runKind.length;

  /// The kinds the file has any of.
  Set<LineKind> get kinds => {for (final k in runKind) LineKind.values[k]};
}

/// Reads the file at [path] in an isolate of its own.
Future<GcodeLayers> readGcodeFile(String path, {int mostPoints = kMostPoints}) => Isolate.run(() => readGcodeSync(path, mostPoints: mostPoints));

/// The same, here and now: for [readGcodeFile] and for tests.
GcodeLayers readGcodeSync(String path, {int mostPoints = kMostPoints}) {
  final file = File(path).openSync();
  try {
    final reader = GcodeReader(mostPoints: mostPoints);
    final buffer = Uint8List(1 << 16);
    while (true) {
      final n = file.readIntoSync(buffer);
      if (n <= 0) break;
      reader.add(buffer, n);
    }
    return reader.finish();
  } finally {
    file.closeSync();
  }
}

/// Takes the file in pieces, in order: no more than one line of it is held at a time.
class GcodeReader {
  GcodeReader({this.mostPoints = kMostPoints});

  final int mostPoints;

  // A line that runs over from one piece into the next. Longer ones than this are the slicer's settings written out as comments.
  final Uint8List _line = Uint8List(4096);
  int _held = 0;
  bool _tooLong = false;

  // Where the printer is.
  double _x = 0, _y = 0, _z = 0, _e = 0;
  bool _xKnown = false, _yKnown = false;
  // The extruder counts by itself after G91 or M83, whichever of the two still holds, as on Klipper: a lift with G91 and G90 then does
  // not undo M83. (Marlin's G90 would, and a file for Marlin says M83 again after it.)
  bool _xyzAbsolute = true, _eAbsolute = true;
  double _scale = 1;
  LineKind _kind = LineKind.other;

  // What is kept. [_open]: the last run can be added to.
  Int16List _points = Int16List(1 << 12);
  int _count = 0;
  Uint8List _runKind = Uint8List(1 << 8);
  Int32List _runStart = Int32List(1 << 8);
  int _runs = 0;
  bool _open = false;
  final List<int> _firstRun = [0];
  final List<double> _layerZ = [double.nan];
  bool _marked = false;
  bool _layerPrints = false;
  int _unreadable = 0;

  // Thinning. 0: everything is kept.
  int _level = 0;
  int _spacing = 0; // the least distance between kept points, in steps
  int _seen = 0, _seenOuter = 0; // runs since thinning began to leave some out
  bool _skipping = false;
  LineKind? _skippedKind;

  /// The next [length] bytes of the file.
  void add(Uint8List bytes, [int? length]) {
    final end = length ?? bytes.length;
    var from = 0;
    while (from < end) {
      var to = from;
      while (to < end && bytes[to] != 0x0A) {
        to++;
      }
      if (_held == 0 && !_tooLong && to < end) {
        _read(bytes, from, to);
      } else {
        final n = to - from;
        if (_tooLong || _held + n > _line.length) {
          // The start of it says what it was.
          if (!_tooLong) {
            final fits = _line.length - _held;
            _line.setRange(_held, _line.length, bytes, from);
            _held += fits;
            _tooLong = true;
          }
        } else {
          _line.setRange(_held, _held + n, bytes, from);
          _held += n;
        }
        if (to < end) _endHeld();
      }
      from = to + 1;
    }
  }

  void _endHeld() {
    if (_tooLong) {
      if (_line[0] != 0x3B) _unreadable++; // not a comment
    } else {
      _read(_line, 0, _held);
    }
    _held = 0;
    _tooLong = false;
  }

  GcodeLayers finish() {
    if (_held > 0 || _tooLong) _endHeld();
    _close();
    // A file that prints nothing has no layers.
    final empty = _runs == 0 && !_marked;
    final z = Float32List(empty ? 0 : _layerZ.length);
    for (var i = 0; i < z.length; i++) {
      z[i] = _layerZ[i].isNaN ? (i == 0 ? 0 : z[i - 1]) : _layerZ[i];
    }
    final firstRun = Int32List(z.length + 1);
    for (var i = 0; i < z.length; i++) {
      firstRun[i] = _firstRun[i];
    }
    firstRun[z.length] = _runs;
    final runStart = Int32List(_runs + 1)..setRange(0, _runs, _runStart);
    runStart[_runs] = _count;
    return GcodeLayers(
      z: z,
      firstRun: firstRun,
      runKind: _runKind.sublist(0, _runs),
      runStart: runStart,
      points: _points.sublist(0, _count * 2),
      unreadable: _unreadable,
      thinned: _level > 0,
    );
  }

  // ---------------------------------------------------------------------------------------------- one line

  void _read(Uint8List b, int from, int to) {
    while (from < to && (b[from] == 0x20 || b[from] == 0x09)) {
      from++;
    }
    while (to > from && (b[to - 1] == 0x0D || b[to - 1] == 0x20 || b[to - 1] == 0x09)) {
      to--;
    }
    if (from >= to) return;
    var first = b[from];
    if (first == 0x3B) return _comment(b, from + 1, to);
    first |= 0x20; // lower case
    // A line number, as some programs write before each command.
    if (first == 0x6E && from + 1 < to && _isDigit(b[from + 1])) {
      from++;
      while (from < to && _isDigit(b[from])) {
        from++;
      }
      return _read(b, from, to);
    }
    if (first < 0x61 || first > 0x7A) {
      _unreadable++;
      return;
    }
    if (first != 0x67 && first != 0x6D) return; // only G and M move anything: a printer's own macro is not looked into
    var at = from + 1, number = 0;
    while (at < to && _isDigit(b[at]) && number < 100000) {
      number = number * 10 + b[at++] - 0x30;
    }
    if (at == from + 1) return; // a name such as GET_POSITION
    // G29.1 and the like are other commands, and so is a name such as M600X.
    if (at < to && b[at] != 0x20 && b[at] != 0x09 && b[at] != 0x3B && !_isLetter(b[at])) return;
    if (first == 0x67) {
      switch (number) {
        case 0 || 1:
          _move(b, at, to, 0);
        case 2 || 3:
          _move(b, at, to, number);
        case 20:
          _scale = 25.4;
        case 21:
          _scale = 1;
        case 28:
          _home(b, at, to);
        case 90:
          _xyzAbsolute = true;
        case 91:
          _xyzAbsolute = false;
        case 92:
          _set(b, at, to);
      }
    } else if (number == 82) {
      _eAbsolute = true;
    } else if (number == 83) {
      _eAbsolute = false;
    }
  }

  static bool _isDigit(int c) => c >= 0x30 && c <= 0x39;
  static bool _isLetter(int c) => (c | 0x20) >= 0x61 && (c | 0x20) <= 0x7A;

  // The words of the last command, by letter. Null: not there.
  double? _wx, _wy, _wz, _we, _wi, _wj, _wr;

  /// False when the words cannot be made out.
  bool _words(Uint8List b, int at, int to) {
    _wx = _wy = _wz = _we = _wi = _wj = _wr = null;
    while (at < to) {
      final c = b[at];
      if (c == 0x20 || c == 0x09) {
        at++;
        continue;
      }
      if (c == 0x3B || c == 0x2A) break; // a comment, or a checksum
      if (!_isLetter(c)) return false;
      final letter = c | 0x20;
      at++;
      var sign = 1.0;
      if (at < to && (b[at] == 0x2D || b[at] == 0x2B)) sign = b[at++] == 0x2D ? -1 : 1;
      var value = 0.0, digits = 0, place = 1.0;
      var point = false;
      while (at < to) {
        final d = b[at];
        if (_isDigit(d)) {
          value = value * 10 + (d - 0x30);
          if (point) place *= 10;
          digits++;
        } else if (d == 0x2E && !point) {
          point = true;
        } else {
          break;
        }
        at++;
      }
      if (digits == 0 || digits > 30 || (at < to && (b[at] == 0x2E || b[at] == 0x2D))) return false;
      final number = sign * value / place;
      switch (letter) {
        case 0x78:
          _wx = number;
        case 0x79:
          _wy = number;
        case 0x7A:
          _wz = number;
        case 0x65:
          _we = number;
        case 0x69:
          _wi = number;
        case 0x6A:
          _wj = number;
        case 0x72:
          _wr = number;
      }
    }
    return true;
  }

  void _home(Uint8List b, int at, int to) {
    var x = false, y = false, z = false;
    for (; at < to && b[at] != 0x3B; at++) {
      final c = b[at] | 0x20;
      x |= c == 0x78;
      y |= c == 0x79;
      z |= c == 0x7A;
    }
    final all = !x && !y && !z;
    // Home is wherever the printer keeps it, until the file says where to go next.
    if (x || all) _xKnown = false;
    if (y || all) _yKnown = false;
    if (z || all) _z = 0;
    _close();
  }

  void _set(Uint8List b, int at, int to) {
    if (!_words(b, at, to)) {
      _unreadable++;
      return;
    }
    if (_wx == null && _wy == null && _wz == null && _we == null) {
      _e = 0;
      return;
    }
    if (_we case final e?) _e = e * _scale;
    if (_wx case final x?) _x = x * _scale;
    if (_wy case final y?) _y = y * _scale;
    if (_wz case final z?) _z = z * _scale;
  }

  void _move(Uint8List b, int at, int to, int arc) {
    if (!_words(b, at, to)) {
      _unreadable++;
      return;
    }
    final x0 = _x, y0 = _y, from = _xKnown && _yKnown;
    var x = x0, y = y0;
    if (_wx case final w?) {
      x = _xyzAbsolute ? w * _scale : x0 + w * _scale;
      _xKnown |= _xyzAbsolute;
    }
    if (_wy case final w?) {
      y = _xyzAbsolute ? w * _scale : y0 + w * _scale;
      _yKnown |= _xyzAbsolute;
    }
    if (_wz case final w?) _z = _xyzAbsolute ? w * _scale : _z + w * _scale;
    var pushed = 0.0;
    if (_we case final w?) {
      pushed = _eAbsolute && _xyzAbsolute ? w * _scale - _e : w * _scale;
      _e += pushed;
    }
    _x = x;
    _y = y;
    final circle = arc != 0 && (_wi != null || _wj != null || _wr != null);
    if ((x == x0 && y == y0 && !circle) || !from) return;
    final prints = pushed > 0;
    final kind = prints ? _kind : LineKind.travel;
    if (prints) _atHeight();
    if (circle) {
      _arc(x0, y0, x, y, arc == 2, kind);
    } else {
      _lineTo(x0, y0, x, y, kind);
    }
  }

  void _arc(double x0, double y0, double x1, double y1, bool clockwise, LineKind kind) {
    double cx, cy;
    if (_wi != null || _wj != null) {
      cx = x0 + (_wi ?? 0) * _scale;
      cy = y0 + (_wj ?? 0) * _scale;
    } else {
      final r = _wr! * _scale, dx = x1 - x0, dy = y1 - y0;
      final chord = math.sqrt(dx * dx + dy * dy);
      if (chord == 0) return _lineTo(x0, y0, x1, y1, kind);
      final h = math.sqrt(math.max(r * r - chord * chord / 4, 0)) * (clockwise == (r > 0) ? -1 : 1);
      cx = (x0 + x1) / 2 - h * dy / chord;
      cy = (y0 + y1) / 2 + h * dx / chord;
    }
    final radius = math.sqrt((x0 - cx) * (x0 - cx) + (y0 - cy) * (y0 - cy));
    if (!(radius > 1e-3 && radius < 1e5)) return _lineTo(x0, y0, x1, y1, kind);
    final a0 = math.atan2(y0 - cy, x0 - cx), a1 = math.atan2(y1 - cy, x1 - cx);
    var sweep = (clockwise ? a0 - a1 : a1 - a0) % (2 * math.pi);
    // The same place again: all the way round.
    if (sweep < 1e-6 || ((x1 - x0).abs() < 1e-6 && (y1 - y0).abs() < 1e-6)) sweep = 2 * math.pi;
    // Near enough that it is off the true curve by 0.03 mm at most.
    final each = 2 * math.acos(math.max(1 - 0.03 / radius, 0));
    final n = (sweep / math.max(each, 0.02)).ceil().clamp(1, 360);
    var px = x0, py = y0;
    for (var i = 1; i <= n; i++) {
      final a = a0 + (clockwise ? -sweep : sweep) * i / n;
      final qx = i == n ? x1 : cx + radius * math.cos(a), qy = i == n ? y1 : cy + radius * math.sin(a);
      _lineTo(px, py, qx, qy, kind);
      px = qx;
      py = qy;
    }
  }

  // ---------------------------------------------------------------------------------------------- layers and kinds

  void _comment(Uint8List b, int from, int to) {
    while (from < to && b[from] == 0x20) {
      from++;
    }
    bool starts(String word) {
      if (to - from < word.length) return false;
      for (var i = 0; i < word.length; i++) {
        if (b[from + i] != word.codeUnitAt(i)) return false;
      }
      return true;
    }

    String rest(String word) => String.fromCharCodes(b, from + word.length, math.min(to, from + word.length + 40)).trim();

    if (starts('TYPE:')) {
      _becomes(rest('TYPE:'));
    } else if (starts('FEATURE:')) {
      _becomes(rest('FEATURE:')); // a Bambu printer's words
    } else if (starts('LAYER_CHANGE') || starts('CHANGE_LAYER')) {
      _newMarkedLayer();
    } else if (starts('Z:') || starts('Z_HEIGHT:')) {
      final z = double.tryParse(rest(starts('Z:') ? 'Z:' : 'Z_HEIGHT:'));
      if (_marked && z != null && z.isFinite) _layerZ.last = z;
    } else if (starts('DIDSA_END')) {
      // The end code is nobody's wall.
      _kind = LineKind.other;
    }
  }

  void _becomes(String name) => _kind = _kinds[name] ?? LineKind.other;

  /// The slicer says a layer begins.
  void _newMarkedLayer() {
    if (!_marked) {
      // What came before is the printer's start code: it goes with the first layer, whatever height it was at.
      _marked = true;
      _firstRun.length = 1;
      _layerZ
        ..length = 1
        ..[0] = double.nan;
      _close();
      return;
    }
    _newLayer(double.nan);
  }

  /// A file that marks no layers has one for each height it prints at. A rise too small to be a layer, as in a spiral, is none.
  void _atHeight() {
    if (_marked) {
      if (_layerZ.last.isNaN) _layerZ.last = _z;
      return;
    }
    if (!_layerPrints) {
      _layerPrints = true;
      _layerZ.last = _z;
    } else if ((_z - _layerZ.last).abs() >= 0.04) {
      _newLayer(_z);
    }
  }

  void _newLayer(double z) {
    // Not even a line that was left out goes on into the next layer.
    _close();
    if (_layerZ.length >= kMostLayers) return;
    _firstRun.add(_runs);
    _layerZ.add(z);
  }

  // ---------------------------------------------------------------------------------------------- keeping

  static int _steps(double mm) => mm.isFinite ? (mm / kPointStepMm).round().clamp(-32768, 32767) : 0;

  void _close() {
    _open = false;
    _skipping = false;
  }

  void _lineTo(double x0, double y0, double x1, double y1, LineKind kind) {
    final ax = _steps(x0), ay = _steps(y0), bx = _steps(x1), by = _steps(y1);
    final continues = (_open || (_skipping && _skippedKind == kind)) && _lastX == ax && _lastY == ay;
    _lastX = bx;
    _lastY = by;
    if (continues && _skipping) return;
    if (continues && _runKind[_runs - 1] == kind.index) {
      // Too near the point before the last: the last one moves along instead of a new one being added.
      if (_spacing > 0 && _count - _runStart[_runs - 1] >= 2 && _near(_count - 2, bx, by)) {
        _points[2 * _count - 2] = bx;
        _points[2 * _count - 1] = by;
      } else {
        _point(bx, by);
      }
      return;
    }
    _open = false;
    _skipping = false;
    if (_leftOut(kind)) {
      _skipping = true;
      _skippedKind = kind;
      return;
    }
    if (_runs == _runKind.length) {
      _runKind = Uint8List(_runs * 2)..setRange(0, _runs, _runKind);
      _runStart = Int32List(_runs * 2)..setRange(0, _runs, _runStart);
    }
    _runKind[_runs] = kind.index;
    _runStart[_runs] = _count;
    _runs++;
    _open = true;
    _point(ax, ay);
    _point(bx, by);
  }

  int _lastX = 0, _lastY = 0;

  bool _near(int point, int x, int y) {
    final dx = x - _points[2 * point], dy = y - _points[2 * point + 1];
    return dx * dx + dy * dy < _spacing * _spacing;
  }

  void _point(int x, int y) {
    if (2 * _count == _points.length) {
      final room = math.max(2 * _count + 2, math.min(_points.length * 2, 2 * mostPoints + 8));
      _points = Int16List(room)..setRange(0, 2 * _count, _points);
    }
    _points[2 * _count] = x;
    _points[2 * _count + 1] = y;
    _count++;
    if (_count > mostPoints) _thin();
  }

  /// The points are spaced out as far as 1.6 mm before any line is left out. Then only one in so many is kept; outer walls, which give
  /// the shape, last of all.
  static int _firstLeftOut(bool outer) => outer ? 11 : 7;

  bool _leftOut(LineKind kind) {
    final outer = kind == LineKind.outerWall;
    final past = _level - _firstLeftOut(outer);
    if (past < 0) return false;
    final one = 1 << math.min(past + 1, 20);
    return (outer ? _seenOuter++ : _seen++) % one != 0;
  }

  /// Makes room, until a quarter of the limit is free again: points further apart (0.05 mm, then twice that and so on), then fewer lines.
  /// Each level keeps half as many lines as the one before, of those still there.
  void _thin() {
    while (_count > mostPoints * 3 ~/ 4 && _level < 30) {
      _level++;
      // 1.6 mm at most, unless even the fewer lines below are not enough.
      _spacing = _level <= 14 ? math.min(1 << (_level - 1), 32) : 1 << math.min(_level - 9, 14);
      var count = 0, runs = 0, seen = 0, seenOuter = 0, layer = 0;
      for (var r = 0; r < _runs; r++) {
        while (layer < _firstRun.length && _firstRun[layer] == r) {
          _firstRun[layer++] = runs;
        }
        final start = _runStart[r], end = r + 1 < _runs ? _runStart[r + 1] : _count;
        final open = _open && r == _runs - 1;
        final outer = _runKind[r] == LineKind.outerWall.index;
        if (!open && _level >= _firstLeftOut(outer) && (outer ? seenOuter++ : seen++).isOdd) continue;
        // The first and last points stay where they are.
        final first = count;
        _points[2 * count] = _points[2 * start];
        _points[2 * count + 1] = _points[2 * start + 1];
        count++;
        for (var p = start + 1; p < end; p++) {
          final x = _points[2 * p], y = _points[2 * p + 1];
          if (count - first >= 2 && _near(count - 2, x, y)) count--;
          _points[2 * count] = x;
          _points[2 * count + 1] = y;
          count++;
        }
        // A speck.
        if (!open && count - first == 2 && _near(first, _points[2 * first + 2], _points[2 * first + 3])) {
          count = first;
          continue;
        }
        _runStart[runs] = first;
        _runKind[runs] = _runKind[r];
        runs++;
      }
      while (layer < _firstRun.length) {
        _firstRun[layer++] = runs;
      }
      _count = count;
      _runs = runs;
    }
  }
}
