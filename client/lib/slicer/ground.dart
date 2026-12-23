/// The ground a part covers, seen from above, with its hollows and bites: whether two parts overlap, and which squares of a grid one touches.
///
/// It is kept as flat pieces, triangles or rectangles, that together cover it and may lie over each other. A part of up to [_mostPieces]
/// triangles keeps its own; a more detailed one is laid on a fine grid instead, which makes it up to one square larger all round and never
/// smaller. So a part of ours never covers less than it does on the server, which refuses parts that overlap by 0.1 mm.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'slicer_api.dart' show PlatePoint;

/// Corners of a flat piece: x and y, four times. A triangle has its last one twice.
const int _stride = 8;
const int _mostPieces = 20000;

/// Pieces thinner than this are walls seen from above.
const double _thinMm = 1e-4;

/// Parts that share less than this only touch. The server lets 0.05 mm pass, and no part is ever set down as exactly as it is worked out.
const double kTouchMm = 0.02;

/// The finest grid a detailed part is laid on, and at most how many squares that has each way.
const double _finestMm = 0.1;
const int _mostAcross = 2000;

/// Turns, then moves, a point: from a part's own ground to somewhere else.
class GroundMove {
  const GroundMove(this.c, this.s, this.x, this.y);

  final double c;
  final double s;
  final double x;
  final double y;

  double atX(double px, double py) => x + c * px - s * py;
  double atY(double px, double py) => y + s * px + c * py;

  /// Where a point goes that this and then the way back of [to] takes along.
  GroundMove seenFrom(GroundMove to) {
    final dx = x - to.x, dy = y - to.y;
    return GroundMove(to.c * c + to.s * s, to.c * s - to.s * c, to.c * dx + to.s * dy, to.c * dy - to.s * dx);
  }

  GroundMove shifted(double dx, double dy) => GroundMove(c, s, x + dx, y + dy);
}

class Ground {
  Ground._(this._pieces, {this.square = 0});

  /// One convex piece: for a part whose triangles nobody has.
  factory Ground.ofConvex(List<PlatePoint> outline) {
    final out = _Pieces();
    for (var i = 1; i + 1 < outline.length; i++) {
      out.triangle(outline[0].x, outline[0].y, outline[i].x, outline[i].y, outline[i + 1].x, outline[i + 1].y);
    }
    return Ground._(out.take());
  }

  /// Of a mesh gone through as often as asked, whose points [flat] lays on the ground, inside the box given.
  factory Ground.ofMesh(Iterable<Float32List> mesh, void Function(Float32List p, int i, Float64List out, int at) flat, {required double width, required double depth}) {
    final out = _Pieces();
    final t = Float64List(6);
    for (final p in mesh) {
      for (var i = 0; i + 8 < p.length; i += 9) {
        flat(p, i, t, 0);
        flat(p, i + 3, t, 2);
        flat(p, i + 6, t, 4);
        out.triangle(t[0], t[1], t[2], t[3], t[4], t[5]);
      }
      if (out.count > _mostPieces) return Ground._onGrid(mesh, flat, width, depth);
    }
    return Ground._(out.take());
  }

  factory Ground._onGrid(Iterable<Float32List> mesh, void Function(Float32List p, int i, Float64List out, int at) flat, double width, double depth) {
    final cell = math.max(_finestMm, math.max(width, depth) / _mostAcross);
    final squares = Squares(cell: cell, x: -width / 2 - cell, y: -depth / 2 - cell, columns: (width / cell).ceil() + 2, rows: (depth / cell).ceil() + 2);
    final t = Float64List(_stride);
    for (final p in mesh) {
      for (var i = 0; i + 8 < p.length; i += 9) {
        flat(p, i, t, 0);
        flat(p, i + 3, t, 2);
        flat(p, i + 6, t, 4);
        t[6] = t[4];
        t[7] = t[5];
        squares._touch(t, 0);
      }
    }
    return Ground._(squares._rectangles(), square: cell);
  }

  final Float64List _pieces;

  /// The side of the squares it was laid on, which is how much too large it can be. 0: it is as the triangles are.
  final double square;

  /// Laid on squares when the part was a good deal smaller: a part [size] mm across deserves finer ones.
  bool isCoarse(double size) => square > 2 * math.max(_finestMm, size / _mostAcross);

