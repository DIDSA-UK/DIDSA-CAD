// With a server, without one, and losing or finding it at each moment: which slicer is used, and that neither ever takes over unasked.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:didsa_cad_client/config.dart';
import 'package:didsa_cad_client/slicer/my_profiles.dart';
import 'package:didsa_cad_client/slicer/offline/mains_power.dart';
import 'package:didsa_cad_client/slicer/offline/offline_api.dart';
import 'package:didsa_cad_client/slicer/offline/offline_profiles.dart';
import 'package:didsa_cad_client/slicer/part_placement.dart';
import 'package:didsa_cad_client/slicer/saved_prints.dart';
import 'package:didsa_cad_client/slicer/slice_runner.dart';
import 'package:didsa_cad_client/slicer/slicer_api.dart';
import 'package:didsa_cad_client/slicer/slicer_controller.dart';
import 'package:didsa_cad_client/slicer/slicer_files.dart';
import 'package:didsa_cad_client/slicer/slicer_part.dart';
import 'package:didsa_cad_client/slicer/slicer_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_offline.dart';
import 'support/fake_slicer.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory folder, kept;
  late FakeSlicer server;
  late FakeOfflineSlicer engine;
  late PrintStore prints;
  late SlicerController slicer;
  var mains = false;

  SlicerController make() => slicer = controllerFor(server, folder,
      prints: prints, pollEvery: const Duration(milliseconds: 1), device: OfflineSlicerApi(slicer: engine, temporaryFolder: () async => folder), onMains: () => mains);

  setUp(() async {
    folder = Directory.systemTemp.createTempSync('slicer-switch-');
    kept = Directory('${folder.path}/kept')..createSync();
    server = FakeSlicer()..features = ['slicer', kSendFeature, kModelFilesFeature, kOwnProfilesFeature];
    engine = FakeOfflineSlicer();
    prints = PrintStore(folder: () async => kept);
    mains = false;
    make();
  });

  tearDown(() async {
    slicer.dispose();
    await prints.settled();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    if (folder.existsSync()) folder.deleteSync(recursive: true);
  });

  /// By the clock: a busy computer may take its time.
  Future<void> until(bool Function() done, {String what = ''}) async {
    final watch = Stopwatch()..start();
    while (!done()) {
      if (watch.elapsed > const Duration(seconds: 20)) fail('waited too long $what');
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  /// Nothing more is going to happen by itself.
  Future<void> quiet() => Future<void>.delayed(const Duration(milliseconds: 60));

  Future<PlatePart> open({double x = 30, double y = 20, double z = 10, String name = 'bracket.stl'}) async {
    final file = File('${folder.path}/$name')..writeAsBytesSync(boxStl(x, y, z));
    expect(await slicer.openFile(path: file.path, name: name, extension: 'stl', askUnit: (_) async => null), isTrue);
    return slicer.parts.last;
  }

  Future<void> restart() async {
    slicer.dispose();
    await prints.settled();
    prints = PrintStore(folder: () async => kept);
    make();
    await slicer.start();
  }

  /// The server's address stays, and nothing answers there.
  void lose() {
    final gone = Uint8List(0);
    for (final key in ['GET /info', 'GET /jobs/*', 'POST /jobs', 'POST /models', 'GET /printers', 'GET /health', 'GET /defaults']) {
      server.instead[key] = [for (var i = 0; i < 200; i++) http.Response.bytes(gone, 502)];
    }
  }

  void find() => server.instead.clear();

  Future<void> forget() async {
    SharedPreferences.setMockInitialValues({});
    await ApiConfig.load();
  }

  group('no server from the start', () {
    test('the app slices by itself, says so, and a file comes out', () async {
      await useFakeServer(connected: false);
      await slicer.start();
      expect((slicer.stage, slicer.onDevice, slicer.offline, slicer.info!.engine), (SlicerStage.ready, true, null, 'Kiri:Moto'));
      expect((slicer.printer!.id, slicer.filament!.id, slicer.serverProblem!.code), (kOfflineEnder, 'offline-pla', kNoServer));
      expect((slicer.offersWaysUp, slicer.takesDesigns, slicer.offersArrange, slicer.takesOwn, slicer.offersDevice), (false, false, true, true, false));
      await open();
      // The time of the stop chosen comes by itself, and only that one's.
      await until(() => slicer.canSave);
      await quiet();
      expect(engine.asked, hasLength(1));
      expect(slicer.timeStops.where((s) => s.real), hasLength(1));
      expect(slicer.timeStops.every((s) => s.seconds != null), isTrue);
      expect(slicer.result!.notes.first, '$kNotYetPrinted.');
      expect(slicer.fileFacts!.notes, slicer.result!.notes);
      final file = await slicer.fetchFile();
      expect(file!.readAsStringSync(), contains(';LAYER_CHANGE'));
      expect(server.calls, isEmpty);
    });

    test('on mains power the other stops follow, unless one takes long', () async {
      await useFakeServer(connected: false);
      mains = true;
      await slicer.start();
      await open();
      await until(() => slicer.timeStops.every((s) => s.real));
      expect(engine.mostAtOnce, 1);
    });

    test('its choice is kept apart from what was chosen with the server', () async {
      await useFakeServer();
      await slicer.start();
      await slicer.choosePrinter('round');
      final before = slicer.store.choice;
      await forget();
      SharedPreferences.setMockInitialValues({'slicer_choice': '{"printer":"round","printer_name":"${before.printerName}","changed":{"infill_percent":40}}'});
      slicer.dispose();
      make();
      await slicer.start();
      // It knows only that they have a printer it does not know: it asks, and takes none in its place.
      expect((slicer.stage, slicer.onDevice, slicer.printer), (SlicerStage.unavailable, true, null));
      expect(slicer.setupProblem!.code, kOnlyOnServer);
      expect(slicer.setupProblem!.message, contains('Acme Disc 0.4 nozzle'));
      // Trying the server in vain changes nothing about that.
      await slicer.start();
      expect((slicer.stage, slicer.setupProblem!.code), (SlicerStage.unavailable, kOnlyOnServer));
      await slicer.start(printer: kOfflineEnder, device: true);
      expect((slicer.stage, slicer.printer!.id, slicer.number(SettingName.infill)), (SlicerStage.ready, kOfflineEnder, 15.0));
      slicer.setSetting(SettingName.infill, 55.0);
      expect((slicer.store.choice.printer, slicer.store.offlineChoice.printer), ('round', kOfflineEnder));
      await restart();
      expect((slicer.stage, slicer.printer!.id, slicer.number(SettingName.infill)), (SlicerStage.ready, kOfflineEnder, 55.0));
    });
  });

  group('the server goes', () {
    setUp(() => useFakeServer());

    test('before the slicer is opened: the app slices, and says why', () async {
      lose();
      await slicer.start();
      expect((slicer.stage, slicer.onDevice, slicer.serverProblem!.code), (SlicerStage.ready, true, kNoAnswer));
    });

    test('with a server that has no slicer, too', () async {
      server.installed = false;
      await slicer.start();
      expect((slicer.stage, slicer.onDevice, slicer.serverProblem!.code), (SlicerStage.ready, true, 'not_installed'));
    });

    test('with a result on the screen: it stays, and nothing changes over by itself', () async {
      await slicer.start();
      await open();
      await slicer.slice();
      final result = slicer.result;
      expect(result!.notes, isEmpty);
      lose();
      await slicer.start(); // Try again
      await quiet();
      expect((slicer.onDevice, slicer.offersDevice, identical(slicer.result, result), slicer.info!.engine), (false, true, true, 'OrcaSlicer'));
      expect(slicer.offline!.code, kNoAnswer);
      expect(engine.asked, isEmpty);
      find();
      await slicer.start();
      expect((slicer.offline, slicer.canSave), (null, true));
    });

    for (final moment in ['sending', 'slicing', 'after it failed']) {
      test('$moment: the app can take over when the user says so, on the same plate', () async {
        await slicer.start();
        final part = await open();
        final sent = Completer<void>();
        Future<void>? slice;
        switch (moment) {
          case 'sending':
            server.hold['POST /models'] = sent.future;
            slice = slicer.slice();
            await until(() => server.calls.contains('POST /models'));
          case 'slicing':
            server.runsFor = 100000;
            slice = slicer.slice();
            await until(() => slicer.phase == SlicePhase.slicing);
            lose();
          case _:
            lose();
            await slicer.slice();
            expect((slicer.sliceProblem!.code, slicer.onDevice, slicer.offersDevice), (kNoAnswer, false, true));
        }
        await slicer.useDevice();
        sent.complete();
        await slice;
        await quiet();
        expect((slicer.onDevice, slicer.stage, slicer.slicing, slicer.result, slicer.sliceProblem), (true, SlicerStage.ready, false, null, null));
        expect(slicer.parts.single, part);
        // Nothing of the server's is left on the model.
        expect(part.model.modelId, isNull);
        // The printer is the server's: said, and no other is chosen.
        expect((slicer.offline!.code, slicer.printer!.id, slicer.canSlice), (kOnlyOnServer, 'tested', false));
        expect(slicer.offline!.message, contains(testedName));
        await quiet();
        expect(engine.asked, isEmpty);
        await slicer.choosePrinter(kOfflineEnder);
        expect((slicer.offline, slicer.canSlice, slicer.filament!.id), (null, true, 'offline-pla'));
        await slicer.slice();
        expect((slicer.canSave, slicer.result!.notes.length, slicer.info!.engine), (true, 1, 'Kiri:Moto'));
      });
    }

    test('what was set by hand and cannot be followed is named before it goes', () async {
      server.more = {...kMadeUpSettings, 'support_shape': {'value': 'grid', 'choices': ['grid', 'tree']}};
      await slicer.start();
      await open();
      slicer.setSettings({'outer_wall_line_mm': 0.5, 'infill_pattern': 'gyroid', 'hole_size_mm': 0.2, SettingName.infill: 30.0});
      await slicer.useDevice();
      final lost = await slicer.lostWith(kOfflineEnder);
      expect(lost.keys, unorderedEquals(['Outer wall lines', 'Infill pattern'].map((label) => anyOf(label, isA<String>()))));
      expect(lost, hasLength(2));
      expect(lost.values, contains('All lines are as wide as the nozzle.'));
      // Asking changes nothing.
      expect(slicer.setting('outer_wall_line_mm'), 0.5);
      await slicer.choosePrinter(kOfflineEnder);
      expect((slicer.isChanged('infill_pattern'), slicer.setting('hole_size_mm'), slicer.setting(SettingName.infill)), (false, 0.2, 30.0));
      expect(slicer.settings.containsKey('outer_wall_line_mm'), isFalse);
    });

    test('a gap to close, which only the server knows, waits in the print until the server is back', () async {
      server.more = {...kMadeUpSettings};
      await slicer.start();
      await open();
      slicer.setSetting('closed_gap_mm', 0.3);
      await slicer.useDevice();
      expect(await slicer.lostWith(kOfflineEnder), {'Close gaps up to': 'Every gap stays as wide as it is in the design. What you set comes back when you slice on the server again.'});
      await slicer.choosePrinter(kOfflineEnder);
      expect((slicer.offeredFor('closed_gap_mm'), slicer.settings.containsKey('closed_gap_mm')), (null, false));
      await slicer.slice();
      expect((slicer.canSave, slicer.sliceProblem), (true, null));
      // Also past the end of the app.
      lose();
      await restart();
      expect((slicer.onDevice, slicer.parts.length, slicer.settings.containsKey('closed_gap_mm')), (true, 1, false));
      expect(slicer.setupNotice, contains('Close gaps up to'));
      find();
      await slicer.start();
      expect((slicer.onDevice, slicer.setting('closed_gap_mm')), (false, 0.3));
      expect(slicer.setupNotice ?? '', isNot(contains('Close gaps up to')));
      await slicer.slice();
      expect((server.orders.last['settings'] as Map)['closed_gap_mm'], 0.3);
    });

    test('and so is everything else that goes with the old printer', () async {
      await slicer.start();
      await open();
      slicer
        ..chooseTime(-1)
        ..setSettings({SettingName.nozzle: 195.0, SettingName.speed: 41.0, SettingName.infill: 30.0});
      await slicer.useDevice();
      final before = Map.of(slicer.settings), lost = await slicer.lostWith(kOfflineEnder);
      expect(lost.keys.where((label) => label != 'Print time'), hasLength(2));
      await slicer.choosePrinter(kOfflineEnder);
      expect((slicer.setting(SettingName.nozzle) == before[SettingName.nozzle], slicer.isChanged(SettingName.speed), slicer.number(SettingName.infill)), (false, false, 30.0));
    });
  });

  group('a server is there again', () {
    test('on an empty plate: with the printer of their own that they had there, as they left it', () async {
      await useFakeServer();
      await slicer.start();
      final mine = MyPrinter(id: 'my-1', name: 'Mine', base: 'tested', confirmed: true, numbers: const {
        'width_mm': 180, 'depth_mm': 180, 'height_mm': 150, 'nozzle_mm': 0.4, 'max_nozzle_c': 240, 'max_bed_c': 80, 'max_speed_mm_s': 100, 'max_acceleration_mm_s2': 800, //
      });
      await slicer.keepMine(mine);
      await slicer.choosePrinter('my-1');
      slicer.setSetting(SettingName.infill, 45.0);
      lose();
      await slicer.useDevice();
      await slicer.choosePrinter(kOfflineEnder);
      slicer.setSetting(SettingName.infill, 10.0);
      find();
      await slicer.lookForServer();
      expect((slicer.onDevice, slicer.printer!.id, slicer.number(SettingName.infill), slicer.store.choice.printer), (false, 'my-1', 45.0, 'my-1'));
      // With something on the plate, that keeps its settings, and still gets their own printer.
      lose();
      await slicer.useDevice();
      await slicer.choosePrinter(kOfflineEnder);
      await open();
      find();
      await slicer.start();
      expect((slicer.onDevice, slicer.printer!.id, slicer.store.choice.printer), (false, 'my-1', 'my-1'));
    });

    test('with a part on the plate: what they had chosen for the server is not forgotten for it', () async {
      await useFakeServer();
      await slicer.start();
      await slicer.chooseFilament('petg');
      slicer.setSetting(SettingName.infill, 45.0);
      final theirs = slicer.store.choice;
      expect((theirs.filament, theirs.changed[SettingName.infill]), ('petg', 45.0));
      lose();
      await slicer.useDevice();
      await slicer.choosePrinter(kOfflineEnder);
      await slicer.chooseFilament('offline-pla');
      slicer.setSetting(SettingName.infill, 10.0);
      final part = await open();
      find();
      await slicer.start();
      // The part keeps its plastic: nobody asked for another.
      expect((slicer.onDevice, slicer.printer!.id, slicer.filament!.type, slicer.number(SettingName.infill)), (false, theirs.printer, 'PLA', 10.0));
      slicer
        ..select(part)
        ..turnTo(30);
      final now = slicer.store.choice;
      expect((now.printer, now.filament, now.quality), (theirs.printer, theirs.filament, theirs.quality));
      expect(now.changed, theirs.changed);
      // Nor did anybody choose it when the app is started anew, and the same plate comes back by itself.
      await restart();
      expect((slicer.parts.length, slicer.filament!.type, slicer.number(SettingName.infill)), (1, 'PLA', 10.0));
      final later = slicer.store.choice;
      expect((later.printer, later.filament, later.quality), (theirs.printer, theirs.filament, theirs.quality));
      expect(later.changed, theirs.changed);
      // Until they say otherwise.
      slicer.setSetting(SettingName.infill, 20.0);
      expect((slicer.store.choice.filament, slicer.store.choice.changed[SettingName.infill]), (slicer.filament!.id, 20.0));
    });

    test('with a part of the plastic they use there: with their filament', () async {
      await useFakeServer();
      await slicer.start();
      await slicer.chooseFilament('petg');
      lose();
      await slicer.useDevice();
      await slicer.choosePrinter(kOfflineEnder);
      await slicer.chooseFilament('offline-petg');
      await open();
      find();
      await slicer.start();
      expect((slicer.onDevice, slicer.filament!.id), (false, 'petg'));
    });

    test('what the other slicer said about supports goes with it', () async {
      await useFakeServer(connected: false);
      await slicer.start();
      await open();
      await slicer.slice();
      expect(slicer.supportsNeeded, isFalse);
      SharedPreferences.setMockInitialValues({'server_url': 'https://slicer.test', 'api_key': 'key'});
      await ApiConfig.load();
      server.features = ['slicer']; // it slices nothing by itself
      await slicer.start();
      expect((slicer.onDevice, slicer.supportsNeeded), (false, null));
    });

    test('it goes again on the way back: neither gets the settings of the other', () async {
      await useFakeServer();
      await slicer.start();
      slicer.setSetting(SettingName.nozzle, 222.0);
      lose();
      await slicer.useDevice();
      await slicer.choosePrinter(kOfflineEnder);
      slicer.setSetting(SettingName.infill, 10.0);
      find();
      final gone = [for (var i = 0; i < 50; i++) http.Response('', 502)];
      server.instead['GET /defaults'] = gone;
      await slicer.lookForServer();
      expect((slicer.onDevice, slicer.stage, slicer.offersDevice), (false, SlicerStage.unavailable, true));
      await slicer.start(device: true);
      expect((slicer.printer!.id, slicer.isChanged(SettingName.nozzle), slicer.number(SettingName.infill)), (kOfflineEnder, false, 10.0));
      server.instead['GET /defaults'] = gone;
      await slicer.lookForServer();
      find();
      await slicer.start(); // Try again
      expect((slicer.printer!.id, slicer.number(SettingName.nozzle), slicer.setupNotice), ('tested', 222.0, null));
    });

    test('a printer of their own that it will not have: one of its own takes over, with a word', () async {
      await useFakeServer(connected: false);
      await slicer.start();
      await open();
      // Based on a printer of the app's, so no server knows it.
      final mine = MyPrinter(id: 'my-1', name: 'Mine', base: kOfflineEnder, confirmed: true, numbers: const {
        'width_mm': 180, 'depth_mm': 180, 'height_mm': 150, 'nozzle_mm': 0.4, 'max_nozzle_c': 240, 'max_bed_c': 80, 'max_speed_mm_s': 100, 'max_acceleration_mm_s2': 800, //
      });
      await slicer.keepMine(mine);
      await slicer.store.setChoice(const SlicerChoice(printer: 'my-1', printerName: 'Mine'));
      // The server is connected; what the app remembers stays.
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('server_url', 'https://slicer.test');
      await prefs.setString('api_key', 'key');
      await ApiConfig.load();
      await slicer.start();
      expect(slicer.store.choice.printer, isNot('my-1')); // so it was asked for, and refused
      expect((slicer.onDevice, slicer.offline, slicer.printer!.id), (false, null, 'tested'));
      expect(slicer.setupNotice, isNotNull);
    });

    test('while the app is slicing: looking for it only says so', () async {
      await useFakeServer();
      lose();
      await slicer.start();
      await open();
      engine.hold = Completer();
      final slice = slicer.slice();
      await until(() => engine.runs.isNotEmpty);
      find();
      await slicer.lookForServer();
      expect((slicer.onDevice, slicer.slicing, slicer.serverIsBack, engine.runs.single.stopped), (true, true, true, false));
      engine.hold!.complete();
      await slice;
      expect((slicer.canSave, slicer.serverIsBack), (true, true));
    });

    test('after changing over by hand, why is remembered, and so is that it is back', () async {
      await useFakeServer();
      await slicer.start();
      await open();
      lose();
      await slicer.slice();
      await slicer.useDevice();
      await slicer.choosePrinter(kOfflineEnder);
      expect((slicer.offline, slicer.serverProblem!.code), (null, kNoAnswer));
      await slicer.slice();
      find();
      await slicer.lookForServer();
      await slicer.start(device: true);
      expect((slicer.onDevice, slicer.serverIsBack), (true, true));
    });

    test('with a result on the screen it is only said; without one it is used', () async {
      await useFakeServer(connected: false);
      await slicer.start();
      await slicer.lookForServer();
      expect((slicer.onDevice, slicer.serverIsBack), (true, false));
      await open();
      await slicer.slice();
      final result = slicer.result;
      SharedPreferences.setMockInitialValues({'server_url': 'https://slicer.test', 'api_key': 'key'});
      await ApiConfig.load();
      await slicer.lookForServer();
      expect((slicer.onDevice, slicer.serverIsBack, identical(slicer.result, result), slicer.canSave), (true, true, true, true));
      await slicer.start(); // the user says yes
      expect((slicer.onDevice, slicer.serverIsBack, slicer.serverProblem, slicer.result, slicer.info!.engine), (false, false, null, null, 'OrcaSlicer'));
      expect((slicer.parts.length, slicer.stage, slicer.printer!.id), (1, SlicerStage.ready, 'tested'));
      expect(slicer.setupNotice, contains('Ender-3 V2 Neo'));
      await slicer.slice();
      expect((slicer.canSave, slicer.result!.notes.length), (true, 0));
    });

    test('while the app is slicing: its run is ended, and only then', () async {
      await useFakeServer();
      lose();
      await slicer.start();
      await open();
      engine.hold = Completer();
      final slice = slicer.slice();
      await until(() => engine.runs.isNotEmpty);
      await slicer.start(); // still gone
      expect((slicer.onDevice, slicer.slicing, engine.runs.single.stopped), (true, true, false));
      find();
      await slicer.start();
      await slice;
      expect((slicer.onDevice, slicer.slicing, engine.runs.single.stopped), (false, false, true));
    });
  });

  group('saved plates', () {
    test('one of the app\'s own opens although the printer chosen last is not here', () async {
      await useFakeServer(connected: false);
      await slicer.start();
      await open();
      final id = (await slicer.recentPrints()).prints.single.id;
      await prints.settled();
      SharedPreferences.setMockInitialValues({'slicer_choice': '{"printer":"round","printer_name":"Acme Disc"}'});
      await ApiConfig.load();
      await restart();
      expect((slicer.stage, slicer.printer), (SlicerStage.unavailable, null));
      expect(await slicer.openPrint(id), isTrue);
      expect((slicer.stage, slicer.offline, slicer.printer!.id, slicer.canSlice), (SlicerStage.ready, null, kOfflineEnder, true));
    });

    test('made with a server, opened without one: as it was, for its own printer, and not sliced', () async {
      await useFakeServer();
      await slicer.start();
      final part = await open();
      slicer
        ..select(part)
        ..turnTo(30);
      final id = slicer.printId ?? (await slicer.recentPrints()).prints.single.id;
      await prints.settled();
      final written = File('${kept.path}/$id/print.json');
      final chosen = slicer.store.choice.printer;
      lose();
      await restart();
      expect((slicer.onDevice, slicer.stage, slicer.printer!.id, slicer.offline!.code, slicer.canSlice), (true, SlicerStage.ready, 'tested', kOnlyOnServer, false));
      expect(slicer.parts.single.placement.turn, 30);
      await slicer.slice();
      await quiet();
      expect(engine.asked, isEmpty);
      // Moved, it is still the server's print, and nothing was chosen for next time.
      slicer
        ..select(slicer.parts.single)
        ..turnTo(45);
      await until(() => written.readAsStringSync().contains('45'));
      expect(written.readAsStringSync(), contains(testedName));
      expect((slicer.store.offlineChoice.printer, slicer.store.choice.printer), (null, chosen));
      await slicer.choosePrinter(kOfflineEnder);
      await slicer.slice();
      expect((slicer.canSave, slicer.parts.single.placement.turn), (true, 45));
    });

    test('made without a server: comes back without one, and with one is shown for another printer and left as it was', () async {
      await useFakeServer(connected: false);
      await slicer.start();
      await open();
      slicer.setSetting(SettingName.infill, 33.0);
      final id = (await slicer.recentPrints()).prints.single.id;
      await restart();
      expect((slicer.printer!.id, slicer.offline, slicer.canSlice, slicer.number(SettingName.infill)), (kOfflineEnder, null, true, 33.0));
      await slicer.slice();
      expect(slicer.canSave, isTrue);
      await prints.settled();
      final written = File('${kept.path}/$id/print.json').readAsStringSync();
      SharedPreferences.setMockInitialValues({'server_url': 'https://slicer.test', 'api_key': 'key', 'slicer_open_print': id, 'slicer_choice': '{"printer":"round"}'});
      await ApiConfig.load();
      await restart();
      expect((slicer.onDevice, slicer.printer!.id, slicer.parts.length), (false, 'round', 1));
      expect(slicer.setupNotice, contains('this server'));
      await quiet();
      expect(File('${kept.path}/$id/print.json').readAsStringSync(), written);
    });

    test('from one of each kind to the other', () async {
      await useFakeServer();
      await slicer.start();
      await open(name: 'served.stl');
      final served = (await slicer.recentPrints()).prints.single.id;
      lose();
      await slicer.useDevice();
      expect(await slicer.newPrint(), isTrue);
      await slicer.choosePrinter(kOfflineEnder);
      await open(name: 'own.stl');
      final own = slicer.printId ?? (await slicer.recentPrints()).prints.firstWhere((p) => p.id != served).id;
      expect(await slicer.openPrint(served), isTrue);
      expect((slicer.offline!.code, slicer.printer!.id, slicer.parts.single.name), (kOnlyOnServer, 'tested', 'served.stl'));
      expect(await slicer.openPrint(own), isTrue);
      expect((slicer.offline, slicer.printer!.id, slicer.parts.single.name, slicer.canSlice), (null, kOfflineEnder, 'own.stl', true));
    });
  });

  group('the plate without a server', () {
    setUp(() async {
      await useFakeServer(connected: false);
      await slicer.start();
    });

    bool apart() => slicer.plates.every((plate) => plate.parts.every((part) => part.problem == null));

    test('Arrange: the largest first, kept ones stay, more plates when full, one undo step', () async {
      final small = await open(x: 40, y: 40, name: 'small.stl');
      slicer.keepHere(small, true);
      final at = small.placement;
      for (var i = 0; i < 3; i++) {
        await open(x: 150, y: 120, name: 'large.stl');
      }
      expect(apart(), isFalse);
      final plates = slicer.plates.length;
      await slicer.arrange();
      expect((apart(), slicer.partsInAll, small.placement.sameAs(at), slicer.arranging), (true, 4, true, false));
      expect(slicer.plates.length, greaterThan(plates));
      expect(slicer.parts, contains(small));
      slicer.undo();
      expect((slicer.plates.length, apart()), (plates, false));
    });

    test('Arrange: one too large for the plate is named, and nothing moves', () async {
      await open(name: 'small.stl');
      final large = await open(x: 300, y: 20, z: 5, name: 'long.stl');
      final at = [for (final part in slicer.parts) part.placement];
      await slicer.arrange();
      expect(slicer.toolProblem, contains(large.name));
      expect([for (final part in slicer.parts) part.placement], at);
      expect(slicer.arranging, isFalse);
    });

    test('Arrange: all 200 parts, on four plates or more, soon enough', () async {
      final part = await open(x: 12, y: 12);
      slicer
        ..select(part)
        ..chooseTool(PartTool.copies)
        ..chooseCopies(way: CopyWay.number, count: 199)
        ..addCopies();
      final watch = Stopwatch()..start();
      await slicer.arrange(all: true);
      expect((slicer.partsInAll, apart(), slicer.plates.every((plate) => plate.parts.length <= kMostOnPlate)), (200, true, true));
      expect(watch.elapsed, lessThan(const Duration(seconds: 30)));
    });

    test('Arrange can be stopped', () async {
      await open(name: 'a.stl');
      await open(name: 'b.stl');
      final at = [for (final part in slicer.parts) part.placement];
      final work = slicer.arrange();
      expect(slicer.arranging, isTrue);
      slicer.cancelArrange();
      await work;
      expect((slicer.arranging, [for (final part in slicer.parts) part.placement].toString()), (false, at.toString()));
    });

    test('parts that overlap are never handed to the slicer; several that do not go as one', () async {
      final a = await open(name: 'a.stl'), b = await open(name: 'b.stl');
      await until(() => slicer.canSave);
      expect(engine.asked.last.parts, 2);
      final before = engine.asked.length;
      slicer
        ..select(b)
        ..moveTo(x: a.placement.x + 5, y: a.placement.y);
      expect((b.problem, slicer.canSlice), (PlateProblem.overlap, false));
      await slicer.slice();
      await quiet();
      expect(engine.asked, hasLength(before));
      await expectLater(slicer.trySettings(SliceRun(), {SettingName.infill: 20.0}), throwsA(isA<SlicerApiException>()));
      await slicer.arrange();
      await until(() => slicer.canSave);
    });

    test("an AI's settings: tried here, and one the offline slicer does not have is refused", () async {
      await open();
      await until(() => slicer.canSave);
      expect(slicer.checkSettings({'support_shape': 'tree', SettingName.infill: 20.0}).keys, ['support_shape']);
      final trial = await slicer.trySettings(SliceRun(), {SettingName.infill: 20.0, 'fan_percent': 60.0});
      expect((engine.asked.last.settings['fan_percent'], slicer.number(SettingName.infill)), (60.0, 15.0));
      expect(slicer.useTrial(trial), isTrue);
      expect((slicer.canSave, slicer.number(SettingName.infill)), (true, 20.0));
    });

    test('printers of their own: one based on ours works, one based on the server\'s says why', () async {
      MyPrinter own(String id, String base) => MyPrinter(id: id, name: 'Mine $id', base: base, confirmed: true, numbers: const {
            'width_mm': 180, 'depth_mm': 180, 'height_mm': 150, 'nozzle_mm': 0.4, 'max_nozzle_c': 240, 'max_bed_c': 80, 'max_speed_mm_s': 100, 'max_acceleration_mm_s2': 800, //
          });
      final here = own('my-1', kOfflineEnder), theirs = own('my-2', 'tested');
      await slicer.tryMine(here);
      await slicer.keepMine(here);
      await slicer.keepMine(theirs);
      expect([for (final p in slicer.myPrintersHere) p.id], ['my-1']);
      await slicer.choosePrinter('my-1');
      await open();
      await slicer.slice();
      expect((slicer.canSave, engine.asked.last.printer == kOfflineEnder), (true, false));
      await slicer.choosePrinter('my-2');
      expect(slicer.setupProblem!.message, contains('only the server knows'));
      expect(slicer.printer!.id, 'my-1');
      slicer.dropSetupProblem();
      // And with a server, the one based on ours.
      SharedPreferences.setMockInitialValues({'server_url': 'https://slicer.test', 'api_key': 'key'});
      await ApiConfig.load();
      await slicer.start();
      expect((slicer.onDevice, slicer.printer!.id), (false, 'tested'));
    });
  });

  group('the offline slicer as an API', () {
    late OfflineSlicerApi api;
    late String model;
    setUp(() async {
      api = OfflineSlicerApi(slicer: engine, temporaryFolder: () async => folder);
      model = (await api.addModel(File('${folder.path}/m.stl')..writeAsBytesSync(boxStl(20, 20, 5)))).id;
    });
    tearDown(() => api.close());

    SliceOrder order({bool background = false, Object printer = kOfflineEnder, Object filament = 'offline-pla', Map<String, Object> settings = const {}, String? of}) => SliceOrder(
          printer: printer,
          filament: filament,
          quality: 'offline-standard',
          settings: settings,
          items: [SliceItem(modelId: of ?? model, matrix: const [1, 0, 0, 100, 0, 1, 0, 100, 0, 0, 1, 0])],
          background: background,
        );
    Matcher refuses(String code) => throwsA(isA<SlicerApiException>().having((e) => e.code, 'code', code));
    Future<SliceJobState> state(String id) async => (await api.job(id)).state;
    Future<void> ended(String id) async {
      final watch = Stopwatch()..start();
      while (const {SliceJobState.queued, SliceJobState.running}.contains(await state(id))) {
        if (watch.elapsed > const Duration(seconds: 20)) fail('waited too long');
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    }

    test('one at a time, first what somebody waits for; a job dropped is stopped', () async {
      engine.hold = Completer();
      final first = await api.addJob(order(background: true, settings: {SettingName.infill: 1}));
      final second = await api.addJob(order(background: true, settings: {SettingName.infill: 2}));
      final third = await api.addJob(order(background: true, settings: {SettingName.infill: 3}));
      await until(() => engine.runs.isNotEmpty);
      final fourth = await api.addJob(order(settings: {SettingName.infill: 4}));
      // Somebody waits for that one, and nobody for the first: it is stopped, and starts afresh later.
      await until(() => engine.runs.length == 2);
      expect((await state(first), await state(fourth), engine.runs.first.stopped), (SliceJobState.queued, SliceJobState.running, true));
      await api.hurryJob(third);
      final fifth = await api.addJob(order(settings: {SettingName.infill: 5}));
      expect((await state(fourth), await state(third), engine.runs.last.stopped), (SliceJobState.running, SliceJobState.queued, false), reason: 'somebody waits for that too');
      await api.deleteJob(fourth);
      expect(engine.runs.last.stopped, isTrue);
      await expectLater(api.job(fourth), refuses('unknown_job'));
      engine.hold!.complete();
      for (final id in [first, second, third, fifth]) {
        await ended(id);
        expect(await state(id), SliceJobState.done);
      }
      expect([for (final asked in engine.asked) asked.settings[SettingName.infill]], [1, 4, 3, 5, 1, 2]);
      expect(engine.mostAtOnce, 1);
    });

    test('one that gives way and is dropped meanwhile does not come back; one that is hurried makes the other give way', () async {
      engine.hold = Completer();
      final first = await api.addJob(order(background: true, settings: {SettingName.infill: 1}));
      final second = await api.addJob(order(background: true, settings: {SettingName.infill: 2}));
      await until(() => engine.runs.isNotEmpty);
      await api.hurryJob(second);
      await api.deleteJob(first);
      await until(() => engine.runs.length == 2);
      expect((engine.runs.first.stopped, await state(second)), (true, SliceJobState.running));
      engine.hold!.complete();
      await ended(second);
      await quiet();
      expect([for (final asked in engine.asked) asked.settings[SettingName.infill]], [1, 2]);
    });

    test('the file: whole or not at all, and gone with its job', () async {
      final id = await api.addJob(order());
      await ended(id);
      final done = (await api.job(id)).result!, into = File('${folder.path}/out.gcode');
      await expectLater(api.fetchGcode(id, into, expectedBytes: done.gcodeBytes + 1), refuses(kShortFile));
      await quiet();
      expect(into.existsSync(), isFalse);
      await api.fetchGcode(id, into, expectedBytes: done.gcodeBytes);
      expect(into.lengthSync(), done.gcodeBytes);
      await api.deleteJob(id);
      await expectLater(api.fetchGcode(id, into, expectedBytes: done.gcodeBytes), refuses('unknown_job'));
    });

    test('what it does not know is refused before anything runs, and what goes wrong is said', () async {
      await expectLater(api.addJob(order(printer: 'tested')), refuses('unknown_printer'));
      await expectLater(api.addJob(order(filament: 'pla')), refuses('unknown_filament'));
      await expectLater(api.addJob(order(of: 'model-1')), refuses('model_expired'));
      await expectLater(api.addJob(order(printer: const <String, Object>{'base': kOfflineEnder})), refuses('unknown_printer'));
      expect(engine.asked, isEmpty);
      engine.fails = 'too_large';
      final id = await api.addJob(order());
      await ended(id);
      final failed = await api.job(id);
      expect((failed.state, failed.error!.code, failed.error!.message.contains('for the server')), (SliceJobState.failed, 'too_large', false));
      // The next one is not held up by it.
      engine.fails = null;
      final next = await api.addJob(order());
      await ended(next);
      expect(await state(next), SliceJobState.done);
      await expectLater(api.orient(printer: kOfflineEnder, modelId: model), refuses(kNeedsServer));
    });

    test('a day later: its files are not taken for old ones, and one that has gone is sliced again', () async {
      final id = await api.addJob(order());
      await ended(id);
      final size = (await api.job(id)).result!.gcodeBytes, into = File('${folder.path}/late.gcode');
      await clearOldSlicerFiles(folder, DateTime.now().add(const Duration(hours: 25)));
      await api.fetchGcode(id, into, expectedBytes: size);
      expect(into.lengthSync(), size);
      // The system may be less careful.
      for (final ours in folder.listSync().whereType<Directory>().where((d) => d.path.contains('didsa-app-slicer-'))) {
        ours.deleteSync(recursive: true);
      }
      await expectLater(api.fetchGcode(id, into, expectedBytes: size), refuses('unknown_job'));
      final next = await api.addJob(order());
      await ended(next);
      expect(await state(next), SliceJobState.done);
    });

    test('its files go when it is closed', () async {
      final id = await api.addJob(order());
      await ended(id);
      expect(folder.listSync().whereType<Directory>().where((d) => d.path.contains('didsa-app-slicer-')), isNotEmpty);
      api.close();
      await until(() => folder.listSync().whereType<Directory>().where((d) => d.path.contains('didsa-app-slicer-')).isEmpty);
    });
  });

  test('mains power on Linux: a battery that empties says no, a mouse\'s says nothing', () {
    void supply(String name, Map<String, String> says) {
      final at = Directory('${folder.path}/power/$name')..createSync(recursive: true);
      says.forEach((file, text) => File('${at.path}/$file').writeAsStringSync('$text\n'));
    }

    final all = Directory('${folder.path}/power');
    expect(linuxOnMains(all), isFalse);
    supply('AC', {'type': 'Mains', 'online': '1'});
    supply('mouse', {'type': 'Battery', 'scope': 'Device', 'status': 'Discharging'});
    expect(linuxOnMains(all), isTrue);
    supply('BAT0', {'type': 'Battery', 'status': 'Charging'});
    expect(linuxOnMains(all), isTrue);
    supply('BAT0', {'type': 'Battery', 'status': 'Discharging'});
    expect(linuxOnMains(all), isFalse);
  });
}
