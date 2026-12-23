// The layer preview's reading of a print file, and what is chosen to be drawn. The screen is in slicer_layers_screen_test.dart.
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:didsa_cad_client/slicer/gcode_layers.dart';
import 'package:didsa_cad_client/slicer/layer_view.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/made_up_gcode.dart';

GcodeLayers _read(String text, {int? piece, int mostPoints = kMostPoints}) {
  final reader = GcodeReader(mostPoints: mostPoints);
  final bytes = utf8.encode(text);
  if (piece == null) {
    reader.add(Uint8List.fromList(bytes));
  } else {
    for (var i = 0; i < bytes.length; i += piece) {
      reader.add(Uint8List.fromList(bytes.sublist(i, math.min(i + piece, bytes.length))));
    }
  }
  return reader.finish();
}

/// The runs of one layer: their kind and their points in mm.
List<(LineKind, List<(double, double)>)> _runs(GcodeLayers data, int layer) => [
      for (var r = data.firstRun[layer]; r < data.firstRun[layer + 1]; r++)
        (
          LineKind.values[data.runKind[r]],
          [for (var p = data.runStart[r]; p < data.runStart[r + 1]; p++) (data.points[2 * p] * kPointStepMm, data.points[2 * p + 1] * kPointStepMm)],
        ),
    ];

List<(LineKind, List<(double, double)>)> _printed(GcodeLayers data, int layer) => _runs(data, layer).where((r) => r.$1 != LineKind.travel).toList();

/// From left to right, front to back, of one kind over all layers.
({double x0, double x1, double y0, double y1}) _box(GcodeLayers data, LineKind kind) {
  final all = [for (var i = 0; i < data.layers; i++) for (final run in _runs(data, i)) if (run.$1 == kind) ...run.$2];
  return (
    x0: all.map((p) => p.$1).reduce(math.min),
    x1: all.map((p) => p.$1).reduce(math.max),
    y0: all.map((p) => p.$2).reduce(math.min),
    y1: all.map((p) => p.$2).reduce(math.max),
  );
}

