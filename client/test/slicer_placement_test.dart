// Where a part stands: the sums behind moving, turning, tipping and laying it flat, and whether it fits. Every shape is made up here.
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:didsa_cad_client/slicer/part_placement.dart';
import 'package:didsa_cad_client/slicer/plate_geometry.dart';
import 'package:didsa_cad_client/slicer/slicer_api.dart';
import 'package:didsa_cad_client/slicer/slicer_part.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vector_math/vector_math.dart' as vm;

import 'support/fake_slicer.dart';

PrinterDetails printer(List<List<double>> outline, {List<List<List<double>>> excluded = const [], double height = 180}) => PrinterDetails(
      id: 'p',
      maker: 'Acme',
      name: 'Acme',
      nozzleMm: 0.4,
      outline: [for (final p in outline) (x: p[0], y: p[1])],
      excluded: [for (final area in excluded) [for (final p in area) (x: p[0], y: p[1])]],
      heightMm: height,
      maxNozzleC: 250,
      maxBedC: 90,
      limitsConfirmed: true,
      qualities: const [],
      defaultQuality: '',
    );

const square = [[0.0, 0.0], [200.0, 0.0], [200.0, 200.0], [0.0, 200.0]];

Placement standing(Float32List mesh, double x, double y, {double turn = 0}) => Placement(tilt: kUpright, foot: footprintOf([mesh], kUpright), x: x, y: y, turn: turn);

/// The mesh where [at] puts it, worked out from the numbers that are sent.
List<vm.Vector3> placed(Float32List mesh, Placement at) {
  final r = at.rows;
  double row(int k, int i) => r[k] * mesh[i] + r[k + 1] * mesh[i + 1] + r[k + 2] * mesh[i + 2] + r[k + 3];
  return [for (var i = 0; i < mesh.length; i += 3) vm.Vector3(row(0, i), row(4, i), row(8, i))];
}

double lowest(Float32List mesh, Placement at) => placed(mesh, at).map((p) => p.z).reduce(math.min);
double highest(Float32List mesh, Placement at) => placed(mesh, at).map((p) => p.z).reduce(math.max);

/// Turned any way in space about x then z.
Float32List rolled(Float32List mesh, double aboutX, double aboutZ) {
  final turn = vm.Matrix4.rotationZ(aboutZ) * vm.Matrix4.rotationX(aboutX) as vm.Matrix4;
  final out = Float32List(mesh.length);
  for (var i = 0; i < mesh.length; i += 3) {
    final p = turn.transformed3(vm.Vector3(mesh[i], mesh[i + 1], mesh[i + 2]));
    out.setAll(i, [p.x, p.y, p.z]);
  }
  return out;
}

/// A profile in x and z, pushed along y from 0 to [length]. Convex, anticlockwise.
Float32List prism(List<(double, double)> profile, double length) {
  final out = <double>[];
  void tri(List<double> a, List<double> b, List<double> c) => out.addAll([...a, ...b, ...c]);
  List<double> at(int i, double y) => [profile[i % profile.length].$1, y, profile[i % profile.length].$2];
  for (var i = 0; i < profile.length; i++) {
    tri(at(i, 0), at(i + 1, 0), at(i + 1, length));
    tri(at(i, 0), at(i + 1, length), at(i, length));
    if (i > 1) {
      tri(at(0, 0), at(i, 0), at(i - 1, 0));
      tri(at(0, length), at(i - 1, length), at(i, length));
    }
  }
  return Float32List.fromList(out);
}

List<(double, double)> arc(double x, double z, double radius, double from, double to, int steps) => [
      for (var i = 0; i <= steps; i++) (x + radius * math.cos(from + (to - from) * i / steps), z + radius * math.sin(from + (to - from) * i / steps)),
    ];

LaidFlat lay(Float32List mesh, vm.Vector3 from, vm.Vector3 towards, {Turn3 tilt = kUpright}) => layFlat(() => [mesh], tilt, from, towards - from);

