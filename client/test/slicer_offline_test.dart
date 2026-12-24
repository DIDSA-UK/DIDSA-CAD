// The offline slicer without its engine: profiles, settings, the parts it is given, the file it writes, and how it treats an engine that
// says odd things. With the real engine: test/live/offline_engine_live_test.dart.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:didsa_cad_client/slicer/about_screen.dart';
import 'package:didsa_cad_client/slicer/my_profiles.dart';
import 'package:didsa_cad_client/slicer/offline/engine_notices.dart';
import 'package:didsa_cad_client/slicer/offline/engine_page.dart';
import 'package:didsa_cad_client/slicer/offline/offline_engine.dart';
import 'package:didsa_cad_client/slicer/offline/offline_model.dart' show Ground, readParts, thicknessAt;
import 'package:didsa_cad_client/slicer/offline/offline_profiles.dart';
import 'package:didsa_cad_client/slicer/offline/offline_settings.dart';
import 'package:didsa_cad_client/slicer/offline/offline_slicer.dart';
import 'package:didsa_cad_client/slicer/setting_table.dart';
import 'package:didsa_cad_client/slicer/slice_runner.dart' show SliceStopped;
import 'package:didsa_cad_client/slicer/slicer_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'slicer_offline_shapes.dart';

/// An engine that prints one square of [size] on each layer, or whatever [says] makes of that.
class FakePage implements EnginePage {
  FakePage({this.size = 20, this.layers = 25, this.says, this.slow = Duration.zero});

  final Duration slow;

  final double size;
  final int layers;
  final List<Object> Function(List<String> gcode)? says;
  late void Function(String) _tell;
  bool closed = false;
  Map<String, Object?>? settings;
  final StringBuffer model = StringBuffer();

  static List<String> gcode(double size, int layers) {
    final a = (110 - size / 2 + 0.2).toStringAsFixed(4), b = (110 + size / 2 - 0.2).toStringAsFixed(4), e = (size * 0.0333).toStringAsFixed(4);
    return [
      ';; PREAMBLE OFF', 'M83', 'G1 E-5.0000 F2400 ; e-retract 5', //
      for (var i = 0; i < layers; i++) ...[
        ';; --- layer $i (0.200 @ ${((i + 1) * 0.2).toStringAsFixed(3)}) ---', 'G1 Z${((i + 1) * 0.2).toStringAsFixed(4)} F7200', '; feature shells', //
        'G1 X$a Y$a F7200', 'G1 E5.0000 F2400 ; e-engage 5', 'G1 X$b E$e F1800', 'G1 Y$b E$e', 'G1 X$a E$e', 'G1 Y$a E$e', 'G1 E-5.0000 F2400 ; e-retract 5', //
      ],
      '; --- filament used: 1 mm ---',
    ];
  }

  @override
  Future<void> open(String html, void Function(String message) onMessage) async {
    _tell = onMessage;
    scheduleMicrotask(() => _tell('{"ready":true,"workers":true}'));
  }

  @override
  Future<void> run(String script) async {
    if (slow > Duration.zero) await Future<void>.delayed(slow);
    if (script.startsWith("didsa.put('model'")) model.write(script);
    if (!script.startsWith('didsa.start(')) return;
    settings = jsonDecode(script.substring(12, script.length - 1)) as Map<String, Object?>;
    final lines = gcode(size, layers);
    final all = says?.call(lines) ??
        [
          {'progress': 0.5, 'step': 'slice'},
          {'lines': lines.join('\n')},
          {'done': {'layers': layers, 'seconds': 100, 'filamentMm': 1}},
        ];
    for (final message in all) {
      scheduleMicrotask(() => _tell(message is String ? message : jsonEncode(message)));
    }
  }

  @override
  Future<void> close() async => closed = true;
}

final PrinterDetails ender = offlinePrinter(kOfflineEnder)!;
final Filament pla = kOfflineFilaments.first, petg = kOfflineFilaments.last;
SlicerDefaults get usual => offlineDefaults(ender, pla, 'offline-standard');

