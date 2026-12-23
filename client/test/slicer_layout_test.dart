// Several parts on a plate: whether two overlap, where there is room, copies, clicking into line, and size. Every shape is made up here.
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:didsa_cad_client/slicer/part_placement.dart';
import 'package:didsa_cad_client/slicer/plate_layout.dart';
import 'package:didsa_cad_client/slicer/plates.dart' show freshName;
import 'package:didsa_cad_client/slicer/slicer_api.dart';
import 'package:didsa_cad_client/slicer/slicer_format.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_slicer.dart';

PlateRules plate({List<List<double>>? outline, List<List<List<double>>> excluded = const [], double height = 180}) => PlateRules(PrinterDetails(
      id: 'p',
      maker: 'Acme',
      name: 'Acme',
      nozzleMm: 0.4,
      outline: [for (final p in outline ?? const [[0.0, 0.0], [200.0, 0.0], [200.0, 200.0], [0.0, 200.0]]) (x: p[0], y: p[1])],
      excluded: [for (final area in excluded) [for (final p in area) (x: p[0], y: p[1])]],
      heightMm: height,
      maxNozzleC: 250,
      maxBedC: 90,
      limitsConfirmed: true,
      qualities: const [],
      defaultQuality: '',
    ));

Float32List joined(List<Float32List> all) => Float32List.fromList([for (final one in all) ...one]);

/// Open to the right: two arms 40 long and 10 wide, 20 apart.
final Float32List u = joined([
  boxPositions(10, 40, 5),
  boxPositions(40, 10, 5),
  boxPositions(40, 10, 5, at: [0, 30, 0]),
]);

/// A box whose top alone has 24,200 triangles: too many for its own ground to be kept as they are.
Float32List fine(double x, double y, double z) {
  const n = 110;
  final out = <double>[...boxPositions(x, y, z)];
  for (var i = 0; i < n; i++) {
    for (var k = 0; k < n; k++) {
      final (a, b, c, d) = (x * i / n, x * (i + 1) / n, y * k / n, y * (k + 1) / n);
      out.addAll([a, c, z, b, c, z, b, d, z, a, c, z, b, d, z, a, d, z]);
    }
  }
  return Float32List.fromList(out);
}

Placement stand(Float32List mesh, double x, double y, {double turn = 0, Turn3 tilt = kUpright, double scale = 1, bool mirrored = false}) => Placement(
      tilt: tilt,
      foot: footprintOf([mesh], tilt, scale: scale, mirrored: mirrored),
      x: x,
      y: y,
      turn: turn,
      scale: scale,
      mirrored: mirrored,
    );

bool allApart(Iterable<Placement> all) {
  final list = all.toList();
  return ![for (final (i, a) in list.indexed) for (final b in list.skip(i + 1)) a.overlaps(b)].contains(true);
}

