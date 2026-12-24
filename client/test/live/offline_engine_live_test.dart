// The offline slicer from the parts to the checked file, with the engine in a headless Chromium.
//
//   DIDSA_LIVE_OFFLINE=1 DIDSA_PLAYWRIGHT=<folder with node_modules/playwright> flutter test test/live/offline_engine_live_test.dart
//
// DIDSA_KEEP=<folder> keeps the files it makes.
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:didsa_cad_client/slicer/offline/offline_engine.dart';
import 'package:didsa_cad_client/slicer/offline/offline_profiles.dart';
import 'package:didsa_cad_client/slicer/offline/offline_slicer.dart';
import 'package:didsa_cad_client/slicer/slice_runner.dart' show SliceStopped;
import 'package:didsa_cad_client/slicer/slicer_api.dart';
import 'package:didsa_cad_client/slicer/part_placement.dart' show stlPieces;
import 'package:flutter_test/flutter_test.dart';

import '../slicer_offline_read.dart';
import '../slicer_offline_shapes.dart';
import 'offline_chromium.dart';

final bool _on = Platform.environment['DIDSA_LIVE_OFFLINE'] != null;

Matcher fails(String code, [String? field]) => throwsA(isA<SlicerApiException>().having((e) => e.code, 'code', code).having((e) => e.field, 'field', field ?? anything));

/// The area of a closed mesh at a height.
double _across(List<double> corners, double z) {
  var area = 0.0;
  for (var t = 0; t < corners.length; t += 9) {
    final cut = <(double, double)>[];
    // Up through the plane, then down: the two in that order go round the solid the same way for every triangle.
    for (final up in [true, false]) {
      for (var i = 0; i < 9; i += 3) {
        final a = t + i, b = t + (i + 3) % 9, za = corners[a + 2] - z, zb = corners[b + 2] - z;
        if (up ? za < 0 && zb >= 0 : za >= 0 && zb < 0) {
          final part = za / (za - zb);
          cut.add((corners[a] + part * (corners[b] - corners[a]), corners[a + 1] + part * (corners[b + 1] - corners[a + 1])));
        }
      }
    }
    if (cut case [final p, final q]) area += (p.$1 * q.$2 - q.$1 * p.$2) / 2;
  }
  return area.abs();
}