  int get _count => _pieces.length ~/ _stride;

  /// The same shape at another size, or in a mirror held up along the y axis.
  Ground resized(double by, {bool mirrored = false}) {
    final out = Float64List(_pieces.length);
    for (var i = 0; i < out.length; i += 2) {
      out[i] = _pieces[i] * (mirrored ? -by : by);
      out[i + 1] = _pieces[i + 1] * by;
    }
    return Ground._(out, square: square * by);
  }

  /// Which pieces are near each square of a coarse grid. Made when first needed.
  late final _Finder _finder = _Finder(_pieces);

  /// Whether this at [here] and [other] at [there] share more than [kTouchMm] of ground, whichever way they are pushed.
  bool overlaps(GroundMove here, Ground other, GroundMove there) {
    // The one with more pieces is looked through with its finder.
    if (other._count > _count) return other.overlaps(there, this, here);
    if (_count == 0 || other._count == 0) return false;
    final (hit, deep) = _meets(other, there.seenFrom(here), stopAtTouch: false);
    if (deep || !hit) return deep;
    // Something meets, but no two pieces by much: the edges touch, or the pieces are small. Touching edges come apart with a small push.
    for (var i = 0; i < 8; i++) {
      final angle = i * math.pi / 4;
      final pushed = there.shifted(kTouchMm * math.cos(angle), kTouchMm * math.sin(angle)).seenFrom(here);
      if (!_meets(other, pushed, stopAtTouch: true).$1) return false;
    }
    return true;
  }

  /// Whether any two pieces meet, and whether two do so by more than [kTouchMm].
  (bool, bool) _meets(Ground other, GroundMove move, {required bool stopAtTouch}) {
    final finder = _finder, from = other._pieces, q = Float64List(_stride);
    var hit = false;
    for (var i = 0; i < from.length; i += _stride) {
      var x0 = double.infinity, y0 = double.infinity, x1 = double.negativeInfinity, y1 = double.negativeInfinity;
      for (var k = 0; k < _stride; k += 2) {
        final px = from[i + k], py = from[i + k + 1];
        final x = q[k] = move.atX(px, py), y = q[k + 1] = move.atY(px, py);
        if (x < x0) x0 = x;
        if (x > x1) x1 = x;
        if (y < y0) y0 = y;
        if (y > y1) y1 = y;
      }
      if (x1 <= finder.x0 || x0 >= finder.x1 || y1 <= finder.y0 || y0 >= finder.y1) continue;
      final depth = finder.deepest(_pieces, q, x0, y0, x1, y1, enough: stopAtTouch ? _thinMm : kTouchMm);
      if (depth > kTouchMm) return (true, true);
      if (depth > _thinMm) {
        if (stopAtTouch) return (true, false);
        hit = true;
      }
    }
    return (hit, false);
  }

  /// Marks every square this touches at [move].
  void mark(Squares squares, GroundMove move) {
    final q = Float64List(_stride);
    for (var i = 0; i < _pieces.length; i += _stride) {
      for (var k = 0; k < _stride; k += 2) {
        q[k] = move.atX(_pieces[i + k], _pieces[i + k + 1]);
        q[k + 1] = move.atY(_pieces[i + k], _pieces[i + k + 1]);
      }
      squares._touch(q, 0);
    }
  }
}

class _Pieces {
  Float64List _all = Float64List(64 * _stride);
  int count = 0;

  Float64List take() => Float64List.fromList(Float64List.sublistView(_all, 0, count * _stride));

  void triangle(double ax, double ay, double bx, double by, double cx, double cy) {
    final twice = ((bx - ax) * (cy - ay) - (by - ay) * (cx - ax)).abs();
    double long(double x, double y) => x * x + y * y;
    final longest = math.sqrt(math.max(long(bx - ax, by - ay), math.max(long(cx - bx, cy - by), long(ax - cx, ay - cy))));
    if (twice <= _thinMm * longest) return;
    add(ax, ay, bx, by, cx, cy, cx, cy);
  }

