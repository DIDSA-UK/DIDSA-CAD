// The slicer screen without a server: what it says it is, what it offers, and the way from opening a part to saving its file.
import 'dart:async';
import 'dart:io';

import 'package:didsa_cad_client/layout/layout_mode.dart';
import 'package:didsa_cad_client/slicer/incoming.dart';
import 'package:didsa_cad_client/slicer/my_profiles.dart';
import 'package:didsa_cad_client/slicer/offline/offline_api.dart';
import 'package:didsa_cad_client/slicer/offline/offline_profiles.dart';
import 'package:didsa_cad_client/slicer/saved_prints.dart';
import 'package:didsa_cad_client/slicer/slicer_controller.dart';
import 'package:didsa_cad_client/slicer/slicer_files.dart';
import 'package:didsa_cad_client/slicer/slicer_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';

import 'support/fake_offline.dart';
import 'support/fake_slicer.dart';
import 'support/waits.dart';

const _phone = Size(400, 860), _pc = Size(1280, 800);

void main() {
  late Directory folder;
  late FakeSlicer server;
  late FakeOfflineSlicer engine;
  late SlicerController slicer;
  late List<String> saved;

  setUp(() {
    folder = Directory.systemTemp.createTempSync('slicer-offline-screen-');
    server = FakeSlicer();
    engine = FakeOfflineSlicer();
    saved = [];
  });
  tearDown(() => folder.deleteSync(recursive: true));

  Finder key(String name) => find.byKey(ValueKey(name));
  Finder says(String place, String words) => find.descendant(of: key(place), matching: find.textContaining(words));
  String title(WidgetTester tester) => tester.widget<Text>(key('which-slicer')).data!;

  /// By the clock: a busy computer may take its time.
  Future<void> until(WidgetTester tester, bool Function() done) async {
    await pumpUntil(tester, done);
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> show(WidgetTester tester, {Size size = _phone, double text = 1, bool connected = false, Map<String, Object> remembered = const {}, SlicerIncoming? incoming, PrintStore? prints}) async {
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await useFakeServer(connected: connected, remembered: remembered);
    slicer = controllerFor(server, folder, prints: prints, pollEvery: const Duration(milliseconds: 50), device: OfflineSlicerApi(slicer: engine, temporaryFolder: () async => folder));
    final layout = LayoutModeController(preference: size == _pc ? LayoutPreference.desktop : LayoutPreference.phone);
    Future<SaveOutcome> keep(File file, String name) async {
      saved.add('$name: ${file.readAsStringSync()}');
      return SaveOutcome.saved;
    }

    await tester.pumpWidget(MaterialApp(
      builder: (context, child) => LayoutModeHost(
        controller: layout,
        child: MediaQuery(data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(text)), child: child!),
      ),
      home: SlicerScreen(
        controller: slicer,
        incoming: incoming,
        httpClient: server.client,
        saveFile: keep,
        shareFile: keep,
        pickModel: () async {
          final file = File('${folder.path}/bracket.stl')..writeAsBytesSync(boxStl(30, 20, 10));
          return (path: file.path, name: 'bracket.stl', extension: 'stl');
        },
      ),
    ));
    await until(tester, () => slicer.stage != SlicerStage.loading);
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() async {
      slicer.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> tap(WidgetTester tester, Finder what) async {
    await tester.ensureVisible(what);
    await tester.pump();
    await tester.tap(what);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> open(WidgetTester tester) async {
    await tap(tester, key('open-first-part'));
    await until(tester, () => slicer.parts.isNotEmpty && !slicer.opening);
  }

  void lose() {
    for (final key in ['GET /info', 'GET /jobs/*', 'POST /jobs', 'POST /models', 'GET /printers', 'GET /health', 'GET /defaults']) {
      server.instead[key] = [for (var i = 0; i < 200; i++) http.Response('', 502)];
    }
  }

  for (final (name, size, text) in [('a phone', _phone, 1.0), ('a phone with large letters', _phone, 1.6), ('a PC', _pc, 1.0)]) {
    testWidgets('no server, on $name: from an empty plate to a saved file, and it says what it is all the way', (tester) async {
      engine.more = const ['Something to know.'];
      await show(tester, size: size, text: text);
      expect(title(tester), 'Offline slicer');
      expect(says('slicing-by', 'Kiri:Moto (GridSpace)'), findsOneWidget);
      expect(find.textContaining('OrcaSlicer'), findsNothing);
      await open(tester);
      await until(tester, () => slicer.canSave);
      expect(tester.widget<Text>(key('offline-note')).data, '$kNotYetPrinted.');
      expect(says('slice-note-0', 'Something to know.'), findsOneWidget);
      expect(key('ask-ai'), findsOneWidget);
      // A tap on Save counts only a moment after the time has come.
      await tester.pump(const Duration(seconds: 1));
      // Every file, not only the first.
      for (var i = 1; i <= 2; i++) {
        await tap(tester, key('save'));
        await until(tester, () => saved.length == i && key('after-save').evaluate().isNotEmpty);
        expect(tester.widget<Text>(key('first-print')).data, allOf(contains(kNotYetPrinted), contains('Stay with the print')));
        await tester.tap(find.descendant(of: key('after-save'), matching: find.text('OK')));
        await tester.pump(const Duration(milliseconds: 400));
      }
      expect(saved.first, contains(';LAYER_CHANGE'));
      expect(tester.takeException(), isNull);
      await close(tester);
    });
  }

  testWidgets('Best way up says that it needs a server, and Arrange is there without one', (tester) async {
    await show(tester);
    await open(tester);
    slicer.select(slicer.parts.single);
    await tester.pump();
    await tap(tester, key('best-way-up'));
    expect(find.textContaining('needs a server'), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
    await tap(tester, key('open-part').first);
    await until(tester, () => slicer.partsInAll == 2);
    expect(key('arrange'), findsWidgets);
    await close(tester);
  });

  testWidgets('its layers: walls are called walls, as the file does not tell one from another', (tester) async {
    await show(tester);
    await open(tester);
    await until(tester, () => slicer.canSave);
    await tap(tester, key('see-layers'));
    await until(tester, () => slicer.layers?.data != null);
    expect(says('legend-outerWall', 'Walls'), findsOneWidget);
    expect(find.textContaining('Outer wall'), findsNothing);
    await close(tester);
  });

  testWidgets('with a server nothing of this shows', (tester) async {
    await show(tester, connected: true);
    expect(title(tester), 'Full slicer');
    await open(tester);
    await tap(tester, key('slice'));
    await until(tester, () => slicer.canSave);
    expect(says('slicing-by', 'OrcaSlicer'), findsOneWidget);
    for (final gone in ['offline-note', 'slice-note-0', 'no-server-now', 'server-is-back', 'use-offline', 'offline']) {
      expect(key(gone), findsNothing, reason: gone);
    }
    expect(engine.asked, isEmpty);
    await close(tester);
  });

  testWidgets('the server goes while it slices: the app is offered, asks for a printer of its own and what may go, and then slices', (tester) async {
    server.more = kMadeUpSettings;
    await show(tester, connected: true);
    await open(tester);
    slicer.setSettings({'outer_wall_line_mm': 0.5});
    lose();
    await tap(tester, key('slice'));
    await until(tester, () => slicer.sliceProblem != null);
    expect((slicer.onDevice, title(tester)), (false, 'Full slicer'));
    await tap(tester, find.descendant(of: key('slice-problem'), matching: find.text('Use the offline slicer')));
    await until(tester, () => slicer.onDevice && slicer.stage == SlicerStage.ready);
    expect(title(tester), 'Offline slicer');
    expect(says('offline', testedName), findsOneWidget);

    Future<void> choose() async {
      await tap(tester, find.descendant(of: key('offline'), matching: find.text('Choose a printer')));
      await tester.pump(const Duration(milliseconds: 400));
      await tap(tester, find.textContaining('Ender-3 V2 Neo').last);
      await until(tester, () => key('ask-reset').evaluate().isNotEmpty);
    }

    await choose();
    expect(says('ask-reset', 'All lines are as wide as the nozzle.'), findsOneWidget);
    await tap(tester, key('keep-settings'));
    expect((slicer.printer!.id, slicer.setting('outer_wall_line_mm')), ('tested', 0.5));
    await choose();
    await tap(tester, key('reset-settings'));
    await until(tester, () => slicer.printer?.id == kOfflineEnder && slicer.canSlice);
    expect(key('offline'), findsNothing);
    await until(tester, () => slicer.canSave);
    expect(says('slicing-by', 'Kiri:Moto'), findsOneWidget);
    await close(tester);
  });

  testWidgets('a printer that only the server has: named, and one of the app\'s own is chosen by hand', (tester) async {
    await show(tester, remembered: {'slicer_choice': '{"printer":"round","printer_name":"Acme Disc 0.4 nozzle"}'});
    expect(says('slicer-unavailable', 'Acme Disc 0.4 nozzle'), findsOneWidget);
    expect(title(tester), 'Offline slicer');
    await tap(tester, key('slicer-choose'));
    await tap(tester, find.textContaining('Ender-3 V2 Neo').last);
    await until(tester, () => slicer.stage == SlicerStage.ready);
    expect(slicer.printer!.id, kOfflineEnder);
    await close(tester);
  });

  testWidgets('a part sent here waits for a printer, also when that is one of their own', (tester) async {
    final file = File('${folder.path}/sent.stl')..writeAsBytesSync(boxStl(30, 20, 10));
    await show(tester, remembered: {'slicer_choice': '{"printer":"round","printer_name":"Acme Disc"}'}, incoming: IncomingFile(path: file.path, name: 'sent.stl', extension: 'stl'));
    await tester.runAsync(() => slicer.keepMine(MyPrinter(id: 'my-1', name: 'Mine at home', base: kOfflineEnder, confirmed: true, numbers: const {
          'width_mm': 180, 'depth_mm': 180, 'height_mm': 150, 'nozzle_mm': 0.4, 'max_nozzle_c': 240, 'max_bed_c': 80, 'max_speed_mm_s': 100, 'max_acceleration_mm_s2': 800, //
        })));
    expect(slicer.parts, isEmpty);
    await tap(tester, key('slicer-choose'));
    await tap(tester, key('picker-own'));
    await tap(tester, key('mine-my-1'));
    await until(tester, () => slicer.parts.isNotEmpty);
    expect((slicer.printer!.id, slicer.parts.single.name), ('my-1', 'sent.stl'));
    await close(tester);
  });

  testWidgets('a part sent here waits for a printer, also when that comes with a recent print', (tester) async {
    final kept = Directory('${folder.path}/kept')..createSync();
    // The print's folder is there before the print in it is written.
    Future<void> closeWhenWritten(PrintStore prints) async {
      await close(tester);
      var written = false;
      unawaited(prints.settled().then((_) => written = true));
      await until(tester, () => written);
    }

    final first = PrintStore(folder: () async => kept), second = PrintStore(folder: () async => kept);
    await show(tester, prints: first);
    await open(tester);
    await until(tester, () => slicer.canSave && kept.listSync().isNotEmpty);
    final id = kept.listSync().single.uri.pathSegments.lastWhere((s) => s.isNotEmpty);
    await closeWhenWritten(first);
    final file = File('${folder.path}/sent.stl')..writeAsBytesSync(boxStl(30, 20, 10));
    await show(tester,
        prints: second,
        remembered: {'slicer_choice': '{"printer":"round","printer_name":"Acme Disc"}'},
        incoming: IncomingFile(path: file.path, name: 'sent.stl', extension: 'stl'));
    expect((slicer.stage, slicer.parts.length), (SlicerStage.unavailable, 0));
    await tap(tester, key('recent').first);
    await until(tester, () => key('print-$id').evaluate().isNotEmpty);
    await tap(tester, key('print-$id'));
    await until(tester, () => key('send-thisPlate').evaluate().isNotEmpty);
    expect((slicer.printer!.id, slicer.parts.length), (kOfflineEnder, 1));
    await tap(tester, key('send-thisPlate'));
    await until(tester, () => slicer.parts.length == 2);
    await closeWhenWritten(second);
  });

  testWidgets('a server that fails is named, and is taken when it answers and the user says so', (tester) async {
    lose();
    await show(tester, connected: true);
    expect(title(tester), 'Offline slicer');
    expect(says('no-server-now', 'The app slices by itself meanwhile.'), findsOneWidget);
    await open(tester);
    await until(tester, () => slicer.canSave);
    server.instead.clear();
    await tap(tester, find.descendant(of: key('no-server-now'), matching: find.text('Try the server')));
    await until(tester, () => slicer.serverIsBack);
    expect((slicer.canSave, title(tester)), (true, 'Offline slicer'));
    await tap(tester, find.descendant(of: key('server-is-back'), matching: find.text('Use the full slicer')));
    await until(tester, () => !slicer.onDevice && slicer.stage == SlicerStage.ready);
    expect((title(tester), slicer.result), ('Full slicer', null));
    expect(key('offline-note'), findsNothing);
    await close(tester);
  });
}