void main() {
  final box = boxPositions(30, 20, 10);

  group('overlap', () {
    test('two boxes: touching is fine, a twentieth of a millimetre is not', () {
      final a = stand(box, 100, 100);
      expect(a.overlaps(stand(box, 130, 100)), isFalse);
      expect(a.overlaps(stand(box, 129.95, 100)), isTrue);
      expect(a.overlaps(stand(box, 129.95, 120)), isFalse, reason: 'only their corners');
      expect(a.overlaps(stand(box, 100, 100)), isTrue);
      expect(a.overlaps(stand(box, 124.9, 100, turn: 90)), isTrue);
      expect(a.overlaps(stand(box, 125.1, 100, turn: 90)), isFalse);
    });

    test('a part may stand in the hollow of another, where their boxes and their hulls overlap', () {
      final open = stand(u, 100, 100), small = boxPositions(15, 15, 10);
      expect(open.overlaps(stand(small, 110, 100)), isFalse);
      expect(open.overlaps(stand(small, 110, 103)), isTrue);
      expect(stand(small, 110, 100).overlaps(open), isFalse);
      // The hollow turns with it, and is on the other side in the mirror.
      expect(stand(u, 100, 100, turn: 90).overlaps(stand(small, 100, 110)), isFalse);
      expect(stand(u, 100, 100, mirrored: true).overlaps(stand(small, 110, 100)), isTrue);
      expect(stand(u, 100, 100, mirrored: true).overlaps(stand(small, 90, 100)), isFalse);
    });

    test('one wholly inside the other overlaps, whichever is asked', () {
      final large = stand(boxPositions(100, 100, 5), 100, 100), small = stand(boxPositions(2, 2, 5), 90, 80);
      expect((large.overlaps(small), small.overlaps(large)), (true, true));
    });

    test('a detailed part is not taken for larger than it is, beside another', () {
      final mesh = fine(33.37, 20.41, 5), at = stand(mesh, 100, 100);
      expect(at.foot.ground.square, greaterThan(0));
      expect(at.overlaps(stand(mesh, 133.37, 100)), isFalse);
      expect(at.overlaps(stand(mesh, 133.3, 100)), isTrue);
      final large = stand(fine(2, 2, 2), 50, 50).sizedTo(25.4);
      expect(large.overlaps(large.movedTo(50 + 50.8 + 0.1, 50)), isFalse);
      expect((large.foot.ground.isCoarse(50.8), at.sizedTo(2).foot.ground.isCoarse(66.7)), (true, false));
    });

    test('the size on the plate counts', () {
      final a = stand(box, 100, 100), b = stand(box, 135, 100);
      expect(a.overlaps(b), isFalse);
      expect(a.sizedTo(1.5).overlaps(b), isTrue);
      expect(a.sizedTo(1.5).overlaps(b.sizedTo(0.5)), isFalse);
    });
  });

  group('size and mirror', () {
    const tilts = <Turn3>[kUpright, [1, 0, 0, 0, 0, -1, 0, 1, 0], [0.6, 0, 0.8, 0, 1, 0, -0.8, 0, 0.6]];

    /// Where the numbers that are sent put the mesh.
    (List<double>, double) box3(Float32List mesh, Placement at) {
      final r = at.rows;
      final low = [double.infinity, double.infinity, double.infinity], high = [-double.infinity, -double.infinity, -double.infinity];
      for (var i = 0; i < mesh.length; i += 3) {
        for (var k = 0; k < 3; k++) {
          final v = r[k * 4] * mesh[i] + r[k * 4 + 1] * mesh[i + 1] + r[k * 4 + 2] * mesh[i + 2] + r[k * 4 + 3];
          low[k] = math.min(low[k], v);
          high[k] = math.max(high[k], v);
        }
      }
      return ([...low, ...high], r[0] * (r[5] * r[10] - r[6] * r[9]) - r[1] * (r[4] * r[10] - r[6] * r[8]) + r[2] * (r[4] * r[9] - r[5] * r[8]));
    }

    test('whatever is done to it, it stands on the plate, in its own outline, about its middle', () {
      for (final tilt in tilts) {
        for (final turn in [0.0, 37.0]) {
          final at = stand(u, 80, 120, turn: turn, tilt: tilt);
          for (final (what, now, size) in [('sized', at.sizedTo(1.7), 1.7), ('mirrored', at.inMirror(), 1.0), ('both', at.inMirror().sizedTo(0.4), 0.4), ('back', at.sizedTo(3).inMirror().sizedTo(1).inMirror(), 1.0)]) {
            final (b, volume) = box3(u, now);
            expect(b[2], closeTo(0, 1e-5), reason: what);
            expect(b[5], closeTo(at.foot.height * size, 1e-4), reason: what);
            expect([b[0], b[1], b[3], b[4]], [for (final v in [now.bounds.minX, now.bounds.minY, now.bounds.maxX, now.bounds.maxY]) closeTo(v, 1e-4)], reason: what);
            expect(volume, closeTo((what == 'mirrored' || what == 'both' ? -1 : 1) * size * size * size, 1e-5), reason: what);
            // The same as if its footprint had been worked out from the mesh.
            final fresh = stand(u, 80, 120, turn: now.turn, tilt: now.tilt, scale: size, mirrored: now.mirrored);
            expect([for (final v in fresh.rows) v], [for (final v in now.rows) closeTo(v, 1e-4)], reason: what);
          }
        }
      }
    });

    test('a mirror image has left and right swapped, as seen from the front', () {
      final at = stand(u, 100, 100, turn: 30), other = at.inMirror();
      final mirrored = [for (final p in at.outline) (200 - p.x, p.y)]..sort((a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2.compareTo(b.$2));
      final own = [for (final p in other.outline) (p.x, p.y)]..sort((a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2.compareTo(b.$2));
      expect(own, hasLength(mirrored.length));
      for (final (i, p) in own.indexed) {
        expect((p.$1 - mirrored[i].$1).abs() + (p.$2 - mirrored[i].$2).abs(), lessThan(1e-4));
      }
    });

    test('shrink to fit: as large as goes on, in whole tenths of a percent', () {
      final rules = plate();
      final long = stand(boxPositions(400, 20, 10), 100, 100);
      final by = shrinkToFit(rules, long)!;
      expect(rules.nearestFit(long.sizedTo(by)), isNotNull);
      expect(by * 1000, closeTo((by * 1000).round(), 1e-9));
      expect(by, inInclusiveRange(0.5, 0.71), reason: 'it may be turned');
      expect(shrinkToFit(rules, stand(boxPositions(20, 20, 720), 100, 100)), 0.25);
      expect(shrinkToFit(rules, stand(boxPositions(900000, 10, 10), 100, 100)), isNull);
      // Never smaller than a size that can be asked for by hand.
      expect(shrinkToFit(rules, stand(boxPositions(19000, 10, 10), 100, 100)), isNotNull);
      expect(shrinkToFit(rules, stand(boxPositions(50000, 10, 10), 100, 100)), isNull);
    });
  });

  group('room for one more', () {
    test('beside the others, near where it was wanted, and not on them', () {
      final rules = plate(), a = stand(box, 100, 100);
      final b = FreeSpace(rules, taken: [a]).nearest(stand(box, 100, 100))!;
      expect(a.overlaps(b), isFalse);
      expect(rules.fits(b), isTrue);
      expect((b.x - 100).abs() + (b.y - 100).abs(), lessThan(25));
      // A gap is left.
      expect((b.y - 100).abs() - 20, inInclusiveRange(kUsualGapMm, kUsualGapMm + 1.1));
    });

    test('into a hollow, when that is where there is room', () {
      final rules = plate(outline: [[0, 0], [44, 0], [44, 44], [0, 44]]);
      final found = FreeSpace(rules, taken: [stand(u, 22, 22)]).nearest(stand(boxPositions(14, 14, 5), 22, 22))!;
      expect(found.overlaps(stand(u, 22, 22)), isFalse);
      expect(rules.fits(found), isTrue);
    });

    test('turned when it must be, and null when there is none', () {
      final rules = plate(outline: [[0, 0], [100, 0], [100, 60], [0, 60]]);
      final taken = [stand(boxPositions(75, 60, 5), 37.5, 30)];
      final found = FreeSpace(rules, taken: taken).nearest(stand(boxPositions(50, 18, 5), 50, 30))!;
      expect(found.turn, 90);
      expect(rules.fits(found), isTrue);
      expect(FreeSpace(rules, taken: taken).nearest(stand(boxPositions(50, 26, 5), 50, 30)), isNull);
      final beside = besidePlate(rules, stand(boxPositions(50, 26, 5), 50, 30), taken);
      expect(rules.problem(beside, null), PlateProblem.waiting);
      expect(besidePlate(rules, stand(boxPositions(50, 26, 5), 50, 30), [...taken, beside]).overlaps(beside), isFalse);
    });

    test('a round plate, and one with an area to keep clear', () {
      for (final rules in [
        plate(outline: circle(60)),
        plate(outline: [[0, 0], [100, 0], [100, 100], [0, 100]], excluded: [[[30, 30], [70, 30], [70, 70], [30, 70]]]),
      ]) {
        final middle = rules.bounds.centre, all = <Placement>[];
        while (true) {
          final next = FreeSpace(rules, taken: all).nearest(stand(boxPositions(20, 20, 5), middle.x, middle.y));
          if (next == null) break;
          all.add(next);
        }
        expect(all.length, greaterThan(7));
        expect(all.every(rules.fits), isTrue);
        expect(allApart(all), isTrue);
      }
    });
  });

  group('copies', () {
    final rules = plate();
    final at = stand(box, 100, 100);

    test('how many: near the part, and the rest on more plates', () {
      final plan = planNumber(rules, at, const [], 5, canMove: true);
      expect((plan.adds, plan.fitting, plan.elsewhere, plan.original), (5, 5, 0, null));
      expect(allApart([at, for (final g in plan.ghosts) g.at]), isTrue);
      final many = planNumber(rules, at, const [], 100, canMove: true);
      expect((many.adds, many.fitting), (100, 49));
      expect(allApart([many.original ?? at, for (final g in many.ghosts) g.at]), isTrue);
      expect(many.ghosts.every((g) => rules.fits(g.at)), isTrue);
    });

    test('how many, when only filling from the corner makes room for them: still the ones nearest to the part', () {
      double far(Placement p, Placement from) => (p.x - from.x) * (p.x - from.x) + (p.y - from.y) * (p.y - from.y);
      var tried = 0;
      for (final (w, d, x, y) in [(41.0, 27.0, 118.0, 93.0), (52.0, 33.0, 104.0, 121.0), (37.0, 58.0, 90.0, 104.0), (45.0, 45.0, 107.0, 95.0)]) {
        final part = stand(boxPositions(w, d, 5), x, y);
        final near = planNumber(rules, part, const [], 49, canMove: false).fitting;
        final byItself = FreeSpace(rules, taken: [part]).place(part, 49, order: FillOrder.nearest).length;
        for (var count = byItself + 1; count < near; count++) {
          tried++;
          final all = planFill(rules, part, const [], left: 199, canMove: false);
          final nearest = [for (final g in all.ghosts) far(g.at, part)]..sort();
          final plan = planNumber(rules, part, const [], count, canMove: false);
          expect([for (final g in plan.ghosts) far(g.at, part)]..sort(), nearest.take(count).toList());
        }
      }
      expect(tried, greaterThan(0));
    });

    test('a grid is even rows, exactly as asked; what does not fit is said', () {
      final plan = planGrid(rules, at, const [], across: 3, back: 2, gap: 7, left: 199, canMove: true);
      expect((plan.adds, plan.misfits), (5, 0));
      final xs = {at.x, for (final g in plan.ghosts) (g.at.x * 1e6).round() / 1e6}.toList()..sort();
      expect(xs, hasLength(3));
      expect((xs[1] - xs[0], xs[2] - xs[1]), (37, 37));
      final large = planGrid(rules, at, const [], across: 7, back: 1, gap: 2, left: 199, canMove: true);
      expect((large.fitting + 1 + large.misfits, large.misfits), (7, 2), reason: 'five fit with the part where it is');
      final other = stand(box, 137, 100);
      expect(planGrid(rules, at, [other], across: 3, back: 2, gap: 7, left: 199, canMove: true).misfits, greaterThan(0));
    });

    test('a grid with no gap stands as it was shown, also of a detailed part', () {
      final part = stand(fine(33.37, 20.41, 5), 100, 100);
      final plan = planGrid(rules, part, const [], across: 3, back: 3, gap: 0, left: 199, canMove: true);
      expect(plan.misfits, 0);
      expect(allApart([part, for (final g in plan.ghosts) g.at]), isTrue);
    });

    test('no more than are left of the 200', () {
      expect(planFill(rules, at, const [], left: 3, canMove: true).adds, 3);
      expect(planFill(rules, at, const [], left: 0, canMove: true).adds, 0);
      // One that has to move to make room for even one more.
      final wide = stand(boxPositions(95, 95, 5), 100, 100);
      expect(planFill(rules, wide, const [], left: 199, canMove: true).adds, 3);
      final one = planFill(rules, wide, const [], left: 1, canMove: true);
      expect((one.adds, one.original != null), (1, true));
      expect(planFill(rules, wide, const [], left: 0, canMove: true).original, isNull);
      final grid = planGrid(rules, at, const [], across: 3, back: 2, gap: 2, left: 2, canMove: true);
      expect((grid.adds, grid.misfits), (2, 3));
    });

    test('a kept part does not move for its grid', () {
      final corner = stand(box, 30, 30);
      expect(planGrid(rules, corner, const [], across: 6, back: 2, gap: 2, left: 199, canMove: true).misfits, 0);
      expect(planGrid(rules, corner, const [], across: 6, back: 2, gap: 2, left: 199, canMove: false).original, isNull);
    });

    test('fill the plate: no more than 50, round others and keep-clear areas, also on a round plate', () {
      expect(planFill(rules, at, const [], left: 199, canMove: true).adds, 49);
      final big = stand(boxPositions(60, 40, 5), 100, 100);
      final full = planFill(rules, big, const [], left: 199, canMove: true);
      expect(full.adds + 1, greaterThanOrEqualTo(12), reason: 'three rows of four');
      for (final r in [plate(outline: circle(100)), plate(outline: [[0, 0], [300, 0], [300, 200], [0, 200]], excluded: [[[0, 0], [20, 0], [20, 30], [0, 30]]])]) {
        final m = r.bounds.centre, one = big.movedTo(m.x, m.y), other = stand(boxPositions(50, 50, 5), m.x + 60, m.y);
        final plan = planFill(r, one, [other], left: 199, canMove: true);
        final all = [plan.original ?? one, other, for (final g in plan.ghosts) g.at];
        expect(plan.adds, greaterThan(1));
        expect(all.every(r.fits), isTrue);
        expect(allApart(all), isTrue);
      }
    });

    test('names that tell them apart', () {
      expect(freshName('a.stl', {}), 'a.stl');
      expect(freshName('a.stl', {'a.stl', 'a 2.stl'}), 'a 3.stl');
      expect(freshName('a 2.stl', {'a.stl', 'a 2.stl'}), 'a 3.stl');
      expect(freshName('clip', {'clip'}), 'clip 2');
    });

    test('each plate has its own file name, short enough for a small screen', () {
      expect(gcodeFileName('bracket.stl'), 'bracket.gcode');
      expect(gcodeFileName('bracket.stl', plate: 2), 'bracket-plate-2.gcode');
      final long = gcodeFileName('a very long name for a part.stl', plate: 12);
      expect(long, endsWith('-plate-12.gcode'));
    });
  });

  test('a dragged part clicks into line with the plate and with other parts', () {
    const middle = (x: 100.0, y: 100.0);
    final other = stand(boxPositions(40, 40, 5), 50, 50);
    final (:at, :x, :y) = lineUp(stand(box, 102, 61.5), middle, [other], 3);
    expect(at, (x: 100.0, y: 60.0), reason: 'the middle of the plate; and its back edge level with the other');
    expect((x, y), (100.0, 70.0));
    final free = lineUp(stand(box, 110, 120), middle, [other], 3);
    expect((free.at, free.x, free.y), ((x: 110.0, y: 120.0), null, null));
    final sides = lineUp(stand(box, 46, 140), middle, [other], 3);
    expect((sides.at.x, sides.x), (45.0, 30.0), reason: 'its left side in line with the other');
  });
}
