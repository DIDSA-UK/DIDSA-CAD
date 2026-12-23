/// Where a part stands on the plate: how big, which way up, turned how far, and its middle. With the sums that need the whole shape: its outline
/// from above, its lowest point, and which face was tapped to lay it flat. No drawing and no state here.
///
/// A placement always stands on the plate, because its height is worked out and never set. The outline and the lowest point come from
/// every triangle, not from the drawn mesh, which may be thinned: the server refuses a part that is 0.05 mm off the plate.
library;

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:vector_math/vector_math.dart' as vm;

import 'ground.dart';
import 'plate_geometry.dart';
import 'slicer_api.dart' show PlatePoint, PrinterDetails;

/// A 3x3 rotation, row by row, in doubles. The 3D library's own matrices are single precision.
typedef Turn3 = List<double>;

const Turn3 kUpright = [1, 0, 0, 0, 1, 0, 0, 0, 1];

/// Swaps left and right.
const Turn3 _swap = [-1, 0, 0, 0, 1, 0, 0, 0, 1];

/// What makes a model bigger, and turns it into its mirror image, before it is tipped.
Turn3 _sizing(double scale, bool mirrored) => [mirrored ? -scale : scale, 0, 0, 0, scale, 0, 0, 0, scale];

Turn3 _times(Turn3 a, Turn3 b) => [
      for (var row = 0; row < 3; row++)
        for (var column = 0; column < 3; column++) a[row * 3] * b[column] + a[row * 3 + 1] * b[column + 3] + a[row * 3 + 2] * b[column + 6],
    ];

/// Exact for quarter turns, so that a box turned four times is where it was.
(double, double) cosSin(double degrees) {
  final quarters = degrees / 90;
  if (quarters == quarters.roundToDouble()) {
    return switch (quarters.round() % 4) { 0 => (1, 0), 1 => (0, 1), 2 => (-1, 0), _ => (0, -1) };
  }
  final radians = degrees * math.pi / 180;
  return (math.cos(radians), math.sin(radians));
}

/// The same angle, above -180 and up to 180.
double tidyAngle(double degrees) {
  final around = degrees % 360 + 0.0; // never -0
  return around > 180 ? around - 360 : around;
}

// ------------------------------------------------------------------------------------------------ the outline from above

/// What a part of one size and one way up covers, before it is turned or moved.
class Footprint {
  Footprint({required this.outline, required this.middle, required this.low, required this.high, Ground? ground}) : ground = ground ?? Ground.ofConvex(outline);

  /// The convex outline from above, anticlockwise, measured from [middle].
  final List<PlatePoint> outline;

  /// The middle of the box round the outline, in the tipped model's own numbers. The part turns about it and is placed by it.
  final PlatePoint middle;
  final double low;
  final double high;

  /// All the ground it covers, hollows and bites left out, also measured from [middle].
  final Ground ground;

  double get height => high - low;

  /// The same way up at another size, or as its mirror image, left and right swapped.
  Footprint resized(double by, {bool mirrored = false}) {
    PlatePoint moved(PlatePoint p) => (x: p.x * (mirrored ? -by : by), y: p.y * by);
    final corners = [for (final p in outline) moved(p)];
    return Footprint(
      outline: mirrored ? corners.reversed.toList() : corners,
      middle: moved(middle),
      low: low * by,
      high: high * by,
      ground: ground.resized(by, mirrored: mirrored),
    );
  }
  late final Ground _hull = Ground.ofConvex(outline);
  late final PlateBounds bounds = PlateBounds.of(outline);
  late final double narrowest = narrowestWidth(outline);

  /// From the middle to the furthest point.
  late final double reach = outline.fold(0, (most, p) => math.max(most, math.sqrt(p.x * p.x + p.y * p.y)));
}

double _cross(PlatePoint o, PlatePoint a, PlatePoint b) => (a.x - o.x) * (b.y - o.y) - (a.y - o.y) * (b.x - o.x);

/// A convex outline that points are added to a batch at a time: what is already inside is dropped quickly, so millions can go through.
class _GrowingHull {
  /// Both from the leftmost point to the rightmost.
  List<PlatePoint> _under = const [], _over = const [];
  List<PlatePoint> _new = [];

  void add(double x, double y) {
    if (!_covers(x, y)) _new.add((x: x, y: y));
    if (_new.length >= 8192) _merge();
  }

  bool _covers(double x, double y) {
    // Straight above the leftmost or rightmost point the chains do not say which end of a side is missing: let those through to the merge.
    if (_under.length < 2 || x <= _under.first.x || x >= _under.last.x) return false;
    return _side(_under, x, y) >= 0 && _side(_over, x, y) <= 0;
  }

