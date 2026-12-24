// All settings, and printers and filaments of the user's own, in the slicer's state: what is sent, what is saved, and when a result stops counting.
import 'dart:convert';
import 'dart:io';

import 'package:didsa_cad_client/slicer/ai_about_print.dart';
import 'package:didsa_cad_client/slicer/saved_prints.dart';
import 'package:didsa_cad_client/slicer/slicer_api.dart';
import 'package:didsa_cad_client/slicer/slicer_controller.dart';
import 'package:didsa_cad_client/slicer/time_ladder.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

import 'support/fake_slicer.dart';
import 'support/own_profiles.dart';

void main() {
  late Directory folder, kept;
  late FakeSlicer server;
  late PrintStore prints;
  late SlicerController slicer;

  setUp(() async {
    await useFakeServer();
    folder = Directory.systemTemp.createTempSync('slicer-own-');
    kept = Directory('${folder.path}/kept');
    server = FakeSlicer()
      ..more = {...kMadeUpSettings}
      ..features.add(kOwnProfilesFeature);
    prints = PrintStore(folder: () async => kept);
    slicer = controllerFor(server, folder, prints: prints);
    await slicer.start();
  });

  tearDown(() async {
    slicer.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await prints.settled();
    if (folder.existsSync()) folder.deleteSync(recursive: true);
  });

  Future<void> open({double x = 30}) async {
    final file = File('${folder.path}/bracket.stl')..writeAsBytesSync(boxStl(x, 20, 10));
    expect(await slicer.openFile(path: file.path, name: 'bracket.stl', extension: 'stl', askUnit: (_) async => null), isTrue);
  }

  Future<void> restart() async {
    slicer.dispose();
    await prints.settled();
    prints = PrintStore(folder: () async => kept);
    slicer = controllerFor(server, folder, prints: prints);
    await slicer.start();
  }

  Future<void> saved() async {
    await Future<void>.delayed(const Duration(milliseconds: 5));
    await prints.settled();
  }

  File printFile() => kept.listSync().whereType<Directory>().expand((d) => d.listSync()).whereType<File>().firstWhere((f) => f.path.endsWith('print.json'));
  Map<String, dynamic> printJson() => jsonDecode(printFile().readAsStringSync()) as Map<String, dynamic>;

  group('all settings', () {
    test('only those the server has and the app knows are there', () {
      final names = slicer.allSettings.map((s) => s.name).toSet();
      expect(names, containsAll([...SettingName.all, 'hole_size_mm', 'infill_pattern']));
      expect(names, isNot(contains('start_code')));
      expect(names, isNot(contains('brim_width_mm')));
    });

    test('only what the user set is sent beside the usual eight, and it goes into the print', () async {
      await open();
      slicer
        ..setSetting('hole_size_mm', 0.2)
        ..setSetting('infill_pattern', 'gyroid');
      await slicer.slice();
      expect((server.orders.last['settings'] as Map).keys, unorderedEquals([...SettingName.all, 'hole_size_mm', 'infill_pattern']));
      expect(slicer.canSave, isTrue);
      slicer.setSetting('hole_size_mm', 0.3);
      expect(slicer.outOfDate, isTrue);
      await saved();
      await restart();
      expect((slicer.setting('hole_size_mm'), slicer.setting('infill_pattern')), (0.3, 'gyroid'));
      slicer.resetSetting('hole_size_mm');
      expect(slicer.isChanged('hole_size_mm'), isFalse);
      slicer.setSetting('infill_pattern', 'grid');
      expect(slicer.settings.keys, unorderedEquals(SettingName.all), reason: 'back at the usual ones, nothing is sent');
    });

    test('a speed that follows moves with the slider until it is set, even to what it is', () {
      expect(slicer.setting('outer_wall_speed_mm_s'), 30);
      slicer.setSetting(SettingName.speed, 90.0);
      expect(slicer.setting('outer_wall_speed_mm_s'), 45);
      expect(slicer.isChanged('outer_wall_speed_mm_s'), isFalse);
      slicer.setSetting(SettingName.speed, 300.0);
      expect(slicer.setting('outer_wall_speed_mm_s'), 100, reason: 'no faster than the printer');
      slicer.setSetting('outer_wall_speed_mm_s', 100.0);
      slicer.setSetting(SettingName.speed, 60.0);
      expect(slicer.setting('outer_wall_speed_mm_s'), 100);
      slicer.resetSetting('outer_wall_speed_mm_s');
      expect(slicer.setting('outer_wall_speed_mm_s'), 30);
      slicer.setSetting('acceleration_mm_s2', 2000.0);
      expect(slicer.setting('outer_wall_acceleration_mm_s2'), 1000);
    });

    test('the slider leaves alone what it does not know', () {
      slicer.setSetting('top_layers', 7);
      for (final stop in [...slicer.timeStops]) {
        slicer.chooseStop(stop.stop);
        expect(slicer.setting('top_layers'), 7);
        expect(slicer.isLocked('top_layers'), isFalse);
      }
      expect(slicer.timeStops, hasLength(greaterThan(4)));
      expect(slicer.timeStops.first.stop.settings.keys, unorderedEquals(kLadderSettings));
    });

    test('wider lines make a wall thicker, and leave the ladder its stops', () {
      expect(slicer.wallLineMm, 0.42);
      slicer.setSetting('outer_wall_line_mm', 0.5);
      expect(slicer.wallLineMm, closeTo(0.46, 1e-9));
      expect(slicer.timeStops, isNotEmpty);
    });

    test('solid layers: more of thinner ones, unless they were set', () {
      expect(slicer.setting('top_layers'), 4);
      slicer.setSetting(SettingName.layerHeight, 0.1);
      expect(slicer.setting('top_layers'), 8);
      slicer.setSetting('top_layers', 4);
      expect((slicer.settings['top_layers'], slicer.isChanged('top_layers')), (4, true));
      slicer
        ..setSetting('top_layers', 8)
        ..setSetting(SettingName.layerHeight, 0.2);
      expect(slicer.settings['top_layers'], 8, reason: 'set by hand, though it was the usual then');
      slicer.resetSetting('top_layers');
      expect((slicer.setting('top_layers'), slicer.settings.containsKey('top_layers')), (4, false));
    });

    test('no layer as thick as a line set by hand is wide, by typing or by the slider', () {
      final before = slicer.timeStops.length;
      slicer.setSetting('outer_wall_line_mm', 0.22);
      expect(slicer.checkSetting(SettingName.layerHeight, 0.22), 'A layer must be thinner than its lines are wide, and you set those to 0.22 mm.');
      expect(slicer.checkSetting(SettingName.layerHeight, 0.21), isNull);
      expect(slicer.timeStops.length, inExclusiveRange(0, before));
      for (final stop in [...slicer.timeStops]) {
        slicer.chooseStop(stop.stop);
        expect(slicer.number(SettingName.layerHeight), lessThan(0.22));
      }
      slicer.resetSetting('outer_wall_line_mm');
      expect(slicer.timeStops, hasLength(before));
    });

    test('out of range, not whole, a slow fan above the fast one, a line no wider than its layer', () {
      expect(slicer.checkSetting('hole_size_mm', 1.01), contains('-1 to 1'));
      expect(slicer.checkSetting('hole_size_mm', -1), isNull);
      expect(slicer.checkSetting('top_layers', 4.5), contains('whole'));
      expect(slicer.checkSetting('top_layers', 51), isNotNull);
      slicer.setSetting('fan_percent', 40.0);
      expect(slicer.checkSetting('fan_low_percent', 60), contains('40'));
      expect(slicer.checkSetting('fan_low_percent', 40), isNull);
      expect(slicer.checkSetting('outer_wall_line_mm', 0.2), contains('wider'));
    });

    test('a fan stays with its filament, a speed with its quality, a hole with the part', () async {
      void set() => slicer.setSettings({'fan_percent': 60.0, 'outer_wall_speed_mm_s': 20.0, 'hole_size_mm': 0.2});
      set();
      await slicer.chooseFilament('petg');
      expect((slicer.isChanged('fan_percent'), slicer.isChanged('outer_wall_speed_mm_s'), slicer.isChanged('hole_size_mm')), (false, true, true));
      set();
      await slicer.chooseQuality('fine');
      expect((slicer.isChanged('fan_percent'), slicer.isChanged('outer_wall_speed_mm_s'), slicer.isChanged('hole_size_mm')), (true, false, true));
    });

    test('gaps: 0 is a value of its own, sent and kept; an older server knows nothing of it, and the print does not lose it', () async {
      await open();
      expect((slicer.setting('closed_gap_mm'), slicer.isChanged('closed_gap_mm')), (0.098, false));
      slicer.setSetting('closed_gap_mm', 0.0);
      expect((slicer.checkSetting('closed_gap_mm', 0), slicer.checkSetting('closed_gap_mm', 1), slicer.checkSetting('closed_gap_mm', 1.1)), (null, null, 'Choose from 0 to 1 mm.'));
      await slicer.slice();
      expect((server.orders.last['settings'] as Map)['closed_gap_mm'], 0);
      await saved();
      server.more = {...kMadeUpSettings}..remove('closed_gap_mm');
      await restart();
      expect(slicer.allSettings.map((s) => s.name), isNot(contains('closed_gap_mm')));
      expect(slicer.setupNotice, contains('Close gaps up to'));
      // Changed and sliced there, so it is written again.
      slicer.setSetting('hole_size_mm', 0.1);
      await slicer.slice();
      expect(((server.orders.last['settings'] as Map).containsKey('closed_gap_mm'), slicer.canSave), (false, true));
      await saved();
      expect((printJson()['setup'] as Map)['elsewhere'], {'closed_gap_mm': 0.0});
      // Opened there again, it is said again, and still there.
      await restart();
      expect(slicer.setupNotice, contains('Close gaps up to'));
      slicer.setSetting('infill_pattern', 'gyroid');
      await saved();
      expect((printJson()['setup'] as Map)['elsewhere'], {'closed_gap_mm': 0.0});
      server.more = {...kMadeUpSettings};
      await restart();
      expect((slicer.setting('closed_gap_mm'), slicer.isChanged('closed_gap_mm'), slicer.setting('hole_size_mm')), (0, true, 0.1));
      await slicer.slice();
      expect((server.orders.last['settings'] as Map)['closed_gap_mm'], 0);
      // Put back to the usual one, it stays so.
      slicer.resetSetting('closed_gap_mm');
      await saved();
      expect((printJson()['setup'] as Map).containsKey('elsewhere'), isFalse);
      await restart();
      expect(slicer.isChanged('closed_gap_mm'), isFalse);
    });

    test('gaps are in what an AI is told, with all there is to know, and 0 can be its answer', () async {
      await open();
      final asked = (await aboutPrint(slicer, wish: 'It must move', pictures: false, models: false)).settings.firstWhere((s) => s.name == 'closed_gap_mm');
      expect((asked.value, asked.low, asked.high), (0.098, 0, 1));
      expect(asked.help, contains('depends on the layer height'));
      expect(slicer.checkSettings(const {'closed_gap_mm': 0}), isEmpty);
      expect(slicer.checkSettings(const {'closed_gap_mm': 2}).keys, ['closed_gap_mm']);
    });

    test('those that wait can be forgotten, and then nothing is said any more', () async {
      await open();
      slicer.setSettings({'closed_gap_mm': 0.3, 'infill_pattern': 'gyroid'});
      await saved();
      server.more = {...kMadeUpSettings}..remove('closed_gap_mm');
      await restart();
      expect((slicer.saysSettingsWait, slicer.setupNotice != null), (true, true));
      slicer.forgetWaiting();
      expect((slicer.saysSettingsWait, slicer.setupNotice), (false, null));
      await saved();
      expect((printJson()['setup'] as Map).containsKey('elsewhere'), isFalse);
      server.more = {...kMadeUpSettings};
      await restart();
      expect((slicer.setupNotice, slicer.isChanged('closed_gap_mm'), slicer.setting('infill_pattern')), (null, false, 'gyroid'));
    });

    test('a new print says nothing of what the last one was waiting for', () async {
      await open();
      slicer.setSetting('closed_gap_mm', 0.3);
      await saved();
      server.more = {...kMadeUpSettings}..remove('closed_gap_mm');
      await restart();
      expect(slicer.setupNotice, contains('Close gaps up to'));
      expect(await slicer.newPrint(), isTrue);
      expect(slicer.setupNotice, isNull);
    });

    test('what one print keeps for another slicer is not given to the next', () async {
      await open();
      slicer.setSetting('closed_gap_mm', 0.3);
      server.more = {...kMadeUpSettings}..remove('closed_gap_mm');
      await slicer.start();
      expect(slicer.offeredFor('closed_gap_mm'), isNull);
      expect(await slicer.newPrint(), isTrue);
      server.more = {...kMadeUpSettings};
      await open();
      await slicer.start();
      expect(slicer.isChanged('closed_gap_mm'), isFalse);
    });

    test('a print whose settings this server lacks says so, and is not written over', () async {
      await open();
      slicer.setSetting('hole_size_mm', 0.2);
      await saved();
      final before = printFile().readAsStringSync();
      server.more = {};
      await restart();
      expect(slicer.setupNotice, contains('Hole size'));
      expect(slicer.settings.keys, unorderedEquals(SettingName.all));
      await saved();
      expect(printFile().readAsStringSync(), before);
      server.more = {...kMadeUpSettings};
      await restart();
      expect((slicer.setting('hole_size_mm'), slicer.setupNotice), (0.2, null));
    });

    test('a saved value beyond the range is dropped, not sent', () async {
      await open();
      slicer.setSetting('hole_size_mm', 0.2);
      await saved();
      printFile().writeAsStringSync(printFile().readAsStringSync().replaceAll('"hole_size_mm":0.2', '"hole_size_mm":50'));
      await restart();
      expect(slicer.setting('hole_size_mm'), 0);
      expect(slicer.setupNotice, contains('Hole size'));
    });
  });

  group("a printer of the user's own", () {
    test('is sent whole with everything that names a printer', () async {
      server.features.add(kSendFeature);
      await slicer.keepMine(ownPrinter());
      await slicer.choosePrinter('my-a');
      expect((slicer.printer!.name, slicer.printer!.maxNozzleC, slicer.filament!.id), ('Shed printer', 260, 'pla'));
      await open(x: 280);
      expect(slicer.misplaced, isEmpty, reason: 'it fits a plate of 300 mm');
      await slicer.slice();
      expect(server.orders.last['printer'], ownPrinter().toOrder());
      expect(jsonEncode(server.orders), isNot(contains('Shed')));
      server.instead['POST /arrange'] = [FakeSlicer.refusal('off_plate', message: 'No room.')];
      await slicer.arrange();
      expect(server.calls, contains('POST /arrange'));
      expect(server.calls.where((c) => c.contains('my-a')), isEmpty);
    });

    test('one that is not confirmed is neither asked about nor kept', () async {
      final open = ownPrinter(confirmed: false);
      await expectLater(slicer.tryMine(open), throwsA(isA<SlicerApiException>()));
      await slicer.keepMine(open);
      expect(slicer.myPrinters, isEmpty);
      expect(server.own, isEmpty);
    });

    test('is there after a restart, with the print', () async {
      await slicer.keepMine(ownPrinter());
      await slicer.choosePrinter('my-a');
      await open();
      await saved();
      await restart();
      expect((slicer.printer!.id, slicer.parts.length, slicer.setupNotice), ('my-a', 1, null));
    });

    test('changed, it makes the result old, moves the parts, and is new again', () async {
      await slicer.keepMine(ownPrinter());
      await slicer.choosePrinter('my-a');
      await open();
      await slicer.slice();
      final facts = slicer.fileFacts!;
      await slicer.noteSaved(printer: facts.printer, filament: facts.filament);
      expect((slicer.canSave, slicer.firstPrint), (true, false));
      slicer.setSetting(SettingName.nozzle, 255.0);
      slicer.setSetting(SettingName.nozzle, 255.0);
      final x = slicer.parts.single.placement.x;
      await slicer.keepMine(ownPrinter(width: 200, nozzleC: 240));
      expect((slicer.printer!.maxNozzleC, slicer.canSave, slicer.firstPrint), (240, false, true));
      expect(slicer.parts.single.placement.x, x - 50);
      expect(slicer.number(SettingName.nozzle), 210, reason: 'hotter than the printer may get now');
    });

    test('it cannot go while it is chosen, and its prints keep a copy when it does', () async {
      await slicer.keepMine(ownPrinter());
      await slicer.choosePrinter('my-a');
      expect(await slicer.dropMine(ownPrinter()), isFalse);
      await open();
      await saved();
      final id = (await slicer.recentPrints()).prints.single.id;
      expect(await slicer.newPrint(), isTrue);
      await slicer.choosePrinter('tested');
      expect(await slicer.dropMine(ownPrinter()), isTrue);
      expect(slicer.myPrinters, isEmpty);
      expect(await slicer.openPrint(id), isTrue);
      expect((slicer.printer!.id, slicer.printer!.maxNozzleC, slicer.setupNotice), ('my-a', 260, null));
      await slicer.slice();
      expect(server.orders.last['printer'], ownPrinter().toOrder());
    });

    test("a print takes the device's printer when that was put right since", () async {
      await slicer.keepMine(ownPrinter());
      await slicer.choosePrinter('my-a');
      await open();
      await saved();
      final id = (await slicer.recentPrints()).prints.single.id;
      await slicer.newPrint();
      await slicer.choosePrinter('tested');
      await slicer.keepMine(ownPrinter(nozzleC: 230));
      await slicer.openPrint(id);
      expect(slicer.printer!.maxNozzleC, 230);
    });

    test('a print that was tampered with to go hotter is not opened', () async {
      await slicer.keepMine(ownPrinter());
      await slicer.choosePrinter('my-a');
      await open();
      await saved();
      final json = printJson();
      ((json['setup'] as Map)['printer'] as Map)['own']['max_nozzle_c'] = 400;
      printFile().writeAsStringSync(jsonEncode(json));
      server.own.clear();
      await restart();
      expect(slicer.parts, isEmpty);
      expect((await slicer.recentPrints()).unreadable, 1);
      expect(server.own.where((p) => p['max_nozzle_c'] == 400), isEmpty);
    });

    test('a server that does not take them: its base is chosen, it says so, and the print stays as it was', () async {
      await slicer.keepMine(ownPrinter(base: 'round'));
      await slicer.choosePrinter('my-a');
      await open();
      await saved();
      final before = printFile().readAsStringSync();
      server.features.remove(kOwnProfilesFeature);
      await restart();
      expect(slicer.takesOwn, isFalse);
      expect(slicer.printer!.id, 'round');
      expect(slicer.setupNotice, contains('Shed printer'));
      await saved();
      expect(printFile().readAsStringSync(), before);
    });

    test('nor when no print was open, and then with the same settings for the part', () async {
      await slicer.keepMine(ownPrinter(base: 'round'));
      await slicer.choosePrinter('my-a');
      slicer
        ..setSetting('hole_size_mm', 0.2)
        ..setSetting(SettingName.speed, 140);
      await saved();
      server.features.remove(kOwnProfilesFeature);
      await restart();
      expect((slicer.printer!.id, slicer.setting('hole_size_mm')), ('round', 0.2));
      expect(slicer.number(SettingName.speed), isNot(140), reason: 'that was for the other');
      expect(slicer.setupNotice, contains('Shed printer'));
    });

    test('a server that once does not say what it can keeps it', () async {
      await slicer.keepMine(ownPrinter());
      await slicer.choosePrinter('my-a');
      slicer.setSetting('hole_size_mm', 0.2);
      server.instead['GET /health'] = [http.Response('', 503)];
      await restart();
      expect((slicer.printer!.id, slicer.setting('hole_size_mm'), slicer.setupNotice), ('my-a', 0.2, null));
    });

    test('nor is one that has no way in for it, when it did not say so', () async {
      await slicer.keepMine(ownPrinter(base: 'round'));
      await slicer.choosePrinter('my-a');
      server.instead['GET /health'] = [http.Response('', 404)];
      server.instead['POST /printer'] = [http.Response('', 405)];
      await restart();
      expect((slicer.stage, slicer.printer!.id), (SlicerStage.ready, 'round'));
      expect(slicer.setupNotice, contains('Shed printer'));
    });

    test('changed, what was typed for the old one goes, but not for a new name or size', () async {
      await slicer.keepMine(ownPrinter());
      await slicer.choosePrinter('my-a');
      slicer
        ..setSetting(SettingName.speed, 140)
        ..setSetting('hole_size_mm', 0.2);
      await slicer.keepMine(ownPrinter(name: 'Loft', width: 290));
      expect(slicer.number(SettingName.speed), 140);
      await slicer.keepMine(ownPrinter(speed: 100));
      expect((slicer.isLocked(SettingName.speed), slicer.setting('hole_size_mm')), (false, 0.2));
    });

    test('a print made with it as it was does not carry its speed over', () async {
      await slicer.keepMine(ownPrinter());
      await slicer.choosePrinter('my-a');
      await open();
      slicer.setSetting(SettingName.speed, 140);
      await saved();
      final id = (await slicer.recentPrints()).prints.single.id;
      await slicer.newPrint();
      await slicer.keepMine(ownPrinter(speed: 100));
      await slicer.openPrint(id);
      expect((slicer.printer!.own!.numbers['max_speed_mm_s'], slicer.isLocked(SettingName.speed)), (100, false));
    });

    test('one the server refuses at the start does not lock the screen', () async {
      await slicer.keepMine(ownPrinter());
      await slicer.choosePrinter('my-a');
      server.instead['POST /printer'] = [FakeSlicer.refusal('over_temperature', message: 'Too hot.')];
      await restart();
      expect((slicer.stage, slicer.printer!.id), (SlicerStage.ready, 'tested'));
      expect(slicer.setupNotice, contains('Shed printer'));
    });

    test('with no server the plate is shown for it', () async {
      await slicer.keepMine(ownPrinter());
      await slicer.choosePrinter('my-a');
      await open(x: 280);
      await saved();
      server.instead['GET /info'] = [http.Response('', 503)];
      await restart();
      expect((slicer.offline != null, slicer.printer!.id, slicer.misplaced.length), (true, 'my-a', 0));
      await slicer.start();
      expect((slicer.offline, slicer.printer!.id), (null, 'my-a'));
    });
  });

  group("a filament of the user's own", () {
    test('stands among those of its printer, is sent whole, and gives its own temperatures', () async {
      await slicer.keepMine(ownFilament());
      expect(slicer.filaments.map((f) => f.id), contains('my-f'));
      await slicer.chooseFilament('my-f');
      expect((slicer.filament!.name, slicer.filament!.type, slicer.number(SettingName.nozzle)), ('Shed PLA', 'PLA', 205));
      await open();
      await slicer.slice();
      expect(server.orders.last['filament'], ownFilament().toOrder());
      expect(server.orders.last['printer'], 'tested');
      await slicer.keepMine(ownFilament(nozzle: 215));
      expect((slicer.number(SettingName.nozzle), slicer.canSave), (215, false));
      await slicer.choosePrinter('square');
      expect(slicer.filaments.map((f) => f.id), isNot(contains('my-f')), reason: 'this printer has nothing it is based on');
    });

    test('changed, what was typed for the old one goes', () async {
      await slicer.keepMine(ownFilament());
      await slicer.chooseFilament('my-f');
      slicer
        ..setSetting(SettingName.nozzle, 230)
        ..setSetting('fan_percent', 30)
        ..setSetting('hole_size_mm', 0.2);
      await slicer.keepMine(ownFilament(name: 'Loft PLA'));
      expect(slicer.number(SettingName.nozzle), 230);
      await slicer.keepMine(ownFilament(nozzle: 200));
      expect((slicer.number(SettingName.nozzle), slicer.setting('fan_percent'), slicer.setting('hole_size_mm')), (200, 100, 0.2));
    });

    test('a server that does not take it: its base, and it says so', () async {
      await slicer.keepMine(ownFilament());
      await slicer.chooseFilament('my-f');
      server.features.remove(kOwnProfilesFeature);
      await restart();
      expect(slicer.filament!.id, 'pla');
      expect(slicer.setupNotice, contains('Shed PLA'));
    });

    test('a print keeps it after it was deleted', () async {
      await slicer.keepMine(ownFilament());
      await slicer.chooseFilament('my-f');
      await open();
      await saved();
      final id = (await slicer.recentPrints()).prints.single.id;
      await slicer.newPrint();
      await slicer.chooseFilament('pla');
      expect(await slicer.dropMine(ownFilament()), isTrue);
      expect(slicer.filaments.map((f) => f.id), isNot(contains('my-f')));
      await slicer.openPrint(id);
      expect((slicer.filament!.id, slicer.number(SettingName.nozzle), slicer.setupNotice), ('my-f', 205, null));
    });

    test('refused by the server, its base takes its place', () async {
      await slicer.keepMine(ownFilament());
      await slicer.chooseFilament('my-f');
      await open();
      await saved();
      server.instead['POST /defaults'] = [for (var i = 0; i < 2; i++) FakeSlicer.refusal('over_temperature', message: 'Too hot.')];
      await restart();
      expect((slicer.stage, slicer.printer!.id, slicer.filament!.id, slicer.parts.length), (SlicerStage.ready, 'tested', 'pla', 1));
    });
  });

  test('an older print, with none of this in it, still opens', () async {
    await open();
    await saved();
    final setup = printJson()['setup'] as Map<String, dynamic>;
    expect((setup['printer'] as Map).containsKey('own') || (setup['filament'] as Map).containsKey('own'), isFalse);
    final json = printJson();
    ((json['setup'] as Map)['defaults'] as Map).remove('more');
    (json['setup']['printer'] as Map)
      ..remove('max_speed_mm_s')
      ..remove('max_acceleration_mm_s2');
    printFile().writeAsStringSync(jsonEncode(json));
    server.instead['GET /info'] = [http.Response('', 503)];
    await restart();
    expect((slicer.parts.length, slicer.offline != null, slicer.printer!.id), (1, true, 'tested'));
  });

  test('no order names an own printer or filament by its id', () async {
    await slicer.keepMine(ownPrinter());
    await slicer.keepMine(ownFilament());
    await slicer.choosePrinter('my-a');
    await slicer.chooseFilament('my-f');
    await open();
    await slicer.slice();
    expect([server.orders.last['printer'], server.orders.last['filament']], everyElement(isA<Map<String, dynamic>>()));
    expect(jsonEncode(server.orders), isNot(contains('my-')));
  });
}
