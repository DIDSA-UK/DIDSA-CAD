/// Finding places on a plate that has parts on it already: for a part being added or put right, for copies, and for a dragged part that
/// clicks into line. No drawing and no state here.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'ground.dart';
import 'part_placement.dart';
import 'slicer_api.dart' show PlatePoint;

/// What the server takes on one plate, and in one go when it arranges.
const int kMostOnPlate = 50;
const int kMostInAll = 200;

/// How small and how large a part can be made, against its file.
const double kSmallestScale = 0.01, kLargestScale = 100;

/// How far apart parts are set down when nobody says otherwise: a rim round each would still not touch.
const double kUsualGapMm = 2;

enum FillOrder { nearest, fromCorner }

/// The part of a plate that nothing stands on, on a grid. Everything is taken a little larger than it is, never smaller, so a place found
/// here is free; a place a part would only just fit may be missed.
class FreeSpace {
  FreeSpace(this.rules, {Iterable<Placement> taken = const [], this.gapMm = kUsualGapMm, double cell = 1})
      : cell = math.max(cell, math.max(rules.bounds.width, rules.bounds.depth) / 500) {
    final b = rules.bounds;
    _columns = math.max(1, (b.width / this.cell - 1e-6).ceil());
    _rows = math.max(1, (b.depth / this.cell - 1e-6).ceil());
    _taken = _grid();
    _markOffPlate();
    for (final at in taken) {
      _mark(at);
    }
    _count();
  }

  final PlateRules rules;
  final double gapMm;
  final double cell;
  late final int _columns, _rows;
  late final Squares _taken;

  /// How many squares are taken in each row up to each column.
  late final Int32List _sums = Int32List(_rows * (_columns + 1));

  Squares _grid() => Squares(cell: cell, x: rules.bounds.minX, y: rules.bounds.minY, columns: _columns, rows: _rows);

  /// The squares off each plate, by the size of a square: the same for every search on it.
  static final Expando<Map<double, Uint8List>> _offPlate = Expando();

  void _markOffPlate() {
    final known = _offPlate[rules] ??= {};
    if (known[cell] case final marks?) return _taken.marks.setAll(0, marks);
    final outline = rules.outline;
    // A square is on the plate when its middle is and no side of the plate runs through it.
    for (var r = 0; r < _rows; r++) {
      for (var c = 0; c < _columns; c++) {
        if (outsideBy(outline, (x: _taken.x + (c + 0.5) * cell, y: _taken.y + (r + 0.5) * cell)) > 0) _taken.marks[r * _columns + c] = 1;
      }
    }
    for (var i = 0; i < outline.length; i++) {
      _taken.touchLine(outline[i], outline[(i + 1) % outline.length]);
    }
    for (final area in rules.keepClear) {
      // One with a bite in it is taken whole: this only looks for a good place, and says nothing of a bad one.
      if (area.length > 2) _taken.touchConvex(convexOutline(area));
    }
    known[cell] = Uint8List.fromList(_taken.marks);
  }

  /// Takes the ground of a part, and [gapMm] round it.
  void _mark(Placement at) {
    final own = _grid();
    at.foot.ground.mark(own, at.move);
    final reach = (gapMm / cell - 1e-6).ceil();
    for (var r = 0; r < _rows; r++) {
      for (final (from, to) in own.runs(r)) {
        for (var dy = -reach; dy <= reach; dy++) {
          final row = r + dy;
          if (row < 0 || row >= _rows) continue;
          // Between two squares there is one less than the steps from one to the other.
          final up = math.max(dy.abs() - 1, 0) * cell;
          final along = math.sqrt(math.max(gapMm * gapMm - up * up, 0.0));
          final int wide = gapMm == 0 ? 0 : (along / cell - 1e-6).ceil();
          final first = math.max(from - wide, 0), last = math.min(to + wide, _columns - 1);
          _taken.marks.fillRange(row * _columns + first, row * _columns + last + 1, 1);
        }
      }
    }
  }

  void _count({int from = 0, int? to}) {
    for (var r = from; r < (to ?? _rows); r++) {
      var sum = 0;
      final at = r * (_columns + 1);
      for (var c = 0; c < _columns; c++) {
        sum += _taken.marks[r * _columns + c];
        _sums[at + c + 1] = sum;
      }
    }
  }