  /// Which side of the chain's piece over [x] the point is on: positive is above.
  static double _side(List<PlatePoint> chain, double x, double y) {
    var low = 0, high = chain.length - 1;
    while (high - low > 1) {
      final middle = (low + high) >> 1;
      if (chain[middle].x <= x) {
        low = middle;
      } else {
        high = middle;
      }
    }
    return _cross(chain[low], chain[high], (x: x, y: y));
  }

  void _merge() {
    final all = [..._under, ..._over, ..._new]..sort((a, b) => a.x != b.x ? a.x.compareTo(b.x) : a.y.compareTo(b.y));
    _new = [];
    List<PlatePoint> chain(double sign) {
      final out = <PlatePoint>[];
      for (final p in all) {
        while (out.length > 1 && _cross(out[out.length - 2], out.last, p) * sign <= 1e-9) {
          out.removeLast();
        }
        if (out.isEmpty || out.last != p) out.add(p);
      }
      return out;
    }

    _under = chain(1);
    _over = chain(-1);
  }

  /// Anticlockwise.
  List<PlatePoint> close() {
    _merge();
    if (_under.length < 2) return _under;
    return [..._under, ..._over.reversed.skip(1).take(_over.length - 2)];
  }
}

List<PlatePoint> convexOutline(Iterable<PlatePoint> points) {
  final hull = _GrowingHull();
  for (final p in points) {
    hull.add(p.x, p.y);
  }
  return hull.close();
}

/// The narrowest gap a convex outline fits through.
double narrowestWidth(List<PlatePoint> convex) {
  if (convex.length < 3) return 0;
  var narrowest = double.infinity;
  for (var i = 0; i < convex.length; i++) {
    final a = convex[i], b = convex[(i + 1) % convex.length];
    final length = math.sqrt(math.pow(b.x - a.x, 2) + math.pow(b.y - a.y, 2));
    if (length < 1e-9) continue;
    narrowest = math.min(narrowest, convex.fold(0.0, (most, p) => math.max(most, _cross(a, b, p) / length)));
  }
  return narrowest.isFinite ? narrowest : 0;
}

/// A mesh as corner coordinates, nine to a triangle, in one piece or several. Asked for once for each time through it.
typedef MeshPieces = Iterable<Float32List> Function();

/// The triangles of one of our own STL files, a piece at a time.
Iterable<Float32List> stlPieces(File stl) sync* {
  const piece = 50000;
  final file = stl.openSync();
  try {
    file.setPositionSync(84);
    while (true) {
      final bytes = file.readSync(piece * 50);
      final triangles = bytes.length ~/ 50;
      if (triangles == 0) break;
      final data = ByteData.sublistView(bytes);
      final out = Float32List(triangles * 9);
      for (var t = 0; t < triangles; t++) {
        for (var i = 0; i < 9; i++) {
          out[t * 9 + i] = data.getFloat32(t * 50 + 12 + i * 4, Endian.little);
        }
      }
      yield out;
    }
  } finally {
    file.closeSync();
  }
}

/// [mesh] may be gone through more than once.
Footprint footprintOf(Iterable<Float32List> mesh, Turn3 way, {double scale = 1, bool mirrored = false}) {
  final tilt = _times(way, _sizing(scale, mirrored));
  final hull = _GrowingHull();
  var low = double.infinity, high = double.negativeInfinity;
  for (final p in mesh) {
    for (var i = 0; i + 2 < p.length; i += 3) {
      final x = p[i], y = p[i + 1], z = p[i + 2];
      hull.add(tilt[0] * x + tilt[1] * y + tilt[2] * z, tilt[3] * x + tilt[4] * y + tilt[5] * z);
      final up = tilt[6] * x + tilt[7] * y + tilt[8] * z;
      if (up < low) low = up;
      if (up > high) high = up;
    }
  }
  final outline = hull.close();
  final bounds = PlateBounds.of(outline), middle = bounds.centre;
  void flat(Float32List p, int i, Float64List out, int at) {
    final x = p[i], y = p[i + 1], z = p[i + 2];
    out[at] = tilt[0] * x + tilt[1] * y + tilt[2] * z - middle.x;
    out[at + 1] = tilt[3] * x + tilt[4] * y + tilt[5] * z - middle.y;
  }

  return Footprint(
    outline: [for (final p in outline) (x: p.x - middle.x, y: p.y - middle.y)],
    middle: middle,
    low: low,
    high: high,
    ground: Ground.ofMesh(mesh, flat, width: bounds.width, depth: bounds.depth),
  );
}

/// [mesh] at another size, or as its mirror image, which has its triangles wound the other way.
Iterable<Float32List> sizedPieces(Iterable<Float32List> mesh, double scale, bool mirrored) sync* {
  for (final p in mesh) {
    yield Float32List.fromList([for (var i = 0; i < p.length; i++) p[i] * (mirrored && i % 3 == 0 ? -scale : scale)]);
  }
}