MyPrinter mine({String base = kOfflineEnder, double width = 235, double nozzle = 0.4, double hottest = 250, bool round = false, bool confirmed = true}) => MyPrinter(
      id: 'my-1',
      name: 'Mine',
      base: base,
      round: round,
      confirmed: confirmed,
      numbers: {'width_mm': width, 'depth_mm': width, 'height_mm': 270, 'nozzle_mm': nozzle, 'max_nozzle_c': hottest, 'max_bed_c': 90, 'max_speed_mm_s': 100, 'max_acceleration_mm_s2': 800},
    );

Matcher fails(String code, [String? field]) =>
    throwsA(isA<SlicerApiException>().having((e) => e.code, 'code', code).having((e) => e.field, 'field', field ?? anything).having((e) => e.message, 'message', isNotEmpty));

/// A filament's usual plate and first layer, what the user sets, and what the first layer then gets.
/// The writer keeps it within what the printer may do. `test_slicer_custom.py` has the same figures: change both.
const List<(double, double, double, double)> kFirstLayerBeds = [(60, 65, 70, 75), (60, 65, 60, 65), (60, 65, 0, 0), (0, 60, 70, 70), (0, 60, 0, 60), (60, 0, 80, 0), (60, 0, 60, 0), (60, 50, 5, 0)];