  void add(double ax, double ay, double bx, double by, double cx, double cy, double dx, double dy) {
    final at = count * _stride;
    if (at == _all.length) _all = Float64List(_all.length * 2)..setAll(0, _all);
    _all[at] = ax;
    _all[at + 1] = ay;
    _all[at + 2] = bx;
    _all[at + 3] = by;
    _all[at + 4] = cx;
    _all[at + 5] = cy;
    _all[at + 6] = dx;
    _all[at + 7] = dy;
    count++;
  }
}

/// Pieces sorted into the squares of a coarse grid.
class _Finder {
  _Finder(Float64List pieces) {
    for (var i = 0; i < pieces.length; i += 2) {
      x0 = math.min(x0, pieces[i]);
      x1 = math.max(x1, pieces[i]);
      y0 = math.min(y0, pieces[i + 1]);
      y1 = math.max(y1, pieces[i + 1]);
    }
    final count = pieces.length ~/ _stride;
    _across = math.sqrt(count).ceil().clamp(1, 128);
    _w = math.max((x1 - x0) / _across, 1e-9);
    _h = math.max((y1 - y0) / _across, 1e-9);
    _seen = Int32List(count);
    void each(void Function(int square, int piece) use) {
      for (var n = 0; n < count; n++) {
        final i = n * _stride;
        final ax = math.min(math.min(pieces[i], pieces[i + 2]), math.min(pieces[i + 4], pieces[i + 6]));
        final bx = math.max(math.max(pieces[i], pieces[i + 2]), math.max(pieces[i + 4], pieces[i + 6]));
        final ay = math.min(math.min(pieces[i + 1], pieces[i + 3]), math.min(pieces[i + 5], pieces[i + 7]));
        final by = math.max(math.max(pieces[i + 1], pieces[i + 3]), math.max(pieces[i + 5], pieces[i + 7]));
        for (var r = _row(ay); r <= _row(by); r++) {
          for (var c = _column(ax); c <= _column(bx); c++) {
            use(r * _across + c, n);
          }
        }
      }
    }

    _starts = Int32List(_across * _across + 1);
    each((square, _) => _starts[square + 1]++);
    for (var i = 1; i < _starts.length; i++) {
      _starts[i] += _starts[i - 1];
    }
    _items = Int32List(_starts.last);
    final next = Int32List.fromList(_starts);
    each((square, piece) => _items[next[square]++] = piece);
  }

  double x0 = double.infinity, y0 = double.infinity, x1 = double.negativeInfinity, y1 = double.negativeInfinity;
  late final int _across;
  late final double _w, _h;
  late final Int32List _starts, _items, _seen;
  int _look = 0;

  int _column(double x) => ((x - x0) / _w).floor().clamp(0, _across - 1);
  int _row(double y) => ((y - y0) / _h).floor().clamp(0, _across - 1);

  /// How far the piece [q], inside the box given, reaches into the one of [pieces] it reaches into most. Stops at more than [enough].
  double deepest(Float64List pieces, Float64List q, double ax, double ay, double bx, double by, {required double enough}) {
    _look++;
    var most = 0.0;
    for (var r = _row(ay), last = _row(by); r <= last; r++) {
      for (var c = _column(ax), end = _column(bx); c <= end; c++) {
        final square = r * _across + c;
        for (var k = _starts[square]; k < _starts[square + 1]; k++) {
          final piece = _items[k];
          if (_seen[piece] == _look) continue;
          _seen[piece] = _look;
          final depth = _depth(pieces, piece * _stride, q);
          if (depth > most) most = depth;
          if (most > enough) return most;
        }
      }
    }
    return most;
  }
}

/// The shortest push that parts two convex pieces, 0 when they do not meet.
double _depth(Float64List p, int at, Float64List q) {
  final one = _least(p, at, p, at, q, 0);
  return one <= 0 ? 0 : math.max(0, math.min(one, _least(q, 0, p, at, q, 0)));
}