// ------------------------------------------------------------------------------------------------ the placement

/// Never changed, only replaced: undo keeps the old ones.
class Placement {
  Placement({required this.tilt, required this.foot, required this.x, required this.y, double turn = 0, this.scale = 1, this.mirrored = false}) : turn = tidyAngle(turn);

  /// Which way up, before turning: only ever a rotation. [foot] is the part's footprint this way up, at this size.
  final Turn3 tilt;

  /// 1 is as the file has it.
  final double scale;

  /// The model's own x runs the other way, before it is tipped.
  final bool mirrored;
  final Footprint foot;

  /// Degrees about the upright axis, anticlockwise from above.
  final double turn;

  /// Where the part's middle is, in plate millimetres.
  final double x;
  final double y;

  Placement movedTo(double x, double y) => Placement(tilt: tilt, foot: foot, x: x, y: y, turn: turn, scale: scale, mirrored: mirrored);
  Placement turnedTo(double turn) => Placement(tilt: tilt, foot: foot, x: x, y: y, turn: turn, scale: scale, mirrored: mirrored);

  /// [foot] must be for the size and side it has now.
  Placement tipped(Turn3 tilt, Footprint foot) => Placement(tilt: tilt, foot: foot, x: x, y: y, turn: turn, scale: scale, mirrored: mirrored);

  Placement sizedTo(double scale) =>
      Placement(tilt: tilt, foot: foot.resized(scale / this.scale), x: x, y: y, turn: turn, scale: scale, mirrored: mirrored);

  /// Left and right swapped, as seen from the front of the plate.
  Placement inMirror() =>
      Placement(tilt: _times(_times(_swap, tilt), _swap), foot: foot.resized(1, mirrored: true), x: x, y: y, turn: -turn, scale: scale, mirrored: !mirrored);

  /// The size and way up of [other], where this one stands and turned as this one is.
  Placement shapedAs(Placement other, {double? turn}) =>
      Placement(tilt: other.tilt, foot: other.foot, x: x, y: y, turn: turn ?? this.turn, scale: other.scale, mirrored: other.mirrored);

  bool sameAs(Placement other) => identical(foot, other.foot) && turn == other.turn && x == other.x && y == other.y;

  /// From model to plate millimetres, as the API wants it: the first three rows of a 4x4, row by row.
  late final List<double> rows = () {
    final (c, s) = cosSin(turn);
    final r = _times(_times([c, -s, 0, s, c, 0, 0, 0, 1], tilt), _sizing(scale, mirrored));
    final m = foot.middle;
    return [
      r[0], r[1], r[2], x - (c * m.x - s * m.y), //
      r[3], r[4], r[5], y - (s * m.x + c * m.y), //
      r[6], r[7], r[8], -foot.low,
    ];
  }();

  /// [rows] as text, to tell whether two plates are the same.
  late final String written = rows.join(',');

  /// Where the matrix [m], from the server, puts a part that was sent standing as this. Only turned about the upright axis and moved.
  Placement setDown(List<double> m) {
    final r = rows;
    // How far it was turned: the part's own axes on the ground before and after.
    var cosine = 0.0, sine = 0.0;
    for (var i = 0; i < 3; i++) {
      cosine += r[i] * m[i] + r[4 + i] * m[4 + i];
      sine += r[i] * m[4 + i] - r[4 + i] * m[i];
    }
    final by = math.atan2(sine, cosine) * 180 / math.pi, near = by.roundToDouble();
    final turned = turnedTo(turn + ((by - near).abs() < 1e-6 ? near : by));
    return turned.movedTo(turned.x + m[3] - turned.rows[3], turned.y + m[7] - turned.rows[7]);
  }

  /// Where a point of [Footprint.ground] is on the plate.
  late final GroundMove move = () {
    final (c, s) = cosSin(turn);
    return GroundMove(c, s, x, y);
  }();

  /// The box round it, along the plate's sides.
  late final PlateBounds bounds = PlateBounds.of(outline);

  /// Whether the two parts are in each other's way. Never false for what the server refuses.
  bool overlaps(Placement other) {
    final a = bounds, b = other.bounds;
    if (a.minX >= b.maxX || b.minX >= a.maxX || a.minY >= b.maxY || b.minY >= a.maxY) return false;
    // Ground laid on squares is a little too large. The outline is not: parts that stand clear of each other by that, do.
    if (foot.ground.square + other.foot.ground.square > 0 && !foot._hull.overlaps(move, other.foot._hull, other.move)) return false;
    return foot.ground.overlaps(move, other.foot.ground, other.move);
  }

  /// [rows], for drawing.
  late final vm.Matrix4 matrix = vm.Matrix4(
    rows[0], rows[4], rows[8], 0, //
    rows[1], rows[5], rows[9], 0, //
    rows[2], rows[6], rows[10], 0, //
    rows[3], rows[7], rows[11], 1,
  );