void main() {
  group('the outline from above', () {
    test('is the hull of every point, however they come', () {
      final random = math.Random(4);
      final points = [for (var i = 0; i < 30000; i++) (x: random.nextDouble() * 50, y: random.nextDouble() * 30)];
      final hull = convexOutline([...points, (x: 0, y: 0), (x: 50, y: 0), (x: 50, y: 30), (x: 0, y: 30), (x: 25, y: 0)]);
      expect(hull, [(x: 0.0, y: 0.0), (x: 50.0, y: 0.0), (x: 50.0, y: 30.0), (x: 0.0, y: 30.0)]);
    });

    test('a disc keeps all its corners', () {
      final disc = [for (final p in circle(40, corners: 360)) (x: p[0], y: p[1])];
      expect(convexOutline(disc.reversed), hasLength(360));
      expect(narrowestWidth(convexOutline(disc)), closeTo(80, 0.01));
    });

    test('straight sides made of thousands of points keep both their ends', () {
      final sides = [
        for (final x in [50.0, 0.0])
          for (var i = 20000; i >= 0; i--) (x: x, y: i * 0.0015),
      ];
      expect(convexOutline(sides), [(x: 0.0, y: 0.0), (x: 50.0, y: 0.0), (x: 50.0, y: 30.0), (x: 0.0, y: 30.0)]);
      expect(convexOutline(sides.reversed), hasLength(4));
    });

    test('a flat or single-point outline does not break it', () {
      expect(convexOutline([(x: 1, y: 1), (x: 1, y: 1)]), [(x: 1.0, y: 1.0)]);
      expect(narrowestWidth(convexOutline([(x: 0, y: 0), (x: 1, y: 1), (x: 2, y: 2)])), 0);
    });

    test('the same from a file in pieces as from memory', () {
      final folder = Directory.systemTemp.createTempSync('slicer-foot-');
      addTearDown(() => folder.deleteSync(recursive: true));
      final mesh = Float32List.fromList([for (var i = 0; i < 9000; i++) ...boxPositions(1, 1, 1 + i % 7, at: [i % 100, i / 100, 2])]);
      final file = File('${folder.path}/a.stl')..writeAsBytesSync(encodeSliceStl(mesh));
      final a = footprintOf([mesh], kUpright), b = footprintOf(stlPieces(file), kUpright);
      expect(stlPieces(file).length, 3);
      expect([b.low, b.high, b.outline], [a.low, a.high, a.outline]);
      expect((a.low, a.high), (2, 9));
    });
  });

  group('always on the plate', () {
    final box = boxPositions(30, 20, 10, at: [5, -7, 3]);

    test('its middle is where it is put, at any angle', () {
      for (final turn in [0.0, 15.0, 90.0, 137.5, -90.0, 720.0]) {
        final corners = placed(box, standing(box, 60, 70, turn: turn));
        final middle = corners.reduce((a, b) => a + b) / corners.length.toDouble();
        expect([middle.x, middle.y], [closeTo(60, 1e-4), closeTo(70, 1e-4)]);
        expect(corners.map((p) => p.z).reduce(math.min), 0);
      }
    });

    test('a quarter turn is exact, anticlockwise from above, and four are none', () {
      final at = standing(box, 60, 70, turn: 90);
      expect(at.rows.sublist(0, 3), [0, -1, 0]);
      expect(at.outline.map((p) => p.x).reduce(math.max), 70);
      expect(at.turnedTo(at.turn + 270).rows, standing(box, 60, 70).rows);
      expect(tidyAngle(-180), 180);
      expect(tidyAngle(540), 180);
    });

    test('after every tip from every angle: on the plate, on a side, and as tall as was said', () {
      for (final turn in [0.0, 30.0, 45.0, 90.0, 100.0, 180.0, 200.0, -90.0]) {
        for (final way in TipWay.values) {
          final from = standing(box, 100, 100, turn: turn);
          final tilt = tippedOver(from, way);
          final to = from.tipped(tilt, footprintOf([box], tilt));
          expect(lowest(box, to), closeTo(0, 1e-5));
          expect(highest(box, to), closeTo(heightTipped(from, way), 1e-5), reason: '$turn $way');
          expect([20, 30], contains(closeTo(to.foot.height, 1e-5)));
          expect((to.x, to.y, to.turn), (from.x, from.y, from.turn));
        }
      }
    });

    test('forwards brings the top to the front, sideways to the right', () {
      // The middle of the top, after tipping.
      vm.Vector3 top(TipWay way) {
        final from = standing(box, 100, 100);
        final tilt = tippedOver(from, way);
        final r = from.tipped(tilt, footprintOf([box], tilt)).rows;
        const p = [20.0, 3.0, 13.0];
        return vm.Vector3(r[0] * p[0] + r[1] * p[1] + r[2] * p[2] + r[3], r[4] * p[0] + r[5] * p[1] + r[6] * p[2] + r[7], 0);
      }

      expect((top(TipWay.forwards).x, top(TipWay.forwards).y), (100, 95));
      expect((top(TipWay.sideways).x, top(TipWay.sideways).y), (105, 100));
    });

    test('what is drawn is what is sent', () {
      final at = standing(box, 61.5, 70.25, turn: 37);
      for (var row = 0; row < 3; row++) {
        for (var column = 0; column < 4; column++) {
          expect(at.matrix.entry(row, column), closeTo(at.rows[row * 4 + column], 1e-5));
        }
      }
    });
  });

  group('does it fit', () {
    PlateProblem? check(PrinterDetails on, Float32List mesh, double x, double y, {double turn = 0}) => PlateRules(on).problem(standing(mesh, x, y, turn: turn), mesh);

    test('a square plate: up to the edge and no further', () {
      final box = boxPositions(30, 20, 10);
      expect(check(printer(square), box, 15, 10), isNull);
      expect(check(printer(square), box, 14.9, 10), PlateProblem.offPlate);
      expect(check(printer(square), box, 185, 190), isNull);
      expect(check(printer([for (final p in square.reversed) p]), box, 185, 190.1), PlateProblem.offPlate, reason: 'listed the other way round');
    });

    test('a turned part is judged by its outline, not by the box round it', () {
      // A slim diamond at 45 degrees along the edge of a round plate: its box sticks out, it does not.
      final box = boxPositions(120, 10, 5);
      final round = printer(circle(100, corners: 90));
      expect(check(round, box, 45, 45, turn: 135), isNull);
      expect(check(round, box, 45, 45, turn: 45), PlateProblem.offPlate);
      expect(check(round, box, 45, 0), PlateProblem.offPlate);
    });

    test('too tall, with the last hundredth forgiven', () {
      expect(check(printer(square, height: 50), boxPositions(10, 10, 50), 100, 100), isNull);
      expect(check(printer(square, height: 50), boxPositions(10, 10, 50.1), 100, 100), PlateProblem.tooTall);
    });

    test('an area the printer keeps clear: touching is fine, an L may go round it, a cover may not', () {
      final on = printer(square, excluded: [[[0, 0], [20, 0], [20, 30], [0, 30]]]);
      final box = boxPositions(30, 20, 10);
      expect(check(on, box, 35, 10), isNull);
      expect(check(on, box, 34.9, 10), PlateProblem.keepClear);
      final small = printer(square, excluded: [[[90, 90], [92, 90], [92, 92], [90, 92]]]);
      expect(check(small, box, 95, 95), PlateProblem.keepClear, reason: 'the whole area is under the part');
      // 60 x 60, with the front left 25 x 35 missing.
      final l = Float32List.fromList([...boxPositions(35, 60, 5, at: [25, 0, 0]), ...boxPositions(25, 25, 5, at: [0, 35, 0])]);
      expect(check(on, l, 30, 30), isNull);
      expect(check(on, l, 30, 30, turn: 90), PlateProblem.keepClear);
      expect(PlateRules(on).problem(standing(l, 30, 30, turn: 90), null), isNull, reason: 'unknown without its triangles');
    });

    test('a plate with a bite out of it', () {
      final bitten = printer([[0, 0], [80, 0], [80, 40], [120, 40], [120, 0], [200, 0], [200, 200], [0, 200]]);
      expect(check(bitten, boxPositions(30, 20, 10), 100, 60), isNull);
      expect(check(bitten, boxPositions(30, 20, 10), 100, 40), PlateProblem.offPlate);
    });
  });

  group('Fix', () {
    Placement? fixed(PrinterDetails on, Float32List mesh, double x, double y, {double turn = 0}) {
      final rules = PlateRules(on);
      final at = rules.nearestFit(standing(mesh, x, y, turn: turn));
      if (at != null) expect(rules.problem(at, mesh), isNull);
      return at;
    }

    test('slides it back on, a little in from the edge, and no further', () {
      final at = fixed(printer(square), boxPositions(30, 20, 10), -40, 90)!;
      expect([at.x, at.y, at.turn], [closeTo(17, 0.01), 90, 0]);
      final corner = fixed(printer(square), boxPositions(30, 20, 10), 260, 260)!;
      expect([corner.x, corner.y], [closeTo(183, 0.01), closeTo(188, 0.01)]);
      expect(fixed(printer(square), boxPositions(200, 20, 10), 150, 90)!.x, closeTo(100, 0.01), reason: 'just fits');
    });

    test('a round plate, at any angle', () {
      for (var turn = 0.0; turn < 180; turn += 20) {
        expect(fixed(printer(circle(100, corners: 90)), boxPositions(60, 30, 5), 90, 80, turn: turn), isNotNull);
      }
    });

    test('round an area to keep clear, and past a bite', () {
      final on = printer(square, excluded: [[[80, 0], [120, 0], [120, 200], [80, 200]]]);
      final at = fixed(on, boxPositions(30, 20, 10), 90, 100)!;
      expect([at.x, at.y], [closeTo(65, 0.2), closeTo(100, 2.1)]);
      final bitten = printer([[0, 0], [80, 0], [80, 40], [120, 40], [120, 0], [200, 0], [200, 200], [0, 200]]);
      expect(fixed(bitten, boxPositions(30, 20, 10), 100, 30), isNotNull);
    });

    test('turns it when that is the only way, and says so when there is none', () {
      final long = fixed(printer(square), boxPositions(250, 5, 5), 100, 100)!;
      expect(long.turn, 45);
      expect(fixed(printer([[0, 0], [250, 0], [250, 100], [0, 100]]), boxPositions(20, 200, 5), 100, 50)!.turn, 90);
      expect(fixed(printer(square), boxPositions(250, 250, 5), 100, 100), isNull);
    });
  });

  group('lay flat', () {
    test('every side of a box, turned any way in space', () {
      const middle = [15.0, 10.0, 5.0];
      for (final (aboutX, aboutZ) in [(0.0, 0.0), (0.4, 1.1), (2.0, -0.7), (3.0, 3.0)]) {
        final mesh = rolled(boxPositions(30, 20, 10), aboutX, aboutZ);
        final turn = vm.Matrix4.rotationZ(aboutZ) * vm.Matrix4.rotationX(aboutX) as vm.Matrix4;
        for (final (out, height) in [([1, 0, 0], 30.0), ([-1, 0, 0], 30.0), ([0, 1, 0], 20.0), ([0, -1, 0], 20.0), ([0, 0, 1], 10.0), ([0, 0, -1], 10.0)]) {
          final centre = turn.transformed3(vm.Vector3(middle[0], middle[1], middle[2]));
          final eye = turn.transformed3(vm.Vector3(middle[0] + 90.0 * out[0], middle[1] + 90.0 * out[1], middle[2] + 90.0 * out[2]));
          final laid = lay(mesh, eye, centre);
          expect(laid.problem, isNull);
          final at = Placement(tilt: laid.tilt!, foot: laid.foot!, x: 100, y: 100);
          expect(lowest(mesh, at), closeTo(0, 1e-4));
          expect(highest(mesh, at), closeTo(height, 1e-3), reason: '$out at $aboutX $aboutZ');
          // Four corners down: it lies on the face, not on an edge.
          expect(placed(mesh, at).where((p) => p.z < 0.001).toSet().length, greaterThanOrEqualTo(4));
          // And it was turned over, not inside out.
          final t = laid.tilt!;
          expect(vm.Matrix3(t[0], t[3], t[6], t[1], t[4], t[7], t[2], t[5], t[8]).determinant(), closeTo(1, 1e-5));
        }
      }
    });

    test('a file with its triangles inside out does the same', () {
      final box = boxPositions(30, 20, 10);
      final inside = Float32List.fromList([for (var i = 0; i < box.length; i += 9) ...[...box.sublist(i, i + 3), ...box.sublist(i + 6, i + 9), ...box.sublist(i + 3, i + 6)]]);
      expect(lay(inside, vm.Vector3(90, 10, 5), vm.Vector3(0, 10, 5)).foot!.height, 30);
    });

    test('a round bar: its side is refused, its end is not, however finely it is made', () {
      for (final corners in [24, 60, 400]) {
        final bar = prism(arc(0, 0, 20, 0, 2 * math.pi * (corners - 1) / corners, corners - 1), 60);
        expect(lay(bar, vm.Vector3(1, 30, 90), vm.Vector3(1, 30, 0)).problem, FaceProblem.curved, reason: '$corners');
        expect(lay(bar, vm.Vector3(1, -90, 1), vm.Vector3(1, 0, 1)).foot?.height, closeTo(60, 1e-4), reason: '$corners');
      }
    });

    test('a ball is refused', () {
      List<double> at(int i, int j) {
        final a = i * math.pi / 24, b = j * math.pi / 24;
        return [20 * math.sin(a) * math.cos(b), 20 * math.sin(a) * math.sin(b), 20 * math.cos(a)];
      }

      final ball = Float32List.fromList([
        for (var i = 0; i < 24; i++)
          for (var j = 0; j < 48; j++) ...[...at(i, j), ...at(i + 1, j), ...at(i + 1, j + 1), ...at(i, j), ...at(i + 1, j + 1), ...at(i, j + 1)],
      ]);
      expect(lay(ball, vm.Vector3(80, 5, 6), vm.Vector3(0, 0, 0)).problem, FaceProblem.curved);
    });

    test('a flat side between rounded edges, a hexagon and a shallow roof are flat', () {
      const q = math.pi / 2;
      final rounded = prism([...arc(45, 5, 5, -q, 0, 8), ...arc(45, 25, 5, 0, q, 8), ...arc(5, 25, 5, q, 2 * q, 8), ...arc(5, 5, 5, 2 * q, 3 * q, 8)], 40);
      expect(lay(rounded, vm.Vector3(25, 20, 90), vm.Vector3(25, 20, 0)).foot?.height, closeTo(30, 1e-4));
      final hexagon = prism(arc(0, 0, 10, 0, 2 * math.pi * 5 / 6, 5), 40);
      expect(lay(hexagon, vm.Vector3(60, 20, 40), vm.Vector3(0, 20, 0)).foot?.height, closeTo(20 * math.cos(math.pi / 6), 1e-4));
      final roof = prism([(0, 0), (40, 0), (40, 10), (20, 13), (0, 10)], 40);
      expect(lay(roof, vm.Vector3(10, 20, 90), vm.Vector3(10, 20, 0)).problem, isNull);
    });

    test('too narrow a face, a miss, and a floor whose rim is or is not flat', () {
      final fin = prism([(0, 0), (30, 0), (15.3, 20), (14.7, 20)], 40);
      expect(lay(fin, vm.Vector3(15, 20, 90), vm.Vector3(15, 20, 0)).problem, FaceProblem.tiny);
      expect(lay(fin, vm.Vector3(90, 20, 90), vm.Vector3(90, 20, 0)).problem, FaceProblem.missed);
      final base = boxPositions(40, 40, 5);
      final tray = Float32List.fromList([...base, ...boxPositions(4, 40, 8, at: [0, 0, 5]), ...boxPositions(4, 40, 8, at: [36, 0, 5])]);
      expect(lay(tray, vm.Vector3(20, 20, 90), vm.Vector3(20, 20, 0)).foot?.height, 13);
      final pin = Float32List.fromList([...base, ...boxPositions(0.5, 0.5, 8, at: [0, 0, 5])]);
      expect(lay(pin, vm.Vector3(20, 20, 90), vm.Vector3(20, 20, 0)).problem, FaceProblem.recessed);
    });

    test('a face already down stays exactly as it is', () {
      final box = boxPositions(30, 20, 10);
      expect(lay(box, vm.Vector3(15, 10, -50), vm.Vector3(15, 10, 0)).tilt, kUpright);
    });
  });

  test('the ring clicks every 15 degrees, across the back too', () {
    double rad(double degrees) => degrees * math.pi / 180;
    expect(ringAngle(0, rad(10), rad(16)), 0);
    expect(ringAngle(0, rad(10), rad(18)), 15);
    expect(ringAngle(37, 0, rad(4)), 45);
    expect(tidyAngle(ringAngle(0, rad(170), rad(-170))), 15 + 0.0);
  });

  test('a part is pulled into line with the middle, each way on its own', () {
    const middle = (x: 100.0, y: 100.0);
    expect(alignTo(middle, (x: 102, y: 90), 3), (at: (x: 100.0, y: 90.0), x: true, y: false));
    expect(alignTo(middle, (x: 96, y: 97.5), 3), (at: (x: 96.0, y: 100.0), x: false, y: true));
  });

  test('a ray that never comes down meets nothing', () {
    expect(rayAtHeight(vm.Ray.originDirection(vm.Vector3(0, 0, 10), vm.Vector3(1, 0, 0)), 0), isNull);
    expect(rayAtHeight(vm.Ray.originDirection(vm.Vector3(0, 0, 10), vm.Vector3(1, 0, 1)), 0), isNull);
    expect(rayAtHeight(vm.Ray.originDirection(vm.Vector3(0, 0, 10), vm.Vector3(1, 0, -1)), 4), (x: 6.0, y: 0.0));
  });
}