/// The same, along the directions square to the sides of [sides] only.
double _least(Float64List sides, int s, Float64List p, int at, Float64List q, int from) {
  var least = double.infinity;
  for (var k = 0; k < _stride; k += 2) {
    final n = (k + 2) % _stride;
    final ex = sides[s + n] - sides[s + k], ey = sides[s + n + 1] - sides[s + k + 1];
    final length = math.sqrt(ex * ex + ey * ey);
    if (length < 1e-9) continue;
    final nx = -ey / length, ny = ex / length;
    var p0 = double.infinity, p1 = double.negativeInfinity, q0 = double.infinity, q1 = double.negativeInfinity;
    for (var i = 0; i < _stride; i += 2) {
      final a = p[at + i] * nx + p[at + i + 1] * ny, b = q[from + i] * nx + q[from + i + 1] * ny;
      if (a < p0) p0 = a;
      if (a > p1) p1 = a;
      if (b < q0) q0 = b;
      if (b > q1) q1 = b;
    }
    least = math.min(least, math.min(p1 - q0, q1 - p0));
    if (least <= 0) return 0;
  }
  return least;
}

/// A grid of squares, each marked or not.
class Squares {
  Squares({required this.cell, required this.x, required this.y, required this.columns, required this.rows}) : marks = Uint8List(columns * rows);

  final double cell;

  /// The corner with the smallest x and y.
  final double x;
  final double y;
  final int columns;
  final int rows;
  final Uint8List marks;

  /// Running along the edge of a square does not touch it.
  static const double _hair = 1e-6;

  /// Marks the squares that a side, or the inside, of the convex four-corner piece runs through.
  void _touch(Float64List q, int at) {
    var low = double.infinity, high = double.negativeInfinity;
    for (var k = 1; k < _stride; k += 2) {
      low = math.min(low, q[at + k]);
      high = math.max(high, q[at + k]);
    }
    final first = math.max(((low - y + _hair) / cell).floor(), 0), last = math.min(((high - y - _hair) / cell).floor(), rows - 1);
    for (var r = first; r <= last; r++) {
      final from = math.max(y + r * cell, low), to = math.min(y + (r + 1) * cell, high);
      var left = double.infinity, right = double.negativeInfinity;
      for (var k = 0; k < _stride; k += 2) {
        final n = (k + 2) % _stride;
        final ax = q[at + k], ay = q[at + k + 1], bx = q[at + n], by = q[at + n + 1];
        if (math.max(ay, by) < from || math.min(ay, by) > to) continue;
        double along(double level) => ax + (bx - ax) * (level - ay) / (by - ay);
        // The part of the side between the two levels.
        final x0 = ay == by ? ax : along(ay.clamp(from, to)), x1 = ay == by ? bx : along(by.clamp(from, to));
        left = math.min(left, math.min(x0, x1));
        right = math.max(right, math.max(x0, x1));
      }
      final c0 = math.max(((left - x + _hair) / cell).floor(), 0), c1 = math.min(((right - x - _hair) / cell).floor(), columns - 1);
      if (c1 >= c0) marks.fillRange(r * columns + c0, r * columns + c1 + 1, 1);
    }
  }

  void touchLine(PlatePoint a, PlatePoint b) => _touch(Float64List.fromList([a.x, a.y, b.x, b.y, b.x, b.y, b.x, b.y]), 0);

  void touchConvex(List<PlatePoint> outline) => Ground.ofConvex(outline).mark(this, const GroundMove(1, 0, 0, 0));

  /// The marked stretches of a row, both ends included.
  Iterable<(int, int)> runs(int row) sync* {
    final start = row * columns;
    for (var c = 0; c < columns; c++) {
      if (marks[start + c] == 0) continue;
      final from = c;
      while (c + 1 < columns && marks[start + c + 1] != 0) {
        c++;
      }
      yield (from, c);
    }
  }

  /// The marked squares as few rectangles: stretches that are the same from row to row are one.
  Float64List _rectangles() {
    final out = _Pieces();
    var open = <(int, int), int>{};
    void close((int, int) run, int from, int to) {
      final x0 = x + run.$1 * cell, x1 = x + (run.$2 + 1) * cell, y0 = y + from * cell, y1 = y + to * cell;
      out.add(x0, y0, x1, y0, x1, y1, x0, y1);
    }

    for (var r = 0; r <= rows; r++) {
      final now = <(int, int), int>{};
      if (r < rows) {
        for (final run in runs(r)) {
          now[run] = open.remove(run) ?? r;
        }
      }
      open.forEach((run, from) => close(run, from, r));
      open = now;
    }
    return out.take();
  }
}