void main() {
  group("a print shaped like the bracket", () {
    final data = _read(madeUpBracket());

    test('its layers, height and outline', () {
      expect(data.layers, 200);
      expect(data.z.first, closeTo(0.2, 1e-5));
      expect(data.z.last, closeTo(40, 1e-4));
      final box = _box(data, LineKind.outerWall);
      expect([box.x0, box.x1, box.y0, box.y1].map((v) => v.toStringAsFixed(2)), ['70.20', '129.80', '80.20', '119.80']);
      expect(data.unreadable, 0);
      expect(data.thinned, isFalse);
    });

    test('supports are a kind of their own, on their own layers', () {
      expect(data.kinds, containsAll([LineKind.outerWall, LineKind.innerWall, LineKind.infill, LineKind.support, LineKind.travel]));
      expect(_printed(data, 0).map((r) => r.$1), isNot(contains(LineKind.support)));
      expect(_printed(data, 50).map((r) => r.$1), contains(LineKind.support));
      expect(_printed(data, 150).map((r) => r.$1), isNot(contains(LineKind.support)));
      expect(_box(data, LineKind.support).x0, closeTo(135, 0.03));
    });

    test("the printer's start code is with the first layer, and what it lays down is nobody's wall", () {
      final first = _printed(data, 0).first;
      expect(first.$1, LineKind.other);
      expect(first.$2, [(10.0, 20.0), (10.0, 145.0)]);
    });

    test('a wall is one line, and a move that lays nothing is travel', () {
      final wall = _printed(data, 1).firstWhere((r) => r.$1 == LineKind.outerWall);
      expect(wall.$2, hasLength(5));
      expect(_runs(data, 1).where((r) => r.$1 == LineKind.travel), isNotEmpty);
      expect(_printed(data, 199).every((r) => r.$2.every((p) => p.$1 > 5)), isTrue, reason: 'the end code’s move home prints nothing');
    });

    test('the same in pieces of any size', () {
      for (final piece in [1, 7, 4096, 65536]) {
        final other = _read(madeUpBracket(layers: 12), piece: piece), whole = _read(madeUpBracket(layers: 12));
        expect(other.layers, whole.layers, reason: '$piece');
        expect(other.points, whole.points, reason: '$piece');
        expect(other.runKind, whole.runKind, reason: '$piece');
        expect(other.firstRun, whole.firstRun, reason: '$piece');
      }
    });
  });

  test("a Bambu printer's words", () {
    final data = _read('M83\n; CHANGE_LAYER\n; Z_HEIGHT: 0.2\n; LAYER_HEIGHT: 0.2\nG1 X0 Y0\n; FEATURE: Outer wall\nG1 X10 Y0 E1\n'
        '; CHANGE_LAYER\n; Z_HEIGHT: 0.4\n; FEATURE: Support interface\nG1 X10 Y10 E1\n');
    expect(data.layers, 2);
    expect(data.z.map((z) => z.toStringAsFixed(1)), ['0.2', '0.4']);
    expect([_printed(data, 0).single.$1, _printed(data, 1).single.$1], [LineKind.outerWall, LineKind.support]);
  });

  group('arcs', () {
    /// The line of the one arc after going to (20, 10).
    List<(double, double)> arc(String command) => _printed(_read('M83\nG1 X0 Y0\nG1 X20 Y10\n;TYPE:Outer wall\n$command\n'), 0).single.$2;

    void expectOnCircle(List<(double, double)> points, {required double cx, required double cy, required double r}) {
      for (final p in points) {
        expect(math.sqrt(math.pow(p.$1 - cx, 2) + math.pow(p.$2 - cy, 2)), closeTo(r, 0.05));
      }
    }

    test('anticlockwise and clockwise go their own ways round', () {
      final left = arc('G3 X10 Y20 I-10 J0 E1'), right = arc('G2 X10 Y20 I-10 J0 E1');
      expect(left.first, (20.0, 10.0));
      expect(left.last, (10.0, 20.0));
      expectOnCircle(left, cx: 10, cy: 10, r: 10);
      expectOnCircle(right, cx: 10, cy: 10, r: 10);
      // A quarter one way, three quarters the other.
      expect(left.every((p) => p.$1 >= 9.9 && p.$2 >= 9.9), isTrue);
      expect(right.any((p) => p.$2 < 1), isTrue);
      expect(right.any((p) => p.$1 < 1), isTrue);
      expect(right.length, greaterThan(left.length * 2));
    });

    test('back to where it began is a whole circle', () {
      final round = arc('G2 X20 Y10 I-10 J0 E1');
      expectOnCircle(round, cx: 10, cy: 10, r: 10);
      expect(round.map((p) => p.$1).reduce(math.min), closeTo(0, 0.05));
      expect(round.length, greaterThan(30));
    });

    test('given by its radius', () {
      final points = arc('G3 X10 Y20 R10 E1');
      expectOnCircle(points, cx: 10, cy: 10, r: 10);
      expect(points.last, (10.0, 20.0));
    });

    test('one with no centre is a straight line', () {
      expect(arc('G2 X10 Y20 E1'), [(20.0, 10.0), (10.0, 20.0)]);
    });
  });

  group('the extruder', () {
    const moves = ['G1 X10 Y0', 'G1 X10 Y10', 'G1 X0 Y10'];
    List<List<(double, double)>> lines(String text) => [for (final run in _printed(_read(text), 0)) run.$2];

    test('counting on, and each move by itself, come out the same', () {
      final relative = lines('M83\nG1 X0 Y0\n${moves[0]} E1\n${moves[1]} E1\nG1 E-1\n${moves[2]} E1\n');
      final absolute = lines('M82\nG92 E0\nG1 X0 Y0\n${moves[0]} E1\n${moves[1]} E2\nG1 E1\n${moves[2]} E2\n');
      expect(relative, absolute);
      expect(relative.expand((l) => l), contains((0.0, 10.0)));
    });

    test('a count set back to nothing goes on printing', () {
      expect(lines('M82\nG1 X0 Y0\n${moves[0]} E5\nG92 E0\n${moves[1]} E1\n').single, hasLength(3));
    });

    test('pulled back while moving is travel', () {
      final data = _read('M83\nG1 X0 Y0\nG1 X10 Y0 E1\nG1 X12 Y0 E-.5\n');
      expect(_runs(data, 0).map((r) => r.$1), [LineKind.other, LineKind.travel]);
    });
  });

  test('once the file has said how it counts the extruder, a lift in between does not change it', () {
    // As a layer change of a Klipper printer's own may: no M83 after its G90.
    final data = _read('M83\n;LAYER_CHANGE\nG1 X0 Y0 Z0.2\n;TYPE:Outer wall\nG1 X10 E.5\nG91\nG1 Z1\nG90\nG1 X10 Y10 E.5\nG1 X0 E.5\n');
    expect(_printed(data, 0).expand((r) => r.$2), contains((0.0, 10.0)));
    expect(_runs(data, 0).where((r) => r.$1 == LineKind.travel), isEmpty);
  });

  test('either of G91 and M83 makes the extruder count by itself, as on Klipper', () {
    // Counting on, then a lift and a move with G91: what it gives is so much more, not the new count.
    final data = _read('M82\n;LAYER_CHANGE\nG92 E0\nG1 X0 Y0\n;TYPE:Outer wall\nG1 X10 E500\nG91\nG1 X10 E10\nG90\nG1 X30 E520\n');
    expect(_runs(data, 0).map((r) => r.$1), [LineKind.outerWall]);
    expect(_printed(data, 0).single.$2.map((p) => p.$1.round()), [0, 10, 20, 30]);
  });

  test('moves that count from where the printer is, inches, and home', () {
    final data = _read('M83\nG90\nG1 X10 Y10\nG91\nM83\n;TYPE:Outer wall\nG1 X5 E1\nG90\nM83\nG20\nG1 X1 Y1 E1\nG21\nG28 X\nG1 X40\nG1 X50 E1\n');
    final lines = [for (final run in _printed(data, 0)) [for (final p in run.$2) ((p.$1 * 100).round() / 100, (p.$2 * 100).round() / 100)]];
    // Across 0,0 nothing is drawn after homing: the next line begins where the printer is next sent.
    expect(lines, [
      [(10.0, 10.0), (15.0, 10.0), (25.4, 25.4)],
      [(40.0, 25.4), (50.0, 25.4)],
    ]);
  });

  group('a file with no layer marks', () {
    test('has a layer for each height it prints at, and a hop is none', () {
      final data = _read('M83\nG28\nG1 X0 Y0 Z0.2\nG1 X10 E1\nG1 Z1 F9000\nG1 X0 Y5\nG1 Z0.4\nG1 X10 E1\nG1 X0 E1\n');
      expect(data.layers, 2);
      expect(data.z.map((z) => z.toStringAsFixed(1)), ['0.2', '0.4']);
      expect(_printed(data, 1).single.$2, hasLength(3));
    });

    test('a spiral, rising all the while, is cut into layers and not one for every move', () {
      final text = StringBuffer('M83\nG1 X0 Y0 Z0.2\n');
      for (var i = 0; i < 2000; i++) {
        text.writeln('G1 X${i % 2 * 10} Z${(0.2 + i * 0.001).toStringAsFixed(3)} E.1');
      }
      final data = _read(text.toString());
      expect(data.layers, inInclusiveRange(30, 55));
    });
  });

  group('what cannot be read', () {
    test('is skipped and counted, and the rest is drawn', () {
      final data = _read('M83\nG1 X0 Y0\n;TYPE:Outer wall\nG1 X1.2.3 Y0 E1\nG1 Xabc E1\n\x01\x02 rubbish\n123\nG1 X{next} E1\nG1 X10 Y0 E1\n'
          'EXCLUDE_OBJECT_START NAME=part\nSTART_PRINT BED=60\nM117 Hello X\nG29.1 whatever\nGET_POSITION\n');
      expect(data.unreadable, 5);
      expect(_printed(data, 0).single.$2, [(0.0, 0.0), (10.0, 0.0)]);
    });

    test('a file cut off in the middle gives what there is', () {
      final whole = madeUpBracket(layers: 20);
      for (final cut in [whole.length ~/ 3, whole.length ~/ 2, whole.length - 3]) {
        final data = _read(whole.substring(0, cut));
        expect(data.layers, inInclusiveRange(1, 20));
        expect(data.unreadable, lessThan(2));
      }
      expect(_read('M83\nG1 X0 Y0\nG1 X5 E1\nG1 X10 Y').unreadable, 1);
    });

    test('a very long line of the settings at the end is not held, or counted', () {
      final long = '; machine_start_gcode = ${'G28;' * 5000}';
      for (final piece in [null, 1000]) {
        final data = _read('M83\nG1 X0 Y0\nG1 X5 E1\n$long\nG1 X10 E1\n', piece: piece);
        expect(data.unreadable, 0);
        expect(_printed(data, 0).single.$2.last, (10.0, 0.0));
      }
    });

    test('nothing at all, and nothing printed, is no layers', () {
      expect(_read('').layers, 0);
      expect(_read('; made up\nG28\n').layers, 0);
      expect(_read('\n\n\n').layers, 0);
    });

    test('lines ending as on Windows, numbers in front, a checksum behind', () {
      final data = _read('M83\r\nN1 G1 X0 Y0*55\r\nN2 g1 x10 y0 e1*12\r\n');
      expect(data.unreadable, 0);
      expect(_printed(data, 0).single.$2, [(0.0, 0.0), (10.0, 0.0)]);
    });
  });

  group('a big file is thinned to fit', () {
    final text = madeUpRings(layers: 30, corners: 400);
    final whole = _read(text);

    test('within the limit, with every layer and the shape kept', () {
      expect(whole.points.length ~/ 2, greaterThan(12000));
      for (final most in [8000, 3000, 1000]) {
        final data = _read(text, mostPoints: most);
        expect(data.points.length ~/ 2, lessThanOrEqualTo(most), reason: '$most');
        expect(data.thinned, isTrue);
        expect(data.layers, 30);
        final box = _box(data, LineKind.outerWall);
        expect(box.x1 - box.x0, closeTo(80, 2), reason: '$most');
        expect(box.y1 - box.y0, closeTo(80, 2), reason: '$most');
        // The index still holds together.
        expect(data.runStart.last, data.points.length ~/ 2);
        for (var i = 0; i < data.layers; i++) {
          expect(data.firstRun[i + 1], greaterThanOrEqualTo(data.firstRun[i]));
        }
        for (var r = 0; r < data.runs; r++) {
          expect(data.runStart[r + 1] - data.runStart[r], greaterThanOrEqualTo(1));
        }
      }
    });

    test('a little too big: only the points are further apart, and no line is lost', () {
      final data = _read(text, mostPoints: whole.points.length ~/ 2 - 1);
      expect(data.runs, whole.runs);
      expect(data.points.length, lessThan(whole.points.length));
    });

    test('a line left out does not take the layers after it with it', () {
      // A spiral: each layer goes on from where the one before ended.
      final text = StringBuffer('M83\nG1 X0 Y0\n');
      for (var i = 0; i < 4000; i++) {
        text.writeln(';LAYER_CHANGE\n;TYPE:Outer wall\nG1 X${i.isEven ? 100 : 0} Y0 E1');
      }
      final data = _read(text.toString(), mostPoints: 1000);
      expect(data.layers, 4000);
      expect(data.firstRun[4000] - data.firstRun[3900], greaterThan(0));
    });

    test('one line longer than the limit, and a limit of almost nothing, still come to an end', () {
      expect(_read(madeUpRings(layers: 1, corners: 20000, radius: 90), mostPoints: 100).points.length ~/ 2, lessThanOrEqualTo(100));
      expect(_read(text, mostPoints: 4).layers, 30);
    });
  });

  test('read from disk, in an isolate of its own', () async {
    final folder = Directory.systemTemp.createTempSync('layers-');
    addTearDown(() => folder.deleteSync(recursive: true));
    final file = File('${folder.path}/a.gcode')..writeAsStringSync(madeUpBracket());
    expect(file.lengthSync(), greaterThan(65536), reason: 'more than one piece of it');
    final data = await readGcodeFile(file.path);
    expect(data.layers, 200);
    expect(data.points, _read(madeUpBracket()).points);
  });

  group('what is shown', () {
    test('a very dense layer is thinned by what is drawn of it, its outer walls last of all', () {
      final data = _read(madeUpBracket(layers: 4));
      final all = LineKind.values.toSet(), printed = all.difference({LineKind.travel});
      expect(thinningOf(data, 2, all), (outer: 1, others: 1, apart: 0.0));
      var walls = 0, rest = 0;
      for (var r = data.firstRun[2]; r < data.firstRun[3]; r++) {
        final lines = data.runStart[r + 1] - data.runStart[r] - 1, kind = LineKind.values[data.runKind[r]];
        if (kind == LineKind.outerWall) {
          walls += lines;
        } else if (kind != LineKind.travel) {
          rest += lines;
        }
      }
      expect(thinningOf(data, 2, printed, most: walls + rest).others, 1);
      // Room for the walls and half the rest.
      final half = thinningOf(data, 2, printed, most: walls + (rest + 1) ~/ 2);
      expect((half.outer, half.others), (1, 2));
      expect(half.apart, greaterThan(1));
      expect(thinningOf(data, 2, all, most: walls + rest).apart, greaterThan(1), reason: 'travel is drawn too');
      expect(thinningOf(data, 2, printed, most: 1).outer, walls, reason: 'walls alone over the limit are thinned too');
    });

    test('the top layer at first, then any, never outside the print', () {
      final view = LayerView('job')..ready(_read(madeUpBracket(layers: 30)));
      var told = 0;
      view.addListener(() => told++);
      expect(view.layer, 29);
      view.step(1);
      expect(told, 0);
      view.step(-1);
      expect(view.layer, 28);
      view.show(-5);
      expect(view.layer, 0);
      view.show(500);
      expect(view.layer, 29);
      expect(view.travel, isFalse);
      view.showTravel(true);
      expect(told, 4);
      expect(view.kinds, [LineKind.outerWall, LineKind.innerWall, LineKind.infill, LineKind.support, LineKind.other]);
    });

    test('a file with no layers says so', () {
      final view = LayerView('job')..ready(_read('; nothing'));
      expect(view.data, isNull);
      expect(view.problem, isNotNull);
    });

    test('below: all the layers when they are few, spread out when many, and always the one just below', () {
      final view = LayerView('job')..ready(_read(madeUpBracket(layers: 450)));
      view.show(5);
      expect(view.under().layers, [0, 1, 2, 3, 4]);
      view.show(449);
      final under = view.under();
      expect(under.every, 5);
      expect(under.layers.length, lessThanOrEqualTo(kMostLayersBelow + 1));
      expect(under.layers.first, 0);
      expect(under.layers.last, 448);
      expect(under.apart, 0);
      expect(view.under(most: 100).apart, greaterThan(1), reason: 'too many lines: their points are thinned on the screen');
    });
  });
}