  void add(Placement at) {
    _mark(at);
    final reach = gapMm + 2 * cell, b = at.bounds;
    _count(
      from: ((b.minY - reach - _taken.y) / cell).floor().clamp(0, _rows),
      to: ((b.maxY + reach - _taken.y) / cell).ceil().clamp(0, _rows),
    );
  }

  /// The nearest free place to [at], turned a quarter if it must be. Null when there is none.
  Placement? nearest(Placement at) {
    for (final turned in [at, at.turnedTo(at.turn + 90)]) {
      if (place(turned, 1).firstOrNull case final found?) return found;
    }
    return null;
  }

  /// Up to [most] of the part [like], each where nothing is, and takes those places: the nearest to where [like] is first, or row by row
  /// from the front left corner, which fills a plate better.
  List<Placement> place(Placement like, int most, {FillOrder order = FillOrder.nearest}) {
    final b = like.bounds;
    final own = Squares(
      cell: cell,
      x: b.minX,
      y: b.minY,
      columns: math.max(1, (b.width / cell - 1e-6).ceil()),
      rows: math.max(1, (b.depth / cell - 1e-6).ceil()),
    );
    like.foot.ground.mark(own, like.move);
    final shape = [
      for (var r = 0; r < own.rows; r++)
        for (final (from, to) in own.runs(r)) (r, from, to + 1),
    ];
    final across = _columns - own.columns + 1, up = _rows - own.rows + 1;
    if (across <= 0 || up <= 0 || most <= 0) return const [];

    bool free(int row, int column) {
      for (final (r, from, to) in shape) {
        final at = (row + r) * (_columns + 1) + column;
        if (_sums[at + to] != _sums[at + from]) return false;
      }
      return true;
    }

    final places = Int32List(across * up);
    if (order == FillOrder.nearest) {
      final x = (b.minX - _taken.x) / cell, y = (b.minY - _taken.y) / cell;
      final far = Float64List(across * up);
      for (var i = 0; i < far.length; i++) {
        final dx = i % across - x, dy = i ~/ across - y;
        far[i] = dx * dx + dy * dy;
      }
      // For one place there is no need to put them all in order.
      if (most == 1) {
        var best = -1;
        for (var i = 0; i < far.length; i++) {
          if ((best < 0 || far[i] < far[best]) && free(i ~/ across, i % across)) best = i;
        }
        return best < 0 ? const [] : [_take(like, best ~/ across, best % across)];
      }
      final sorted = List<int>.generate(far.length, (i) => i)..sort((a, b) => far[a].compareTo(far[b]));
      places.setAll(0, sorted);
    } else {
      for (var i = 0; i < places.length; i++) {
        places[i] = i;
      }
    }
    // What is taken only grows, so a place that is not free now never will be: once through is enough.
    final found = <Placement>[];
    for (final i in places) {
      if (found.length >= most) break;
      if (free(i ~/ across, i % across)) found.add(_take(like, i ~/ across, i % across));
    }
    return found;
  }

  Placement _take(Placement like, int row, int column) {
    final b = like.bounds;
    final at = like.movedTo(like.x + _taken.x + column * cell - b.minX, like.y + _taken.y + row * cell - b.minY);
    add(at);
    return at;
  }
}

/// Where a part waits when there is no room: beside the plate, on the right, clear of the others there.
Placement besidePlate(PlateRules rules, Placement at, Iterable<Placement> others) {
  final b = rules.bounds, own = at.bounds;
  final rows = math.max(1, (b.depth / (own.depth + 5)).floor());
  // Each of the others can be in the way of so many places at most: this ends.
  for (var i = 0;; i++) {
    final here = at.movedTo(at.x + b.maxX + 10 - own.minX + i ~/ rows * (own.width + 5), at.y + b.minY + i % rows * (own.depth + 5) - own.minY);
    if (!others.any(here.overlaps)) return here;
  }
}

// ------------------------------------------------------------------------------------------------ copies

/// Copies not made yet. [ghosts] are where they would stand; one that does not fit there will not be made. The part itself moves to
/// [original] when that makes room for more. [elsewhere] more are for other plates.
class CopiesPlan {
  const CopiesPlan({required this.ghosts, this.original, this.elsewhere = 0});