  /// The outline from above, on the plate.
  late final List<PlatePoint> outline = () {
    final (c, s) = cosSin(turn);
    return [for (final p in foot.outline) (x: x + c * p.x - s * p.y, y: y + s * p.x + c * p.y)];
  }();
}

enum TipWay { forwards, sideways }

/// The nearest whole quarter turn: a part turned by 30 degrees still tips onto one of its own sides, not onto a corner.
double _quarter(double turn) => (turn / 90).roundToDouble() * 90;

/// [from] after a quarter turn that brings its top to the front, or to the right.
Turn3 tippedOver(Placement from, TipWay way) {
  final (c, s) = cosSin(_quarter(from.turn));
  final tip = way == TipWay.forwards ? const [1.0, 0.0, 0.0, 0.0, 0.0, -1.0, 0.0, 1.0, 0.0] : const [0.0, 0.0, 1.0, 0.0, 1.0, 0.0, -1.0, 0.0, 0.0];
  return _times(_times(_times([c, s, 0, -s, c, 0, 0, 0, 1], tip), [c, -s, 0, s, c, 0, 0, 0, 1]), from.tilt);
}

/// The tilt that keeps [at] the same way up when its design turned the model from [before] to [now], both as an assembly turns a component.
Turn3 tiltAfter(Placement at, Turn3 before, Turn3 now) {
  Turn3 back(Turn3 t) => [t[0], t[3], t[6], t[1], t[4], t[7], t[2], t[5], t[8]];
  final by = _times(before, back(now));
  if (Iterable<int>.generate(9).every((i) => (by[i] - kUpright[i]).abs() < 1e-9)) return at.tilt;
  // A mirrored part is mirrored in its model's own numbers, before it is tipped.
  return _clean(_times(at.tilt, at.mirrored ? _times(_times(_swap, by), _swap) : by));
}

/// How tall the part would be after [tippedOver].
double heightTipped(Placement from, TipWay way) {
  final across = (_quarter(from.turn) / 90).round().isOdd;
  return (way == TipWay.forwards) != across ? from.foot.bounds.depth : from.foot.bounds.width;
}

// ------------------------------------------------------------------------------------------------ does it fit

enum PlateProblem {
  waiting('Not on the plate', 'is not on the plate.'),
  offPlate('Off the plate', 'hangs over the edge of the plate.'),
  keepClear('In the way', 'is over an area this printer keeps clear.'),
  tooTall('Too tall', 'is taller than this printer can print.'),
  overlap('Overlapping', 'overlaps another part.');

  const PlateProblem(this.label, this.words);

  /// On the part itself, and in a message after the part's name.
  final String label;
  final String words;
}

/// The server allows 0.01 mm.
const double _edgeMm = 0.005;

/// How far [p] is outside the outline; 0 or less when it is inside or on it.
double outsideBy(List<PlatePoint> outline, PlatePoint p) {
  var inside = false;
  var nearest = double.infinity;
  for (var i = 0; i < outline.length; i++) {
    final a = outline[i], b = outline[(i + 1) % outline.length];
    final dx = b.x - a.x, dy = b.y - a.y, length = dx * dx + dy * dy;
    if ((a.y > p.y) != (b.y > p.y) && p.x < a.x + dx * (p.y - a.y) / dy) inside = !inside;
    final along = length == 0 ? 0.0 : (((p.x - a.x) * dx + (p.y - a.y) * dy) / length).clamp(0.0, 1.0);
    final ex = p.x - a.x - along * dx, ey = p.y - a.y - along * dy;
    nearest = math.min(nearest, ex * ex + ey * ey);
  }
  final distance = math.sqrt(nearest);
  return inside ? -distance : distance;
}

double _area(List<PlatePoint> polygon) {
  var twice = 0.0;
  for (var i = 0; i < polygon.length; i++) {
    final a = polygon[i], b = polygon[(i + 1) % polygon.length];
    twice += a.x * b.y - a.y * b.x;
  }
  return twice / 2;
}

bool _isConvex(List<PlatePoint> polygon) {
  final sign = _area(polygon).sign;
  for (var i = 0; i < polygon.length; i++) {
    if (_cross(polygon[i], polygon[(i + 1) % polygon.length], polygon[(i + 2) % polygon.length]) * sign < -1e-9) return false;
  }
  return true;
}