void main() {
  late Directory folder;
  setUp(() => folder = Directory.systemTemp.createTempSync('offline'));
  tearDown(() => folder.deleteSync(recursive: true));

  Future<OfflineSlice> slice(
    FakePage page, {
    Shape? shape,
    Map<String, Object> settings = const {},
    PrinterDetails? printer,
    Filament? filament,
    List<double> at = const [1, 0, 0, 110, 0, 1, 0, 110, 0, 0, 1, 0],
    EngineRun? run,
    Duration limit = const Duration(seconds: 5),
  }) {
    final stl = File('${folder.path}/model.stl')..writeAsBytesSync((shape ?? box(20, 20, 5)).stl);
    return OfflineSlicer(engine: OfflineEngine(page: () => page, asset: (_) async => 'x', timeLimit: limit, startLimit: limit))
        .slice(run ?? EngineRun(), printer: printer ?? ender, filament: filament ?? pla, quality: 'offline-standard', settings: settings, parts: [(stl: stl, matrix: at)], folder: folder);
  }

  group('profiles', () {
    test('stay within what the printer may do, at every quality', () {
      for (final filament in offlineFilaments(ender)) {
        for (final quality in ender.qualities) {
          final d = offlineDefaults(ender, filament, quality.id);
          OfflineSettings.check(const {}, d, ender);
          // Everything it offers can be sent back to it.
          OfflineSettings.check({...d.settings, for (final e in d.more.entries) e.key: e.value.value}, d, ender);
          expect(d.settings[SettingName.nozzle] as double, inInclusiveRange(filament.nozzleLowC!, filament.nozzleHighC!));
          expect((d.settings[SettingName.speed] as num) * quality.layerHeightMm * ender.nozzleMm, lessThanOrEqualTo(d.maxFlowMm3S!));
        }
      }
      expect(ender.maxNozzleC, 260);
      expect(ender.maxBedC, 100);
    });

    test('every setting in the table is either there or said to be missing, with a reason', () {
      final there = {...usual.settings.keys, ...usual.more.keys};
      for (final about in kSettingTable) {
        expect(there.contains(about.name) != kNotOffline.containsKey(about.name), isTrue, reason: about.name);
      }
      expect(there.difference({for (final about in kSettingTable) about.name}), isEmpty);
    });

    test("a printer of the user's own", () {
      final wide = offlineOwnPrinter(mine(nozzle: 0.6));
      expect(wide.outline[2], (x: 235.0, y: 235.0));
      expect(wide.maxNozzleC, 250);
      expect([for (final q in wide.qualities) q.layerHeightMm], [0.18, 0.3, 0.42]);
      // A wide nozzle goes slower: the filament melts no quicker.
      expect(offlineDefaults(wide, pla, 'offline-standard').settings[SettingName.speed], 50);
      // Less goes through a small one, unless the user says how much. As on the server.
      final small = offlineOwnPrinter(mine(nozzle: 0.2)), theirs = Filament.ofOwn(MyFilament(id: 'my-2', name: 'Red', base: 'offline-pla', numbers: const {'max_flow_mm3_s': 5}), pla);
      expect(offlineDefaults(small, pla, 'offline-standard').maxFlowMm3S, closeTo(usual.maxFlowMm3S! / 4, 1e-9));
      expect(offlineDefaults(small, theirs, 'offline-standard').maxFlowMm3S, 5);
      expect(offlineDefaults(wide, pla, 'offline-standard').maxFlowMm3S, usual.maxFlowMm3S);
      expect(() => offlineOwnPrinter(mine(base: 'Creality-Ender-3')), fails('unknown_printer'));
      expect(whyNotOffline(mine(base: 'Creality-Ender-3')), contains('server'));
      expect(() => offlineOwnPrinter(mine(round: true)), fails('unknown_printer'));
      expect(() => offlineOwnPrinter(mine(confirmed: false)), fails('unknown_printer'));
      expect(offlineFilaments(offlineOwnPrinter(mine(hottest: 215))), [pla], reason: 'not hot enough for PETG');
    });

    test("one only the server knows is refused, never swapped", () {
      final other = PrinterDetails.fromJson({...ender.toJson(), 'id': 'Creality-Ender-3-V2-Neo-0.4-nozzle'});
      expect(() => offlineDefaults(other, pla, 'offline-standard'), fails('unknown_printer'));
      expect(() => offlineDefaults(ender, const Filament(id: 'Generic-PLA', name: 'Generic PLA', type: 'PLA'), 'offline-standard'), fails('unknown_filament'));
      expect(() => offlineDefaults(ender, pla, '0.20mm'), fails('unknown_quality'));
    });
  });

  group('settings', () {
    OfflineSettings check(Map<String, Object> chosen) => OfflineSettings.check(chosen, usual, ender);

    test('that are wrong are refused by name', () {
      expect(() => check({'nozzle_c': 261}), fails('over_temperature', 'nozzle_c'));
      expect(() => check({'bed_c': 101}), fails('over_temperature', 'bed_c'));
      expect(() => check({'nozzle_c': 100}), fails('out_of_range', 'nozzle_c'));
      expect(() => check({'layer_height_mm': 0.4}), fails('out_of_range', 'layer_height_mm'));
      expect(() => check({'speed_mm_s': 121}), fails('out_of_range', 'speed_mm_s'));
      expect(() => check({'speed_mm_s': double.nan}), fails('out_of_range', 'speed_mm_s'));
      expect(() => check({'walls': 2.5}), fails('out_of_range', 'walls'));
      expect(() => check({'walls': 'three'}), fails('out_of_range', 'walls'));
      expect(() => check({'infill_pattern': 'gyroid'}), fails('out_of_range', 'infill_pattern'));
      expect(() => check({'top_smoothing': 'all'}), fails('unknown_setting', 'top_smoothing'));
      expect(() => check({'start_code': 'M104 S400'}), fails('unknown_setting', 'start_code'));
      try {
        check({'support_shape': 'tree'});
      } on SlicerApiException catch (e) {
        expect(e.message, 'The offline slicer cannot set "Support shape". Supports are always blocks.');
      }
    });

    test("also when they come from the user's own filament", () async {
      final hot = Filament.ofOwn(MyFilament(id: 'my-3', name: 'Hot', base: 'offline-pla', numbers: const {'nozzle_c': 280}), pla);
      final page = FakePage();
      await expectLater(slice(page, filament: hot), fails('over_temperature', 'nozzle_c'));
      expect(page.settings, isNull);
    });

    test('never come to a speed of nothing', () {
      final slow = Filament.ofOwn(MyFilament(id: 'my-4', name: 'Slow', base: 'offline-pla', numbers: const {'max_flow_mm3_s': 0.5}), pla);
      final wide = offlineOwnPrinter(mine(nozzle: 1.2)), d = offlineDefaults(wide, slow, 'offline-draft');
      expect(d.settings[SettingName.speed], 1);
      expect(OfflineSettings.check(const {}, d, wide).number('outer_wall_speed_mm_s'), 1);
    });

    test('that follow another one do, until they are set', () {
      expect(check({'speed_mm_s': 30}).number('outer_wall_speed_mm_s'), 15);
      expect(check({'speed_mm_s': 30, 'outer_wall_speed_mm_s': 28}).number('outer_wall_speed_mm_s'), 28);
      expect(check({'layer_height_mm': 0.1}).number('top_layers'), 8);
      expect(check({'layer_height_mm': 0.3}).number('top_layers'), 3);
    });

    test('nothing the user types gets into the engine as text', () {
      final said = jsonEncode(engineSettings(check(const {}), ender, maxFlowMm3S: 9, min: (x: 0, y: 0, z: 0), max: (x: 9, y: 9, z: 9), rim: false));
      expect(RegExp('M10[49]|M1[49]0|G28').hasMatch(said), isFalse);
    });
  });

  test('the licence of everything in the engine is there to be shown', () {
    final notices = readEngineNotices(File('assets/offline_engine/NOTICES.txt').readAsStringSync());
    expect([for (final n in notices) n.packages.single], [startsWith('Kiri:Moto 4.7.0'), startsWith('Clipper'), startsWith('JSPoly'), startsWith('three.js'), startsWith('earcut')]);
    final text = [for (final n in notices) n.paragraphs.map((p) => p.text).join(' ')];
    expect(text[0], contains('Stewart Allen'));
    expect(text[1], allOf(contains('Boost Software License'), contains('Tom Wu')));
    expect(text.join().toUpperCase(), isNot(contains('GPL')));
    final notice = File('NOTICE').readAsStringSync();
    for (final name in ['Kiri:Moto 4.7.0', 'Clipper 6.4.2', 'JSPoly 1.0.1', 'three.js 0.182.0', 'earcut 3.0.1']) {
      expect(notice, contains(name));
    }
  });

  testWidgets('the engine is credited, beside the one on the server', (tester) async {
    final opened = <Uri>[];
    const server = SlicerInfo(available: true, engine: 'OrcaSlicer', version: '2.4.2', licence: 'AGPL-3.0', sourceUrl: 'https://example.test/orca');
    await tester.pumpWidget(MaterialApp(home: AboutCreditsScreen(info: server, openLink: (link) async => opened.add(link))));
    final credit = find.byKey(const ValueKey('credit-kiri'));
    expect(find.descendant(of: credit, matching: find.text('Kiri:Moto 4.7.0')), findsOneWidget);
    expect(find.descendant(of: credit, matching: find.textContaining('Licence: MIT')), findsOneWidget);
    await tester.tap(credit);
    expect(opened.single.toString(), 'https://github.com/GridSpace/grid-apps');
  });

  group('parts', () {
    test('that cannot be printed never reach the engine', () async {
      Future<void> no(Shape shape, Matcher why, {List<double> at = const [1, 0, 0, 110, 0, 1, 0, 110, 0, 0, 1, 0]}) async {
        final page = FakePage();
        await expectLater(slice(page, shape: shape, at: at), why);
        expect(page.settings, isNull);
      }

      await no(box(20, 20, 5)..corners.removeRange(0, 3), fails('mesh_open', 'items[0]'));
      await no(box(20, 20, 5), fails('off_plate', 'items[0]'), at: const [1, 0, 0, 215, 0, 1, 0, 110, 0, 0, 1, 0]);
      await no(box(20, 20, 5), fails('off_plate', 'items[0]'), at: const [1, 0, 0, 110, 0, 1, 0, 110, 0, 0, 1, 2]);
      await no(box(20, 20, 251), fails('too_tall', 'items[0]'));
      await no(box(20, 20, 5), fails('bad_request', 'items[0]'), at: const [1, 0, 0, double.nan, 0, 1, 0, 110, 0, 0, 1, 0]);
      await no(Shape(), fails('bad_model', 'items[0]'));
    });

    test('a file that is cut short is damaged', () async {
      final stl = File('${folder.path}/short.stl')..writeAsBytesSync(box(20, 20, 5).stl.sublist(0, 300));
      await expectLater(
        OfflineSlicer(engine: OfflineEngine(page: FakePage.new, asset: (_) async => 'x'))
            .slice(EngineRun(), printer: ender, filament: pla, quality: 'offline-standard', settings: const {}, parts: [(stl: stl, matrix: const [1, 0, 0, 110, 0, 1, 0, 110, 0, 0, 1, 0])], folder: folder),
        fails('bad_model', 'items[0]'),
      );
    });

    test('may touch the edge of the plate, give or take a rounding', () async {
      final turned = math.cos(math.pi / 2); // Nearly nothing, but not nothing.
      final at = [turned, -1.0, 0.0, 10.0 - 1e-9, 1.0, turned, 0.0, 110.0, 0.0, 0.0, 1.0, 0.0];
      final out = readParts([(stl: File('${folder.path}/edge.stl')..writeAsBytesSync(box(20, 20, 250.005).stl), matrix: at)], ender);
      expect(out.min.x, closeTo(0, 1e-6));
      // But not when the user makes them larger.
      expect(() => readParts([(stl: File('${folder.path}/edge.stl'), matrix: at)], ender, grows: 0.5), fails('off_plate', 'outer_size_mm'));
    });

    test('how thick one is where it is cut', () {
      Float32List mesh(Shape shape) => Float32List.fromList([for (final (x, y, z) in shape.corners) ...[x, y, z]]);
      expect(thicknessAt(mesh(box(100, 0.5, 20)), 2, 10), closeTo(0.5, 0.01));
      expect(thicknessAt(mesh(cone(10, 0.01, 10)), 2, 9), closeTo(1, 0.02));
      expect(thicknessAt(mesh(wedge(40, 45, 50)), 0, -19), closeTo(1, 0.05));
      expect(thicknessAt(mesh(box(10, 10, 5)), 2, 6), 0);
    });

    test('are told apart by the ground they cover', () {
      const at = <double>[1, 0, 0, 110, 0, 1, 0, 110, 0, 0, 1, 0];
      File stl(String name, Shape shape) => File('${folder.path}/$name.stl')..writeAsBytesSync(shape.stl);
      final ground = Ground(readParts([(stl: stl('ring', tube(25, 15, 5)), matrix: at), (stl: stl('pin', box(8, 8, 40)), matrix: at), (stl: stl('roof', box(4, 4, 9)), matrix: at)], ender), 220, 220);
      expect(ground.at(130, 110), [0]);
      expect(ground.at(110, 90), [0]);
      expect(ground.at(107, 113), [1]);
      expect(ground.at(110, 110), [1, 2]);
      expect(ground.at(122, 110), isEmpty);
      expect(ground.at(10, 10), isEmpty);
      expect(ground.at(-1, 300), isEmpty);
    });

    test('supports are said to be needed for what hangs, not for a slope or a base', () async {
      expect((await slice(FakePage())).result.supportsNeeded, isFalse);
      Future<bool> needed(Shape shape, double size, int layers) async => (await slice(FakePage(size: size, layers: layers), shape: shape)).result.supportsNeeded;
      // Square, as what the fake prints: so far from the middle to its sides below and above.
      Shape square(double low, double high) => cone(low * math.sqrt2, high * math.sqrt2, 12, n: 4, turn: math.pi / 4);
      expect(await needed(square(4, 28), 55, 60), isTrue);
      expect(await needed(square(10, 14), 28, 60), isFalse);
    });
  });

  group('the file', () {
    test('starts, prints and ends as it should', () async {
      final page = FakePage();
      final out = await slice(page, settings: {'nozzle_c': 205});
      final text = out.file.readAsLinesSync();
      final order = [for (final line in text) if (RegExp(r'^(G28|G29|M190|M109|M84)').hasMatch(line)) line.split(' ').first];
      expect(order, ['M190', 'G28', 'G29', 'M109', 'M84']);
      expect(text, containsAllInOrder(['M190 S60', 'M109 S205', ';LAYER_CHANGE', 'M106 S255', 'M104 S0', 'M140 S0', 'M107', '; end of print']));
      expect(text[1], contains('not yet tested on a printer'));
      expect(out.notes.first, contains('not yet tested on a printer'));
      expect(out.result.layers, 25);
      expect(out.result.gcodeBytes, out.file.lengthSync());
      // 25 squares and the line at the start, at 1.24 g/cm3.
      expect(out.result.filamentMm, closeTo(25 * 4 * 20 * 0.0333 + 3.99, 0.1));
      expect(out.result.grams, closeTo(out.result.filamentMm * 2.40528 * 1.24 / 1000, 0.001));
      expect(page.closed, isTrue);
    });

    test("the user's own filament sets the first layer apart, and what cannot be followed is said", () async {
      final own = Filament.ofOwn(
          MyFilament(id: 'my-2', name: 'Red', base: 'offline-pla', numbers: const {'nozzle_c': 200, 'first_layer_nozzle_c': 212, 'bed_c': 40, 'first_layer_bed_c': 60, 'density_g_cm3': 2.48, 'bridge_fan_percent': 70}), pla);
      final out = await slice(FakePage(), filament: own);
      final text = out.file.readAsLinesSync();
      expect(text, containsAllInOrder(['M190 S60', 'M109 S212', ';LAYER_CHANGE', ';LAYER_CHANGE', 'M104 S200', 'M140 S40', ';LAYER_CHANGE']));
      expect(out.result.grams, closeTo(out.result.filamentMm * 2.40528 * 2.48 / 1000, 0.001));
      expect(out.notes, hasLength(2));
      expect(out.notes.last, contains('fan'));
    });

    test("the first layer's heat goes by the rules of the server when the user sets another", () async {
      Filament own(Map<String, double> numbers) => Filament.ofOwn(MyFilament(id: 'my-2', name: 'Red', base: 'offline-pla', numbers: numbers), pla);
      // What the server gives for the same (`build` in `settings.py`, and `test_the_first_layers_bed_when_another_is_set_for_the_print`).
      for (final (usual, first, asked, then) in kFirstLayerBeds) {
        final heat = firstLayerHeat(own({'bed_c': usual, 'first_layer_bed_c': first}), nozzle: 210, bed: asked);
        expect(math.max(0, heat.bed), then, reason: '$usual, first layer $first, set to $asked');
      }
      expect(firstLayerHeat(own({'nozzle_c': 200, 'first_layer_nozzle_c': 212}), nozzle: 190, bed: 60).nozzle, 202);
      expect(firstLayerHeat(pla, nozzle: 190, bed: 0), (nozzle: 190.0, bed: 0.0));
      final cold = await slice(FakePage(), filament: own({'bed_c': 0, 'first_layer_bed_c': 60}), settings: {SettingName.bed: 70});
      expect(cold.file.readAsLinesSync(), contains('M190 S70'));
    });

    test('the line at the start keeps out of the way of the part', () async {
      final front = await slice(FakePage());
      expect(front.file.readAsLinesSync(), contains('G1 X10 Y3 F6000'));
      final wide = await slice(FakePage(size: 219), shape: box(219, 219, 5));
      expect(wide.file.readAsStringSync(), isNot(contains('G1 X10 Y')));
    });

    test('a plate as large as the user says, and no larger', () async {
      final own = offlineOwnPrinter(mine());
      final out = await slice(FakePage(), printer: own, at: const [1, 0, 0, 117.5, 0, 1, 0, 117.5, 0, 0, 1, 0]).then<Object>((o) => o, onError: (Object e) => e);
      // The fake prints in the middle of a smaller plate, so the part is not where it should be.
      expect(out, isA<SlicerApiException>().having((e) => e.code, 'code', 'slicer_failed'));
    });
  });

  group('an engine that', () {
    Future<void> no(List<Object> Function(List<String> gcode) says, Matcher why, {Shape? shape}) async {
      final page = FakePage(says: says);
      await expectLater(slice(page, shape: shape), why);
      expect(page.closed, isTrue);
      expect(folder.listSync().where((f) => f.path.endsWith('.gcode')), isEmpty, reason: 'a file was left behind');
    }

    Map<String, Object> done([int layers = 25]) => {
          'done': {'layers': layers, 'seconds': 100, 'filamentMm': 1},
        };
    List<Object> plain(List<String> lines) => [
          {'lines': lines.join('\n')},
          done(),
        ];

    test('fails', () => no((_) => [{'error': 'TypeError'}], fails('slicer_failed')));
    test('says nothing that makes sense', () => no((_) => ['<html>'], fails('slicer_failed')));
    test('says something new', () => no((_) => [{'open': 'https://example.com'}], fails('slicer_failed')));
    test('sets a temperature', () => no((g) => plain([...g, 'M104 S400']), fails('slicer_failed')));
    test('homes', () => no((g) => plain([...g, 'G28']), fails('slicer_failed')));
    test('hides a command in a move', () => no((g) => plain([...g, 'G1 X100 M104 S400']), fails('slicer_failed')));
    test('leaves the plate', () => no((g) => plain([...g, 'G1 X400 F1200']), fails('unsafe_gcode')));
    test('races', () => no((g) => plain([...g, 'G1 X100 F60000']), fails('unsafe_gcode')));
    test('floods', () => no((g) => plain([for (final l in g) l.replaceFirst('E0.6660', 'E30.0')]), fails('unsafe_gcode')));
    test('stops half way', () => no((g) => plain(g.sublist(0, g.length ~/ 2)), fails('slicer_failed')));
    test('leaves a side out', () => no((g) => plain(g), fails('slicer_failed'), shape: box(60, 20, 5)));
    test('prints nothing', () => no((g) => plain(const ['M83']), fails('empty_layer')));
    test('goes back down', () => no((g) => plain([...g, ';; --- layer 25 (0.200 @ 1.000) ---']), fails('slicer_failed')));
    test('goes down into the print', () => no((g) => plain([...g, 'G1 Z0.3', 'G1 X100 Y100 F1200']), fails('slicer_failed')));
    test('prints in the air', () => no((g) => plain([...g, 'G1 Z6', 'G1 X100 E0.1 F1200']), fails('slicer_failed')));
    test('leaves a layer out', () => no((g) => plain([...g]..removeRange(g.indexWhere((l) => l.contains('layer 12 ')) + 1, g.indexWhere((l) => l.contains('layer 13 ')))), fails('empty_layer')));

    test('gets a large model slowly is not one that did not start', () async {
      final page = FakePage(slow: const Duration(milliseconds: 400));
      final stl = File('${folder.path}/slow.stl')..writeAsBytesSync(box(20, 20, 5).stl);
      final engine = OfflineEngine(page: () => page, asset: (_) async => 'x', startLimit: const Duration(milliseconds: 300));
      final out = await OfflineSlicer(engine: engine)
          .slice(EngineRun(), printer: ender, filament: pla, quality: 'offline-standard', settings: const {}, parts: [(stl: stl, matrix: const [1, 0, 0, 110, 0, 1, 0, 110, 0, 0, 1, 0])], folder: folder);
      expect(out.result.layers, 25);
    });

    test('never answers', () async {
      final page = FakePage(says: (_) => const []);
      await expectLater(slice(page, limit: const Duration(milliseconds: 100)), fails('timed_out'));
      expect(page.closed, isTrue);
    });

    test('is stopped', () async {
      final page = FakePage(says: (_) => const []), run = EngineRun();
      final work = slice(page, run: run);
      final ended = expectLater(work, throwsA(isA<SliceStopped>()));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      run.stop();
      run.stop();
      await ended;
      expect(page.closed, isTrue);
    });
  });
}