void main() {
  if (!_on) {
    test('the offline engine in Chromium', () {}, skip: 'DIDSA_LIVE_OFFLINE is not set');
    return;
  }
  late Chromium browser;
  late Directory folder;
  setUpAll(() async {
    browser = await Chromium.start();
    folder = Directory.systemTemp.createTempSync('offline');
  });
  tearDownAll(() async {
    await browser.stop();
    folder.deleteSync(recursive: true);
  });

  OfflineSlicer slicer({Duration limit = const Duration(minutes: 5), String Function(String engine)? changed}) => OfflineSlicer(
      engine: OfflineEngine(
          page: browser.page,
          asset: (name) async {
            final text = await File(name).readAsString();
            return name.endsWith('.js') ? changed?.call(text) ?? text : text;
          },
          timeLimit: limit));

  var made = 0;
  File stl(Shape shape) => File('${folder.path}/model-${made++}.stl')..writeAsBytesSync(shape.stl);

  Future<OfflineSlice> slice(
    Object model, {
    List<(Shape, double)> beside = const [],
    String Function(String engine)? changed,
    Map<String, Object> settings = const {},
    List<double> at = const [1, 0, 0, 110, 0, 1, 0, 110, 0, 0, 1, 0],
    String quality = 'offline-standard',
    Filament? filament,
    EngineRun? run,
    Duration limit = const Duration(minutes: 5),
  }) =>
      slicer(limit: limit, changed: changed).slice(
        run ?? EngineRun(),
        printer: offlinePrinter(kOfflineEnder)!,
        filament: filament ?? kOfflineFilaments.first,
        quality: quality,
        settings: settings,
        parts: [
          (stl: model is File ? model : stl(model as Shape), matrix: at),
          for (final (shape, x) in beside) (stl: stl(shape), matrix: [1, 0, 0, x, 0, 1, 0, 110, 0, 0, 1, 0]),
        ],
        folder: folder,
      );

  Future<PrintedFile> printed(Object model, {Map<String, Object> settings = const {}, String quality = 'offline-standard'}) async =>
      PrintedFile((await slice(model, settings: settings, quality: quality)).file);

  test('the bracket, with and without supports', () async {
    for (final supports in ['off', 'on']) {
      final watch = Stopwatch()..start();
      final out = await slice(File('../backend/tests/data/slicer/bracket.stl'), settings: {'supports': supports});
      final r = out.result;
      // ignore: avoid_print
      print('bracket, supports $supports: ${r.grams.toStringAsFixed(1)} g, ${(r.seconds / 60).toStringAsFixed(0)} min, ${r.layers} layers, ${r.gcodeBytes} bytes, ${watch.elapsedMilliseconds} ms');
      if (Platform.environment['DIDSA_KEEP'] case final keep?) out.file.copySync('$keep/bracket-$supports.gcode');
      expect(r.layers, 200);
      expect(r.supportsNeeded, supports == 'off');
      // OrcaSlicer 2.4.2, same part, own profile: 15.2 and 19.3 g.
      expect(r.grams, closeTo(supports == 'off' ? 15.2 : 19.3, 2.2));
      final file = PrintedFile(out.file);
      expect(file.of('Support').isNotEmpty, supports == 'on');
      final edges = file.edges(file.of('Outer wall'));
      // The middle of the outermost line is half a line inside.
      expect([edges.left, edges.front, edges.right, edges.back], [closeTo(80.2, 0.01), closeTo(90.2, 0.01), closeTo(139.8, 0.01), closeTo(129.8, 0.01)]);
    }
  });

  test('a solid layer gets the plastic it has room for, at three heights', () async {
    for (final quality in ['offline-fine', 'offline-standard', 'offline-draft']) {
      final height = offlinePrinter(kOfflineEnder)!.qualities.singleWhere((q) => q.id == quality).layerHeightMm;
      final file = await printed(box(40, 30, 5), quality: quality);
      for (final layer in [1, 2, file.layers - 2, file.layers - 1]) {
        final part = file.mm3(file.on(layer)) / (40 * 30 * height);
        // ignore: avoid_print
        print('$quality, layer $layer: ${(part * 100).toStringAsFixed(1)}% of a full layer');
        expect(part, closeTo(1, 0.02), reason: '$quality, layer $layer');
      }
    }
  });

  test('ten random solids', () async {
    for (final (name, shape) in randomSolids()) {
      final out = await slice(shape, settings: {'infill_percent': 100, 'supports': name.startsWith('lip') || name.startsWith('dome') ? 'on' : 'off'});
      final file = PrintedFile(out.file);
      final body = file.mm3(file.printed.where((l) => l.type != 'Support' && l.type != 'Brim'));
      // ignore: avoid_print
      // ignore: avoid_print
      print('$name: ${out.result.layers} layers, ${(body / shape.volume * 100).toStringAsFixed(1)}% of its volume');
      expect(body / shape.volume, closeTo(1, 0.06), reason: name);
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  // Several solids as one object, as the server joined them (`backend/tests/test_slicer_join.py` has the shapes, and `table` is an assembly of
  // four parts that touch). Solid all through: too little plastic in a layer is something left hollow, too much is something printed twice.
  // How many outlines there are at 5 mm tells whether what must be apart is.
  const joined = {'a-face': 1, 'an-edge-on-a-base': 2, 'overlapping': 1, 'one-inside': 1, 'pin-no-room': 1, 'pin-0.2-of-room': 3, 'table': 1};
  for (final MapEntry(key: name, value: outlines) in joined.entries) {
    test('several solids as one object: $name', () async {
      final model = File('../backend/tests/data/slicer/joined/$name.stl'), corners = stlPieces(model).expand((p) => p).toList();
      final low = [for (var i = 2; i < corners.length; i += 3) corners[i]].reduce(math.min), high = [for (var i = 2; i < corners.length; i += 3) corners[i]].reduce(math.max);
      final out = await slice(model, settings: {'infill_percent': 100, 'walls': 1, 'supports': 'off', 'bed_grip': 'off'}, at: [1, 0, 0, 90, 0, 1, 0, 90, 0, 0, 1, -low]);
      final file = PrintedFile(out.file);
      expect(file.layers, ((high - low) / 0.2).round());
      var sum = 0.0, all = 0.0, worst = 0.0;
      for (var layer = 0; layer < file.layers; layer++) {
        final wanted = _across(corners, low + layer * 0.2 + 0.1) * 0.2, came = file.mm3(file.on(layer).where((l) => l.type != 'Skirt'));
        sum += came;
        all += wanted;
        worst = math.max(worst, (came / wanted - 1).abs());
      }
      final walls = file.on(24).where((l) => l.type == 'Outer wall').toList();
      final loops = [for (final (i, l) in walls.indexed) if (i == 0 || (l.x0 - walls[i - 1].x1).abs() > 1e-6 || (l.y0 - walls[i - 1].y1).abs() > 1e-6) l].length;
      // ignore: avoid_print
      print('$name: ${file.layers} layers, ${(sum / all * 100).toStringAsFixed(1)}% of its volume, a layer is off by at most ${(worst * 100).toStringAsFixed(1)}%, $loops outlines');
      expect(sum / all, closeTo(1, 0.03));
      expect(worst, lessThan(0.08));
      expect(loops, outlines);
    });
  }

  test('a gap is left as wide as it is in the design, however narrow', () async {
    final piece = box(10, 10, 3);
    for (final gap in [0.05, 0.2]) {
      final file = await printed(piece.moved(-5 - gap / 2, 0).and(piece.moved(5 + gap / 2, 0)), settings: const {'supports': 'off', 'bed_grip': 'off'});
      final walls = file.on(8).where((l) => l.type == 'Outer wall');
      // Each piece has its own wall along the gap, half a line in from its edge.
      final left = walls.where((l) => l.x0 < 110), right = walls.where((l) => l.x0 > 110);
      expect(file.edges(left).right, closeTo(110 - gap / 2 - 0.2, 0.02), reason: '$gap');
      expect(file.edges(right).left, closeTo(110 + gap / 2 + 0.2, 0.02), reason: '$gap');
      expect(walls.where((l) => (l.x0 - 110) * (l.x1 - 110) < 0), isEmpty, reason: '$gap');
    }
  });

  test('300,000 triangles', () async {
    final shape = dome(40, n: 500, rings: 300);
    expect(shape.triangles, greaterThan(300000));
    final watch = Stopwatch()..start();
    final out = await slice(shape);
    // ignore: avoid_print
    print('${shape.triangles} triangles: ${watch.elapsedMilliseconds} ms, ${out.result.layers} layers');
  }, timeout: const Timeout(Duration(minutes: 5)));

  test('a mesh with holes is refused, and the engine never sees it', () async {
    final open = box(20, 20, 20)..corners.removeRange(0, 3);
    await expectLater(slice(open), throwsA(isA<SlicerApiException>().having((e) => e.code, 'code', 'mesh_open').having((e) => e.field, 'field', 'items[0]')));
  });

  test('cancel stops it at once, and closes the page', () async {
    final started = Completer<void>();
    final run = EngineRun(onProgress: (_) => started.isCompleted ? null : started.complete());
    final work = slice(dome(40, n: 500, rings: 300), run: run);
    final ended = expectLater(work, throwsA(isA<SliceStopped>()));
    await started.future;
    final watch = Stopwatch()..start();
    run.stop();
    await ended;
    expect(watch.elapsedMilliseconds, lessThan(500));
    await browser.allClosed().timeout(const Duration(seconds: 5));
  });

  test('the time limit stops it', () async {
    await expectLater(slice(dome(40, n: 500, rings: 300), limit: const Duration(milliseconds: 300)), throwsA(isA<SlicerApiException>().having((e) => e.code, 'code', 'timed_out')));
    await browser.allClosed().timeout(const Duration(seconds: 5));
  });

  group('each setting does what it says:', () {
    final block = box(30, 30, 6);

    test('heights and solid layers', () async {
      final file = await printed(block, settings: {'layer_height_mm': 0.15, 'first_layer_height_mm': 0.3, 'top_layers': 2, 'bottom_layers': 5});
      expect(file.on(0).first.z, 0.3);
      // It rounds the middle of a layer to 0.01.
      expect(file.on(1).first.z, closeTo(0.45, 0.006));
      expect(file.layers, 39);
      bool open(int layer) => file.on(layer).any((l) => l.type == 'Sparse infill');
      expect([for (var i = 0; i < file.layers; i++) if (!open(i)) i], [0, 1, 2, 3, 4, 37, 38]);
    });

    test('walls', () async {
      final one = await printed(block, settings: {'walls': 1}), four = await printed(block, settings: {'walls': 4});
      expect(four.mm3(four.of('Outer wall').where((l) => l.layer == 10)) / one.mm3(one.of('Outer wall').where((l) => l.layer == 10)), closeTo(4, 0.25));
      // Where the outermost line of a layer comes, counting from its first.
      double at(PrintedFile f) {
        final walls = f.on(10).where((l) => l.type == 'Outer wall').toList();
        return walls.indexWhere((l) => l.x1 > 124.75) / walls.length;
      }

      expect(at(await printed(block, settings: {'wall_order': 'inner_first'})), greaterThan(0.5));
      expect(at(await printed(block, settings: {'wall_order': 'outer_first'})), lessThan(0.3));
    });

    test('infill', () async {
      final wide = box(60, 60, 6);
      for (final pattern in ['grid', 'cubic', 'honeycomb', 'triangles', 'lines']) {
        for (final percent in [10, 50]) {
          final file = await printed(wide, settings: {'infill_pattern': pattern, 'infill_percent': percent});
          final part = file.mm3(file.of('Sparse infill').where((l) => l.layer > 6 && l.layer < 22)) / (57.6 * 57.6 * 0.2 * 15) * 100;
          // ignore: avoid_print
          print('$pattern at $percent%: ${part.toStringAsFixed(1)}%');
          expect(part, closeTo(percent, 1.5), reason: pattern);
        }
      }
      final none = await printed(block, settings: {'infill_percent': 0});
      expect(none.of('Sparse infill'), isEmpty);
      double reach(PrintedFile f) => f.edges(f.of('Sparse infill')).right;
      expect(reach(await printed(block, settings: {'infill_overlap_percent': 60})) - reach(await printed(block, settings: {'infill_overlap_percent': 0})), greaterThan(0.1));
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('speeds', () async {
      final file = await printed(block, settings: {'speed_mm_s': 48, 'outer_wall_speed_mm_s': 22, 'first_layer_speed_mm_s': 13, 'travel_speed_mm_s': 90, 'layer_time_s': 0});
      expect({for (final l in file.on(0)) l.speed}, {13});
      expect({for (final l in file.on(10)) if (l.type == 'Sparse infill') l.speed}, {48});
      expect({for (final l in file.on(10)) if (l.type == 'Outer wall') l.speed}, {48, 22});
      expect({for (final l in file.on(10)) if (l.type == 'Outer wall' && l.x0 > 124.7 && l.x1 > 124.7) l.speed}, {22});
      expect({for (final l in file.travels.where((l) => l.layer == 10)) l.speed}, {90});
      final small = box(8, 8, 6);
      final quick = await slice(small, settings: {'layer_time_s': 0}), slow = await slice(small, settings: {'layer_time_s': 15});
      expect(slow.result.seconds - quick.result.seconds, greaterThan(60));
      final flowing = await printed(block, settings: {'speed_mm_s': 120, 'layer_height_mm': 0.3, 'layer_time_s': 0});
      for (final l in flowing.printed.where((l) => l.length > 5)) {
        expect(l.mm3 / l.length * l.speed, lessThan(9 * 1.05));
      }
    });

    test('sizes', () async {
      Future<List<double>> of(Map<String, Object> settings) async {
        final f = await printed(tube(20, 6, 4), settings: settings), walls = f.of('Outer wall').where((l) => l.layer == 10);
        return [f.edges(walls).right - 110, walls.map((l) => math.sqrt(math.pow(l.x0 - 110, 2) + math.pow(l.y0 - 110, 2))).reduce(math.min)];
      }

      final [outside, hole] = await of(const {});
      expect([outside, hole], [closeTo(19.8, 0.03), closeTo(6.2, 0.03)]);
      final [_, wider] = await of(const {'hole_size_mm': 0.4});
      expect(wider - hole, closeTo(0.2, 0.02));
      final [larger, _] = await of(const {'outer_size_mm': 0.4});
      expect(larger - outside, closeTo(0.2, 0.02));
    });

    test('seam', () async {
      List<PrintedLine> starts(PrintedFile f) => [
            for (var i = 7; i < 25; i++) f.on(i).firstWhere((l) => l.type == 'Outer wall'),
          ];
      final tower = cone(12, 12, 6);
      expect(starts(await printed(tower, settings: {'seam': 'back'})).every((l) => l.y0 > 119), isTrue);
      final random = starts(await printed(tower, settings: {'seam': 'random'}));
      expect({for (final l in random) (l.x0 / 4).round()}.length, greaterThan(2));
    });

    test('supports', () async {
      // Leans out at 45 degrees.
      final funnel = cone(8, 28, 20);
      Future<bool> held(num angle) async => (await printed(funnel, settings: {'supports': 'on', 'support_angle_deg': angle})).of('Support').isNotEmpty;
      expect(await held(40), isFalse);
      expect(await held(50), isTrue);
      final near = await printed(lip(), settings: {'supports': 'on', 'support_side_gap_mm': 0.3}), far = await printed(lip(), settings: {'supports': 'on', 'support_side_gap_mm': 2});
      double from(PrintedFile f) => f.edges(f.of('Support').where((l) => l.layer == 100)).front;
      expect(from(far) - from(near), closeTo(1.7, 0.3));
      // One layer of air under what is held up, whose underside is at 34 mm.
      expect(near.of('Support').map((l) => l.z).reduce(math.max), closeTo(33.8, 0.01));
    });

    test('rim', () async {
      final file = await printed(block, settings: {'bed_grip': 'on', 'brim_width_mm': 4, 'brim_gap_mm': 0.4});
      final rim = file.of('Brim').toList();
      expect({for (final l in rim) l.layer}, {0});
      expect(file.edges(rim).left, closeTo(95 - 0.4 - 4 + 0.2, 0.25));
      expect((await printed(block, settings: {'bed_grip': 'off'})).of('Brim'), isEmpty);
      expect((await printed(block)).of('Brim'), isEmpty, reason: 'it stands on plenty');
      expect((await printed(cone(4, 4, 60))).of('Brim'), isNotEmpty, reason: 'tall and thin');
      await expectLater(slice(box(218, 20, 2), settings: {'bed_grip': 'on'}), throwsA(isA<SlicerApiException>().having((e) => e.code, 'code', 'off_plate')));
    });

    test('plastic', () async {
      final usual = await printed(block), less = await printed(block, settings: {'flow_percent': 90});
      for (final type in ['Outer wall', 'Sparse infill', 'Internal solid infill']) {
        expect(less.mm3(less.of(type)) / usual.mm3(usual.of(type)), closeTo(0.9, 0.003), reason: type);
      }
      final file = await printed(lip(), settings: {'supports': 'on', 'retraction_mm': 3.5, 'retraction_speed_mm_s': 33, 'lift_mm': 0.6});
      expect({for (final p in file.pulls.where((p) => p.layer < file.layers - 1)) (p.mm, p.speed)}, {(3.5, 33.0)});
      expect(file.travels.where((l) => ((l.z - 0.2) / 0.2 - ((l.z - 0.2) / 0.2).round()).abs() < 0.01 && l.layer == 100 && (l.z - 20.8).abs() < 0.01), isNotEmpty);
      expect(file.printed.where((l) => l.layer == 100).map((l) => l.z).toSet(), {20.2});
    });

    test('heat, fan and acceleration', () async {
      final text = (await printed(block, settings: {'nozzle_c': 203, 'bed_c': 52, 'fan_percent': 60, 'fan_off_layers': 3, 'acceleration_mm_s2': 700, 'first_layer_acceleration_mm_s2': 200})).text;
      final layers = [for (final (i, line) in text.indexed) if (line == ';LAYER_CHANGE') i];
      expect(text, containsAll(['M109 S203', 'M190 S52']));
      expect(text.indexOf('M106 S153'), inInclusiveRange(layers[3], layers[4]));
      expect(text.indexOf('M204 P200 T200'), lessThan(layers[0]));
      expect(text.indexOf('M204 P700 T700'), inInclusiveRange(layers[1], layers[2]));
    });

    test('nothing offered was left out here', () {
      final source = File('test/live/offline_engine_live_test.dart').readAsStringSync();
      final defaults = offlineDefaults(offlinePrinter(kOfflineEnder)!, kOfflineFilaments.first, 'offline-standard');
      for (final name in [...defaults.settings.keys, ...defaults.more.keys]) {
        expect(source, contains("'$name'"), reason: name);
      }
    });
  });

  test('a helper that fails ends the job, at once', () async {
    final watch = Stopwatch()..start();
    // Only the helpers have this name at that point.
    const broken = "\nif (self.didsaHelper) self.ClipperLib.Clipper.prototype.Execute = () => { throw new Error('broken'); };";
    await expectLater(slice(box(30, 30, 30), changed: (engine) => '$engine$broken'), fails('slicer_failed'));
    expect(watch.elapsed, lessThan(const Duration(seconds: 15)));
  });

  test('a part too thin to print is never left out without a word', () async {
    final thin = box(0.3, 20, 5), at50 = const <double>[1, 0, 0, 50, 0, 1, 0, 110, 0, 0, 1, 0];
    await expectLater(slice(box(20, 20, 5), at: at50, beside: [(box(20, 20, 5), 170), (thin, 110)]), fails('empty_layer', 'items[2]'));
    await expectLater(slice(thin), fails('empty_layer'));
    // Three that are all there.
    expect((await slice(box(20, 20, 5), at: at50, beside: [(box(20, 20, 5), 170), (box(5, 20, 3), 110)])).notes, hasLength(1));
    // A wall too thin on a base that is not. A low one is only a detail, and it is said.
    await expectLater(slice(box(20, 20, 5).and(box(0.3, 18, 12).moved(0, 0, 5))), fails('slicer_failed'));
    for (final height in [5.0, 5.05, 5.15]) {
      expect((await slice(box(20, 20, height).and(box(0.3, 18, 2).moved(0, 0, height)))).notes.last, contains('thinner than a line'));
    }
  });

  test('parts that stand in the hollows of others', () async {
    const at = <double>[1, 0, 0, 110, 0, 1, 0, 110, 0, 0, 1, 0];
    expect((await slice(tube(25, 15, 5), at: at, beside: [(box(8, 8, 40), 110)])).notes, hasLength(1));
    expect((await slice(box(8, 8, 5), at: at, beside: [(tube(25, 15, 30), 110)])).notes, hasLength(1));
    // Its place is crossed by nothing, but its box is full of the other's lines.
    await expectLater(slice(box(0.3, 8, 5), at: at, beside: [(tube(25, 15, 5), 110)]), fails('empty_layer', 'items[0]'));
  });

  test('tips thinner than a line are left out, and it is said', () async {
    for (final (name, shape) in [
      ('a cone', cone(10, 0.01, 10)),
      ('a steep cone', cone(10, 0.01, 20)),
      for (final degrees in [15, 20, 30]) ('a wedge of $degrees degrees', wedge(40, degrees.toDouble(), 5)),
    ]) {
      final out = await slice(shape);
      // ignore: avoid_print
      print('$name: ${out.notes.skip(1).join(' ')}');
      expect(out.result.layers, greaterThan(20));
    }
    expect((await slice(cone(10, 0.01, 10))).notes.last, contains('thinner than a line'));
    expect((await slice(box(20, 20, 5))).notes, hasLength(1));
  });

  test('lifting the nozzle', () async {
    // Every line at the height of its layer, whatever the lift.
    for (final settings in const [
      {'lift_mm': 0.9},
      {'lift_mm': 0.9, 'retraction_mm': 0},
    ]) {
      final out = await slice(tube(20, 6, 4), settings: settings);
      final text = out.file.readAsStringSync();
      expect(text.contains('G1 Z1.1'), settings.length == 1);
      expect(out.notes, hasLength(settings.length));
    }
    for (final height in [249.95, 250.0]) {
      final tall = await slice(box(20, 20, height), settings: const {'lift_mm': 0.4});
      expect(tall.notes.last, contains('only 0 mm'));
    }
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('parts stand where they were put, also turned and mirrored', () async {
    // A quarter turn about z, 3 mm up in its file, and moved to a corner.
    final block = stl(box(30, 10, 5).moved(0, 0, 3)), small = stl(lip(wide: 12, deep: 30, high: 25));
    final out = await slicer().slice(
      EngineRun(),
      printer: offlinePrinter(kOfflineEnder)!,
      filament: kOfflineFilaments.last,
      quality: 'offline-standard',
      settings: const {},
      parts: [
        (stl: block, matrix: const [0, -1, 0, 20, 1, 0, 0, 40, 0, 0, 1, -3]),
        (stl: small, matrix: const [1, 0, 0, 180, 0, -1, 0, 150, 0, 0, 1, 0]),
      ],
      folder: folder,
    );
    final file = PrintedFile(out.file);
    final first = file.on(5).where((l) => l.x0 < 100), second = file.on(5).where((l) => l.x0 > 100);
    final a = file.edges(first), b = file.edges(second);
    expect([a.left, a.front, a.right, a.back], [closeTo(15.2, 0.02), closeTo(25.2, 0.02), closeTo(24.8, 0.02), closeTo(54.8, 0.02)]);
    expect([b.left, b.front, b.right, b.back], [closeTo(174.2, 0.02), closeTo(135.2, 0.02), closeTo(185.8, 0.02), closeTo(164.8, 0.02)]);
    // Mirrored, the back wall of the L is at the back.
    expect(file.edges(file.on(60)).back, closeTo(164.8, 0.02));
    expect(file.edges(file.on(60)).front, greaterThan(155));
  });

  tearDown(() => expect(browser.went, isEmpty, reason: 'it tried to reach the network'));
}