/// What is left of [polygon] inside the convex anticlockwise [cutter], drawn in by [inset].
List<PlatePoint> _cut(List<PlatePoint> polygon, List<PlatePoint> cutter, {double inset = 0}) {
  var left = polygon;
  for (var i = 0; i < cutter.length && left.isNotEmpty; i++) {
    final a = cutter[i], b = cutter[(i + 1) % cutter.length];
    final edge = inset == 0 ? 0.0 : inset * math.sqrt(math.pow(b.x - a.x, 2) + math.pow(b.y - a.y, 2));
    final out = <PlatePoint>[];
    for (var k = 0; k < left.length; k++) {
      final p = left[k], q = left[(k + 1) % left.length];
      final sp = _cross(a, b, p) - edge, sq = _cross(a, b, q) - edge;
      if (sp >= 0) out.add(p);
      if ((sp >= 0) != (sq >= 0)) out.add((x: p.x + (q.x - p.x) * sp / (sp - sq), y: p.y + (q.y - p.y) * sp / (sp - sq)));
    }
    left = out;
  }
  return left;
}

/// Whether the convex anticlockwise [shape] shares ground with [polygon].
bool _shares(List<PlatePoint> shape, List<PlatePoint> polygon) => shape.length > 2 && _area(_cut(polygon, shape)).abs() > 1e-9;

/// A printer's plate, ready for the checks.
class PlateRules {
  PlateRules(this.printer)
      : outline = _anticlockwise(printer.outline),
        // A part may touch such an area, so it is taken a hair smaller.
        keepClear = [
          for (final area in printer.excluded)
            if (area.length > 2) _isConvex(area) ? _cut(_anticlockwise(area), _anticlockwise(area), inset: _edgeMm) : area,
        ],
        convex = _isConvex(printer.outline);

  final PrinterDetails printer;
  final List<PlatePoint> outline;
  final List<List<PlatePoint>> keepClear;
  final bool convex;
  late final PlateBounds bounds = PlateBounds.of(outline);

  static List<PlatePoint> _anticlockwise(List<PlatePoint> polygon) => _area(polygon) < 0 ? polygon.reversed.toList() : polygon;

  /// What is wrong with a part there, or null. [drawn] is its mesh for the cases where the outline alone would refuse too much: an L round
  /// the corner a printer keeps clear. It may be thinned, since the server has the last word. Without it, such a part passes.
  PlateProblem? problem(Placement at, Float32List? drawn) {
    if (at.outline.any((p) => outsideBy(outline, p) > _edgeMm)) return _shares(at.outline, outline) ? PlateProblem.offPlate : PlateProblem.waiting;
    if (drawn != null && !convex) {
      final r = at.rows;
      for (var i = 0; i < drawn.length; i += 3) {
        if (outsideBy(outline, _onPlate(r, drawn, i)) > _edgeMm) return PlateProblem.offPlate;
      }
    }
    if (drawn != null) {
      final near = keepClear.where((area) => _shares(at.outline, area)).toList();
      if (near.isNotEmpty && _anyTriangle(at.rows, drawn, near)) return PlateProblem.keepClear;
    }
    return at.foot.height > printer.heightMm + _edgeMm ? PlateProblem.tooTall : null;
  }

  static PlatePoint _onPlate(List<double> r, Float32List p, int i) =>
      (x: r[0] * p[i] + r[1] * p[i + 1] + r[2] * p[i + 2] + r[3], y: r[4] * p[i] + r[5] * p[i + 1] + r[6] * p[i + 2] + r[7]);

  static bool _anyTriangle(List<double> rows, Float32List drawn, List<List<PlatePoint>> areas) {
    final boxes = [for (final area in areas) (area, PlateBounds.of(area))];
    for (var i = 0; i + 8 < drawn.length; i += 9) {
      final a = _onPlate(rows, drawn, i), b = _onPlate(rows, drawn, i + 3), c = _onPlate(rows, drawn, i + 6);
      for (final (area, box) in boxes) {
        if (math.max(a.x, math.max(b.x, c.x)) <= box.minX || math.min(a.x, math.min(b.x, c.x)) >= box.maxX) continue;
        if (math.max(a.y, math.max(b.y, c.y)) <= box.minY || math.min(a.y, math.min(b.y, c.y)) >= box.maxY) continue;
        if (_shares(_cross(a, b, c) < 0 ? [a, c, b] : [a, b, c], area)) return true;
      }
    }
    return false;
  }

  /// By its outline alone, so a little stricter than [problem].
  bool fits(Placement at) => at.outline.every((p) => outsideBy(outline, p) <= _edgeMm) && !keepClear.any((area) => _shares(at.outline, area));

  /// The nearest place where the part fits, a little in from the edge if there is room; turned only if it must be. Null when there is none.
  Placement? nearestFit(Placement at) {
    for (final turn in const [0.0, 90.0, 45.0, 15.0, 30.0, 60.0, 75.0, 105.0, 120.0, 135.0, 150.0, 165.0]) {
      final turned = turn == 0 ? at : at.turnedTo(at.turn + turn);
      if (convex) {
        Placement? slid;
        for (final margin in const [2.0, 0.0]) {
          slid = _slide(turned, margin);
          if (slid != null && fits(slid)) return slid;
        }
        if (slid == null) continue; // does not fit even without the areas to keep clear
      }
      if (_search(turned) case final found?) return found;
    }
    return null;
  }