  final List<({Placement at, bool fits})> ghosts;
  final Placement? original;
  final int elsewhere;

  int get fitting => ghosts.where((g) => g.fits).length;
  int get adds => fitting + elsewhere;
  int get misfits => ghosts.length - fitting;
}

/// [more] copies as near to the part as there is room, and the rest on more plates.
CopiesPlan planNumber(PlateRules rules, Placement part, List<Placement> others, int more, {required bool canMove}) {
  final room = math.max(0, kMostOnPlate - 1 - others.length);
  var found = _nearby(rules, part, others, math.min(more, room));
  Placement? original;
  if (found.length < math.min(more, room)) {
    // In neat rows more may fit.
    final full = planFill(rules, part, others, left: more, canMove: canMove && others.isEmpty);
    if (full.fitting > found.length) {
      found = [for (final g in full.ghosts) g.at];
      original = full.original;
    }
  }
  final left = more - found.length;
  return CopiesPlan(
    ghosts: [for (final at in found) (at: at, fits: true)],
    original: original,
    elsewhere: left == 0 || fillEmpty(rules, part, 1).isEmpty ? 0 : left,
  );
}

List<Placement> _nearby(PlateRules rules, Placement part, List<Placement> others, int most) =>
    FreeSpace(rules, taken: [part, ...others]).place(part, most);

/// As many as fit on an empty plate, at most [most].
List<Placement> fillEmpty(PlateRules rules, Placement part, int most) {
  final middle = part.movedTo(rules.bounds.centre.x, rules.bounds.centre.y);
  final near = FreeSpace(rules).place(middle, most);
  if (near.length >= most) return near;
  final full = planFill(rules, middle, const [], left: most, canMove: true);
  final all = [full.original ?? middle, for (final g in full.ghosts) g.at].where(rules.fits).take(most).toList();
  return all.length > near.length ? all : near;
}

/// [across] by [back] parts in even rows, the part itself one of them, [gap] mm apart. It stays where it is, unless [canMove] and more fit
/// with the whole grid in the middle. No more than [left] are made.
CopiesPlan planGrid(PlateRules rules, Placement part, List<Placement> others,
    {required int across, required int back, required double gap, required int left, required bool canMove}) {
  final b = part.bounds, stepX = b.width + gap, stepY = b.depth + gap;
  final middle = rules.bounds.centre;
  CopiesPlan from(Placement first, int column, int row, {Placement? original}) {
    var room = math.min(left, kMostOnPlate - 1 - others.length);
    return CopiesPlan(
      original: original,
      ghosts: [
        for (var r = 0; r < back; r++)
          for (var c = 0; c < across; c++)
            if (r != row || c != column)
              () {
                final at = first.movedTo(first.x + (c - column) * stepX, first.y + (r - row) * stepY);
                final fits = rules.fits(at) && !others.any(at.overlaps) && room > 0;
                if (fits) room--;
                return (at: at, fits: fits);
              }(),
      ],
    );
  }

  /// Which one of a row the part is, for the row to be as near the middle as it can.
  int place(int many, double step, double at, double middle) => ((many - 1) / 2 - (middle - at) / step).round().clamp(0, many - 1);
  final stays = from(part, place(across, stepX, part.x, middle.x), place(back, stepY, part.y, middle.y));
  if (!canMove || stays.misfits == 0) return stays;
  final corner = part.movedTo(middle.x - (across - 1) / 2 * stepX, middle.y - (back - 1) / 2 * stepY);
  if (!rules.fits(corner) || others.any(corner.overlaps)) return stays;
  final moved = from(corner, 0, 0, original: corner);
  return moved.fitting > stays.fitting ? moved : stays;
}