  /// Pushes the part in from whichever edge it is furthest over, until it is over none.
  Placement? _slide(Placement at, double margin) {
    final (c, s) = cosSin(at.turn);
    final edges = <({double nx, double ny, double least})>[];
    for (var i = 0; i < outline.length; i++) {
      final a = outline[i], b = outline[(i + 1) % outline.length];
      final length = math.sqrt(math.pow(b.x - a.x, 2) + math.pow(b.y - a.y, 2));
      if (length < 1e-9) continue;
      final nx = -(b.y - a.y) / length, ny = (b.x - a.x) / length; // inwards
      final nearest = at.foot.outline.fold(double.infinity, (least, p) => math.min(least, (c * p.x - s * p.y) * nx + (s * p.x + c * p.y) * ny));
      edges.add((nx: nx, ny: ny, least: a.x * nx + a.y * ny + margin - nearest));
    }
    var x = at.x, y = at.y;
    for (var step = 0; step < 400; step++) {
      var worst = 0.0;
      ({double nx, double ny, double least})? over;
      for (final e in edges) {
        final by = e.least - (x * e.nx + y * e.ny);
        if (by > worst) (worst, over) = (by, e);
      }
      if (over == null || worst < _edgeMm / 2) return at.movedTo(x, y);
      x += over.nx * worst;
      y += over.ny * worst;
    }
    return null;
  }

  Placement? _search(Placement at) {
    const across = 50;
    final spots = [
      for (var i = 0; i <= across; i++)
        for (var j = 0; j <= across; j++) (x: bounds.minX + bounds.width * i / across, y: bounds.minY + bounds.depth * j / across),
    ];
    double far(PlatePoint p) => (p.x - at.x) * (p.x - at.x) + (p.y - at.y) * (p.y - at.y);
    spots.sort((a, b) => far(a).compareTo(far(b)));
    for (final spot in spots) {
      if (!fits(at.movedTo(spot.x, spot.y))) continue;
      // Back towards where it was, as far as it still fits.
      var good = 0.0, bad = 1.0;
      Placement between(double t) => at.movedTo(spot.x + (at.x - spot.x) * t, spot.y + (at.y - spot.y) * t);
      for (var i = 0; i < 12; i++) {
        final t = (good + bad) / 2;
        if (fits(between(t))) {
          good = t;
        } else {
          bad = t;
        }
      }
      return between(good);
    }
    return null;
  }
}

// ------------------------------------------------------------------------------------------------ touching the part

/// The first triangle a ray meets: how many [direction]s away, and its corners. Coordinates are the mesh's own.
({double t, List<double> corners})? firstHit(Iterable<Float32List> mesh, vm.Vector3 from, vm.Vector3 direction) {
  final ox = from.x, oy = from.y, oz = from.z, dx = direction.x, dy = direction.y, dz = direction.z;
  var best = double.infinity;
  List<double>? corners;
  for (final p in mesh) {
    for (var i = 0; i + 8 < p.length; i += 9) {
      final ax = p[i], ay = p[i + 1], az = p[i + 2];
      final ux = p[i + 3] - ax, uy = p[i + 4] - ay, uz = p[i + 5] - az;
      final wx = p[i + 6] - ax, wy = p[i + 7] - ay, wz = p[i + 8] - az;
      final hx = dy * wz - dz * wy, hy = dz * wx - dx * wz, hz = dx * wy - dy * wx;
      final det = ux * hx + uy * hy + uz * hz;
      if (det == 0) continue;
      final sx = ox - ax, sy = oy - ay, sz = oz - az;
      final u = (sx * hx + sy * hy + sz * hz) / det;
      if (!(u >= 0 && u <= 1)) continue;
      final qx = sy * uz - sz * uy, qy = sz * ux - sx * uz, qz = sx * uy - sy * ux;
      final v = (dx * qx + dy * qy + dz * qz) / det;
      if (!(v >= 0 && u + v <= 1)) continue;
      final t = (wx * qx + wy * qy + wz * qz) / det;
      if (t > 0 && t < best) {
        best = t;
        corners = [for (var k = 0; k < 9; k++) p[i + k]];
      }
    }
  }
  return corners == null ? null : (t: best, corners: corners);
}

/// Whether a ray passes through a box: a quick no, before [firstHit] looks at every triangle.
bool meetsBox(vm.Vector3 from, vm.Vector3 direction, vm.Vector3 min, vm.Vector3 max) {
  var near = 0.0, far = double.infinity;
  for (var axis = 0; axis < 3; axis++) {
    final o = from[axis], d = direction[axis], low = min[axis] - 1e-3, high = max[axis] + 1e-3;
    if (d == 0) {
      if (o < low || o > high) return false;
      continue;
    }
    final a = (low - o) / d, b = (high - o) / d;
    near = math.max(near, math.min(a, b));
    far = math.min(far, math.max(a, b));
  }
  return near <= far;
}

/// Why a tapped face cannot go on the plate.
enum FaceProblem {
  curved('That face is curved, so the part would rock on it. Tap a flat one.'),
  tiny('That face is too small to stand on. Tap a larger one.'),
  recessed("Another part of the shape sticks out past that face, so it can't sit on the plate. Tap a different one."),
  missed('Tap a face of the part.');

  const FaceProblem(this.words);

  final String words;
}

/// The part laid on a tapped face, or why not.
class LaidFlat {
  const LaidFlat(Turn3 this.tilt, Footprint this.foot) : problem = null;
  const LaidFlat.not(FaceProblem this.problem)
      : tilt = null,
        foot = null;

  final Turn3? tilt;
  final Footprint? foot;
  final FaceProblem? problem;
}

/// A face narrower than this does not hold a part up.
const double kNarrowestFaceMm = 1;

/// Triangles count as one flat face when they turn less than this, and stay this close to one plane.
final double _sameWay = math.cos(1 * math.pi / 180);
const double _samePlaneMm = 0.02;

/// Faces that meet at less than this belong to a curve, if they are of a size. A circle of 18 sides or fewer counts as flat sides.
final double _smooth = math.cos(19.9 * math.pi / 180);

typedef _Plane = ({double nx, double ny, double nz, double d});

_Plane? _planeOf(List<double> p, int i) {
  final ux = p[i + 3] - p[i], uy = p[i + 4] - p[i + 1], uz = p[i + 5] - p[i + 2];
  final wx = p[i + 6] - p[i], wy = p[i + 7] - p[i + 1], wz = p[i + 8] - p[i + 2];
  final nx = uy * wz - uz * wy, ny = uz * wx - ux * wz, nz = ux * wy - uy * wx;
  final length = math.sqrt(nx * nx + ny * ny + nz * nz);
  if (length < 1e-12) return null;
  return (nx: nx / length, ny: ny / length, nz: nz / length, d: (nx * p[i] + ny * p[i + 1] + nz * p[i + 2]) / length);
}

double _alike(_Plane a, _Plane b) => a.nx * b.nx + a.ny * b.ny + a.nz * b.nz;

bool _inPlane(_Plane plane, List<double> p, int i) {
  for (var k = i; k < i + 9; k += 3) {
    if ((plane.nx * p[k] + plane.ny * p[k + 1] + plane.nz * p[k + 2] - plane.d).abs() > _samePlaneMm) return false;
  }
  return true;
}

double _triangleArea(List<double> p, int i) {
  final ux = p[i + 3] - p[i], uy = p[i + 4] - p[i + 1], uz = p[i + 5] - p[i + 2];
  final wx = p[i + 6] - p[i], wy = p[i + 7] - p[i + 1], wz = p[i + 8] - p[i + 2];
  final nx = uy * wz - uz * wy, ny = uz * wx - ux * wz, nz = ux * wy - uy * wx;
  return math.sqrt(nx * nx + ny * ny + nz * nz) / 2;
}

/// A triangle's three sides, each the same from either end. Corners are matched to a thousandth of a millimetre.
Iterable<Object> _sides(List<double> p, int i) {
  final corners = [for (var k = i; k < i + 9; k += 3) ((p[k] * 1000).round(), (p[k + 1] * 1000).round(), (p[k + 2] * 1000).round())];
  bool before((int, int, int) a, (int, int, int) b) => a.$1 != b.$1 ? a.$1 < b.$1 : (a.$2 != b.$2 ? a.$2 < b.$2 : a.$3 < b.$3);
  return [
    for (var k = 0; k < 3; k++) before(corners[k], corners[(k + 1) % 3]) ? (corners[k], corners[(k + 1) % 3]) : (corners[(k + 1) % 3], corners[k]),
  ];
}

/// The smallest rotation that points [n] straight down.
Turn3 _pointDown(double nx, double ny, double nz) {
  final length = math.sqrt(nx * nx + ny * ny + nz * nz);
  final ax = nx / length, ay = ny / length, az = nz / length;
  if (1 - az < 1e-12) return const [1, 0, 0, 0, -1, 0, 0, 0, -1];
  // About v = n x down = (-ay, ax, 0), by the angle whose cosine is -az.
  final vx = -ay, vy = ax, k = 1 / (1 - az);
  return [1 - vy * vy * k, vx * vy * k, vy, vx * vy * k, 1 - vx * vx * k, -vx, -vy, vx, 1 - (vx * vx + vy * vy) * k];
}