/// As many copies as fit beside [others], at most the [left] nearest to the part. With [canMove] the part itself may move to make room for more.
CopiesPlan planFill(PlateRules rules, Placement part, List<Placement> others, {required int left, required bool canMove}) {
  final room = math.max(0, kMostOnPlate - others.length);
  final enough = room - 1;
  double far(Placement p) => (p.x - part.x) * (p.x - part.x) + (p.y - part.y) * (p.y - part.y);
  var best = <Placement>[];
  Placement? original;
  for (final turn in const [0.0, 90.0]) {
    final like = part.turnedTo(part.turn + turn);
    final beside = FreeSpace(rules, taken: [part, ...others]).place(like, math.max(0, enough), order: FillOrder.fromCorner);
    if (beside.length > best.length) (best, original) = (beside, null);
    if (best.length >= enough) break;
    if (!canMove) continue;
    for (final way in [
      if (others.isEmpty) () => _rowsInMiddle(rules, like),
      () => FreeSpace(rules, taken: others).place(like, room, order: FillOrder.fromCorner),
    ]) {
      if (best.length >= enough) break;
      final all = way();
      if (all.length - 1 <= best.length) continue;
      // The one nearest to where the part is becomes the part.
      original = all.reduce((a, b) => far(b) < far(a) ? b : a);
      best = [for (final at in all) if (!identical(at, original)) at];
    }
  }
  if (best.length > left) {
    best = ([...best]..sort((a, b) => far(a).compareTo(far(b)))).take(left).toList();
    if (best.isEmpty) original = null;
  }
  return CopiesPlan(ghosts: [for (final at in best) (at: at, fits: true)], original: original);
}

/// Even rows over the whole of an empty plate, as close as the usual gap allows.
List<Placement> _rowsInMiddle(PlateRules rules, Placement like) {
  final b = like.bounds, plate = rules.bounds;
  final stepX = b.width + kUsualGapMm, stepY = b.depth + kUsualGapMm;
  final across = ((plate.width + kUsualGapMm) / stepX + 1e-9).floor(), back = ((plate.depth + kUsualGapMm) / stepY + 1e-9).floor();
  final out = <Placement>[];
  for (var r = 0; r < back; r++) {
    for (var c = 0; c < across; c++) {
      final at = like.movedTo(plate.centre.x + (c - (across - 1) / 2) * stepX, plate.centre.y + (r - (back - 1) / 2) * stepY);
      if (out.length < kMostOnPlate && rules.fits(at)) out.add(at);
    }
  }
  return out;
}

// ------------------------------------------------------------------------------------------------ clicking into line

/// Where a dragged part goes when it is within [within] mm of being in line with something, each way on its own: its middle with the middle
/// of the plate or of another part, or one of its sides with the same side of another. [x] and [y] are where the line is, or null.
({PlatePoint at, double? x, double? y}) lineUp(Placement part, PlatePoint middle, Iterable<Placement> others, double within) {
  final own = part.bounds;
  (double, double?) best(double at, double plate, Iterable<(double, double)> lines) {
    // The plate's middle wins over a part that is as near.
    var by = plate - at, line = plate as double?;
    for (final (move, where) in lines) {
      if (move.abs() < by.abs() - 1e-9) (by, line) = (move, where);
    }
    return by.abs() <= within ? (at + by, line) : (at, null);
  }

  final (x, lineX) = best(part.x, middle.x, [
    for (final o in others) ...[(o.x - part.x, o.x), (o.bounds.minX - own.minX, o.bounds.minX), (o.bounds.maxX - own.maxX, o.bounds.maxX)],
  ]);
  final (y, lineY) = best(part.y, middle.y, [
    for (final o in others) ...[(o.y - part.y, o.y), (o.bounds.minY - own.minY, o.bounds.minY), (o.bounds.maxY - own.maxY, o.bounds.maxY)],
  ]);
  return (at: (x: x, y: y), x: lineX, y: lineY);
}

/// The largest size, against the one it has, at which the part fits somewhere on the plate and under the height limit. Null when it cannot
/// be made to fit by a size worth printing.
double? shrinkToFit(PlateRules rules, Placement at) {
  final middle = at.movedTo(rules.bounds.centre.x, rules.bounds.centre.y);
  bool fits(double by) {
    final sized = middle.sizedTo(middle.scale * by);
    return sized.foot.height <= rules.printer.heightMm && rules.nearestFit(sized) != null;
  }

  var small = 0.0, large = 1.0;
  for (var i = 0; i < 12; i++) {
    final by = (small + large) / 2;
    fits(by) ? small = by : large = by;
  }
  // A whole tenth of a percent, so that the number shown is the size.
  final scale = (at.scale * small * 1000 + 1e-6).floor() / 1000;
  return scale < kSmallestScale ? null : scale / at.scale;
}