/// Takes rounding out of a rotation that is meant to be all quarter turns.
Turn3 _clean(Turn3 turn) => turn.every((v) => (v - v.roundToDouble()).abs() < 1e-6) ? [for (final v in turn) v.roundToDouble() + 0.0] : turn;

/// Lays the part on the face the ray meets first. The ray is in the mesh's own coordinates. Goes through the whole mesh a few times.
LaidFlat layFlat(MeshPieces mesh, Turn3 tilt, vm.Vector3 from, vm.Vector3 direction) {
  final hit = firstHit(mesh(), from, direction);
  final face = hit == null ? null : _planeOf(hit.corners, 0);
  if (face == null) return const LaidFlat.not(FaceProblem.missed);

  // The whole flat face, its area, its outer sides and its average direction.
  final points = <double>[];
  final edge = <Object>{};
  var area = 0.0, nx = 0.0, ny = 0.0, nz = 0.0;
  for (final p in mesh()) {
    for (var i = 0; i + 8 < p.length; i += 9) {
      final plane = _planeOf(p, i);
      if (plane == null || _alike(plane, face) < _sameWay || !_inPlane(face, p, i)) continue;
      final a = _triangleArea(p, i);
      area += a;
      nx += plane.nx * a;
      ny += plane.ny * a;
      nz += plane.nz * a;
      points.addAll([for (var k = i; k < i + 9; k++) p[k]]);
      for (final side in _sides(p, i)) {
        if (!edge.remove(side)) edge.add(side);
      }
    }
  }

  // Curved: it runs smoothly into at least two neighbours of about its own size. A flat face with rounded edges has only thin ones, and two
  // flat faces at a shallow angle have only each other.
  final around = <_Plane>[];
  for (final p in mesh()) {
    for (var i = 0; i + 8 < p.length; i += 9) {
      final plane = _planeOf(p, i);
      if (plane == null || _alike(plane, face) < _smooth || (_alike(plane, face) >= _sameWay && _inPlane(face, p, i))) continue;
      if (around.length < 64 && _sides(p, i).any(edge.contains) && !around.any((a) => _alike(a, plane) >= _sameWay && _inPlane(a, p, i))) around.add(plane);
    }
  }
  if (around.length > 1) {
    final sizes = List.filled(around.length, 0.0);
    for (final p in mesh()) {
      for (var i = 0; i + 8 < p.length; i += 9) {
        final plane = _planeOf(p, i);
        if (plane == null || _alike(plane, face) < _smooth - 0.02) continue;
        for (var k = 0; k < around.length; k++) {
          if (_alike(around[k], plane) >= _sameWay && _inPlane(around[k], p, i)) sizes[k] += _triangleArea(p, i);
        }
      }
    }
    if (sizes.where((s) => s > area / 3).length > 1) return const LaidFlat.not(FaceProblem.curved);
  }

  // The side towards the viewer goes down, whichever way the file winds its triangles.
  final away = nx * direction.x + ny * direction.y + nz * direction.z > 0 ? -1.0 : 1.0;
  final down = _pointDown(
    away * (tilt[0] * nx + tilt[1] * ny + tilt[2] * nz),
    away * (tilt[3] * nx + tilt[4] * ny + tilt[5] * nz),
    away * (tilt[6] * nx + tilt[7] * ny + tilt[8] * nz),
  );
  final next = _clean(_times(down, tilt));
  PlatePoint flat(List<double> p, int i) =>
      (x: next[0] * p[i] + next[1] * p[i + 1] + next[2] * p[i + 2], y: next[3] * p[i] + next[4] * p[i + 1] + next[5] * p[i + 2]);
  double up(List<double> p, int i) => next[6] * p[i] + next[7] * p[i + 1] + next[8] * p[i + 2];
  if (narrowestWidth(convexOutline([for (var i = 0; i < points.length; i += 3) flat(points, i)])) < kNarrowestFaceMm) {
    return const LaidFlat.not(FaceProblem.tiny);
  }

  final foot = footprintOf(mesh(), next);
  if (up(points, 0) - foot.low > 2 * _samePlaneMm) {
    // A pocket's floor: fine when the rim round it is flat and holds the part up.
    final rim = _GrowingHull();
    for (final p in mesh()) {
      for (var i = 0; i + 2 < p.length; i += 3) {
        if (up(p, i) - foot.low > 2 * _samePlaneMm) continue;
        final at = flat(p, i);
        rim.add(at.x, at.y);
      }
    }
    if (narrowestWidth(rim.close()) < kNarrowestFaceMm) return const LaidFlat.not(FaceProblem.recessed);
  }
  return LaidFlat(next, foot);
}
