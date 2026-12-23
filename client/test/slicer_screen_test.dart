// The slicer screen: the way from opening a part to saving its file, what it says on the way, and its phone and PC layouts.
import 'dart:io';

import 'package:didsa_cad_client/home/server_screen.dart';
import 'package:didsa_cad_client/layout/layout_mode.dart';
import 'package:didsa_cad_client/slicer/about_screen.dart';
import 'package:didsa_cad_client/slicer/plate_view.dart';
import 'package:didsa_cad_client/slicer/slicer_api.dart';
import 'package:didsa_cad_client/slicer/slicer_controller.dart';
import 'package:didsa_cad_client/slicer/slicer_files.dart';
import 'package:didsa_cad_client/slicer/slicer_pickers.dart';
import 'package:didsa_cad_client/slicer/slicer_screen.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';

import 'support/fake_slicer.dart';

const _phone = Size(400, 860);
const _pc = Size(1280, 800);

void main() {
  late Directory folder;
  late FakeSlicer server;
  late SlicerController slicer;
  late List<String> saved;
  late DateTime now;
  Future<void> Function()? whileSaving;
  var pick = (x: 30.0, y: 20.0, z: 10.0, name: 'bracket.stl');

  setUp(() {
    folder = Directory.systemTemp.createTempSync('slicer-screen-');
    server = FakeSlicer();
    saved = [];
    whileSaving = null;
    now = DateTime(2026, 12, 22, 16, 40);
    pick = (x: 30, y: 20, z: 10, name: 'bracket.stl');
  });

  tearDown(() => folder.deleteSync(recursive: true));

  Finder key(String name) => find.byKey(ValueKey(name));

  /// Lets real file work and the made-up server's answers through until [done].
  Future<void> until(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 300 && !done(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(done(), isTrue, reason: 'waited too long');
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> show(WidgetTester tester, {Size size = _phone, double text = 1, bool connected = true, Map<String, Object> remembered = const {}, SaveOutcome outcome = SaveOutcome.saved}) async {
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await useFakeServer(connected: connected, remembered: remembered);
    slicer = controllerFor(server, folder, pollEvery: const Duration(milliseconds: 50));
    final layout = LayoutModeController(preference: size == _pc ? LayoutPreference.desktop : LayoutPreference.phone);
    Future<SaveOutcome> keep(File file, String name) async {
      saved.add('$name: ${file.readAsStringSync()}');
      await whileSaving?.call();
      return outcome;
    }

    await tester.pumpWidget(MaterialApp(
      builder: (context, child) => LayoutModeHost(
        controller: layout,
        child: MediaQuery(data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(text)), child: child!),
      ),
      home: SlicerScreen(
        controller: slicer,
        httpClient: server.client,
        now: () => now,
        saveFile: keep,
        shareFile: keep,
        pickModel: () async {
          final file = File('${folder.path}/${pick.name}')..writeAsBytesSync(boxStl(pick.x, pick.y, pick.z));
          return (path: file.path, name: pick.name, extension: 'stl');
        },
      ),
    ));
    await until(tester, () => slicer.stage != SlicerStage.loading);
  }

  /// Takes the screen down before the state goes, as the app does.
  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() async {
      slicer.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> tap(WidgetTester tester, String name) async {
    await tester.ensureVisible(key(name));
    await tester.pump();
    await tester.tap(key(name));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> openPart(WidgetTester tester) async {
    await tap(tester, slicer.parts.isEmpty ? 'open-first-part' : 'open-part');
    await until(tester, () => !slicer.opening && slicer.parts.isNotEmpty);
  }

  Future<void> slice(WidgetTester tester) async {
    await tap(tester, 'slice');
    await until(tester, () => !slicer.slicing);
  }

  bool enabled(WidgetTester tester, String name) => tester.widget<ButtonStyleButton>(key(name)).enabled;

  for (final (label, size) in [('phone', _phone), ('PC', _pc)]) {
    testWidgets('$label: open, slice, save', (tester) async {
      await show(tester, size: size);
      expect(find.text('Creality Ender-3 V2 Neo'), findsOneWidget);
      expect(find.text('Creality Generic PLA'), findsOneWidget);
      expect(find.text('Slicing by OrcaSlicer'), findsOneWidget);
      expect(enabled(tester, 'slice'), isFalse);
      await openPart(tester);
      expect(key('open-first-part'), findsNothing);
      if (size == _pc) expect(find.text('30 × 20 × 10 mm'), findsOneWidget);
      await slice(tester);
      expect(find.text('2 h 40'), findsOneWidget);
      expect(find.textContaining('19:20'), findsOneWidget);
      expect(find.text('20 g'), findsOneWidget);
      expect(find.text('Not needed'), findsOneWidget);

      await tap(tester, 'save');
      await until(tester, () => saved.isNotEmpty && key('after-save').evaluate().isNotEmpty);
      expect(saved, ['bracket.gcode: ; made up\nG28\n']);
      expect(find.descendant(of: key('after-save'), matching: find.textContaining('19:20')), findsOneWidget);
      expect(key('first-print'), findsOneWidget);
      // The time in the box is kept right while it is open.
      now = DateTime(2026, 12, 22, 17, 40);
      await tester.pump(const Duration(seconds: 11));
      expect(find.descendant(of: key('after-save'), matching: find.textContaining('20:20')), findsOneWidget);
      await tester.tap(find.text('OK'));
      await tester.pump(const Duration(seconds: 1));

      await tap(tester, 'share');
      await until(tester, () => saved.length == 2 && key('after-save').evaluate().isNotEmpty);
      expect(key('first-print'), findsNothing, reason: 'said once');
      expect(tester.takeException(), isNull);
      await close(tester);
    });
  }

  testWidgets('a save the user calls off says nothing', (tester) async {
    await show(tester, outcome: SaveOutcome.cancelled);
    await openPart(tester);
    await slice(tester);
    await tap(tester, 'save');
    await until(tester, () => saved.isNotEmpty && !slicer.saving);
    expect(key('after-save'), findsNothing);
    expect(slicer.firstPrint, isTrue);
    await close(tester);
  });

  testWidgets('another printer chosen behind an open save dialog: the file keeps its own time, and the new printer is still new', (tester) async {
    await show(tester);
    await openPart(tester);
    await slice(tester);
    whileSaving = () => slicer.choosePrinter('round');
    await tap(tester, 'save');
    await until(tester, () => key('after-save').evaluate().isNotEmpty);
    expect(find.descendant(of: key('after-save'), matching: find.textContaining('2 h 40')), findsOneWidget);
    expect(key('first-print'), findsOneWidget);
    expect(slicer.printer!.id, 'round');
    expect(slicer.firstPrint, isTrue);
    expect(slicer.store.usedBefore('tested', 'pla'), isTrue);
    await close(tester);
  });

  testWidgets('a share the system says nothing about is not called shared, and does not count as a first file', (tester) async {
    await show(tester, outcome: SaveOutcome.offered);
    await openPart(tester);
    await slice(tester);
    await tap(tester, 'share');
    await until(tester, () => key('after-save').evaluate().isNotEmpty);
    expect(find.text('Shared'), findsNothing);
    expect(slicer.firstPrint, isTrue);
    await close(tester);
  });

  testWidgets('supports needed: one tap turns them on, and the time is out of date until the next slice', (tester) async {
    server.supportsNeeded = true;
    await show(tester);
    await openPart(tester);
    await slice(tester);
    expect(find.text('Needed, off'), findsOneWidget);
    await tester.ensureVisible(find.text('Turn on'));
    await tester.pump();
    await tester.tap(find.text('Turn on'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Needed, on'), findsOneWidget);
    expect(key('supports-needed'), findsNothing);
    expect(key('out-of-date'), findsOneWidget);
    expect(key('finish-time'), findsNothing);
    expect(enabled(tester, 'save'), isFalse);
    expect(key('share'), findsNothing);
    await slice(tester);
    expect(key('out-of-date'), findsNothing);
    expect(enabled(tester, 'save'), isTrue);
    await close(tester);
  });

  testWidgets('while slicing there is a Cancel', (tester) async {
    server.runsFor = 1000000;
    await show(tester);
    await openPart(tester);
    await tap(tester, 'slice');
    await until(tester, () => slicer.phase == SlicePhase.slicing);
    expect(find.text('Slicing…'), findsOneWidget);
    await tap(tester, 'cancel-slice');
    expect(find.text('Not sliced yet'), findsOneWidget);
    await until(tester, () => server.deleted.isNotEmpty);
    await close(tester);
  });

  testWidgets('a refusal is shown, and points at its setting', (tester) async {
    server.instead['POST /jobs'] = [FakeSlicer.refusal('invalid_settings', message: 'The nozzle can take 250 °C.', field: 'nozzle_c')];
    await show(tester);
    await openPart(tester);
    await slice(tester);
    expect(find.descendant(of: key('slice-problem'), matching: find.text('The nozzle can take 250 °C.')), findsOneWidget);
    expect(slicer.sliceProblem!.field, SettingName.nozzle);
    await close(tester);
  });

  testWidgets('printers: the tested one first, the others marked, and a search', (tester) async {
    await show(tester);
    await tap(tester, 'choose-printer');
    double top(String id) => tester.getTopLeft(key('printer-$id')).dy;
    expect(top('tested'), lessThan(top('square')));
    Finder inTile(String id, String text) => find.descendant(of: key('printer-$id'), matching: find.textContaining(text));
    expect(inTile('tested', kNotTested), findsNothing);
    expect(inTile('square', kNotTested), findsOneWidget);
    expect(inTile('square', kNotCheckable), findsOneWidget);
    expect(inTile('round', kNotTested), findsOneWidget);
    expect(inTile('round', kNotCheckable), findsNothing);
    await tester.enterText(key('picker-search'), 'boxy 0.6');
    await tester.pump();
    expect(key('printer-round'), findsNothing);
    await tester.tap(key('printer-square'));
    await until(tester, () => slicer.printer!.id == 'square');
    expect(find.descendant(of: key('choose-printer'), matching: find.textContaining(kNotCheckable)), findsOneWidget);
    expect(find.text('Generic PETG'), findsOneWidget);
    await tap(tester, 'choose-printer');
    await tester.enterText(key('picker-search'), 'zzz');
    await tester.pump();
    expect(find.textContaining('Nothing matches'), findsOneWidget);
    await close(tester);
  });

  testWidgets('a file we could only partly check says so', (tester) async {
    server.check = 'partly';
    await show(tester);
    await openPart(tester);
    await slice(tester);
    expect(key('partly-checked'), findsOneWidget);
    await close(tester);
  });

  testWidgets('settings: walls in mm, limits, back to the usual, qualities and words', (tester) async {
    await show(tester);
    await tap(tester, 'setting-walls');
    await tester.enterText(key('setting-field'), '1.7');
    await tester.pump();
    expect(find.textContaining('4 lines'), findsOneWidget);
    await tester.tap(key('setting-ok'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(slicer.setting(SettingName.walls), 4);
    await tap(tester, 'setting-walls');
    await tester.tap(key('setting-back'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(slicer.setting(SettingName.walls), 3);

    await tap(tester, 'setting-nozzle_c');
    await tester.enterText(key('setting-field'), '300');
    await tester.pump();
    expect(enabled(tester, 'setting-ok'), isFalse);
    await tester.enterText(key('setting-field'), '245');
    await tester.pump();
    expect(find.textContaining('Outside what this filament is meant for'), findsOneWidget);
    await tester.tap(key('setting-ok'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('245 °C'), findsOneWidget);

    await tap(tester, 'setting-layer_height_mm');
    await tester.tap(key('quality-fine'));
    await until(tester, () => slicer.quality!.id == 'fine');
    expect(find.text('0.1 mm'), findsOneWidget);

    await tap(tester, 'setting-bed_grip');
    await tester.tap(key('word-on'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(slicer.setting(SettingName.bedGrip), 'on');
    await close(tester);
  });

  testWidgets('the price is asked once, and gives a cost', (tester) async {
    await show(tester);
    await openPart(tester);
    await slice(tester);
    expect(key('ask-price'), findsOneWidget);
    await tester.ensureVisible(find.text('Add price'));
    await tester.pump();
    await tester.tap(find.text('Add price'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.enterText(key('price-field'), '25');
    await tester.pump();
    await tester.tap(key('price-ok'));
    await until(tester, () => slicer.costText != null);
    expect(find.text('20 g · £0.50'), findsOneWidget);
    expect(key('ask-price'), findsNothing);
    await close(tester);
  });

  testWidgets('a part of an unlikely size: the unit is asked, with what each would make of it', (tester) async {
    pick = (x: 0.06, y: 0.04, z: 0.02, name: 'tiny.stl');
    await show(tester);
    await tap(tester, 'open-first-part');
    await until(tester, () => key('unit-metres').evaluate().isNotEmpty);
    expect(find.text('60 × 40 × 20 mm'), findsOneWidget);
    await tester.tap(key('unit-metres'));
    await until(tester, () => slicer.parts.isNotEmpty);
    expect(slicer.parts.single.model.size.x, closeTo(60, 1e-3));
    await close(tester);
  });

  testWidgets('no server: explains itself and leads to the server settings', (tester) async {
    await show(tester, connected: false);
    expect(find.text('The slicer needs a server'), findsOneWidget);
    expect(key('slicer-retry'), findsNothing);
    await tester.tap(key('slicer-server'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(ServerScreen), findsOneWidget);
    await close(tester);
  });

  testWidgets('an older server: says what is missing; Try again finds it once it is there', (tester) async {
    server.instead['GET /info'] = [FakeSlicer.json({'detail': 'Not Found'}, 404)];
    await show(tester);
    expect(find.text('The slicer needs a server'), findsOneWidget);
    expect(find.text(kSlicerErrorWords[kNoSlicer]!), findsOneWidget);
    await tester.tap(key('slicer-retry'));
    await until(tester, () => slicer.stage == SlicerStage.ready);
    expect(find.byType(PlateView), findsOneWidget);
    await close(tester);
  });

  testWidgets('the plate turns, zooms, and Fit brings it back; every shape of plate draws', (tester) async {
    await show(tester, size: _pc);
    await openPart(tester);
    final middle = tester.getCenter(find.byType(PlateView));
    await tester.dragFrom(middle, const Offset(120, -60), kind: PointerDeviceKind.mouse);
    await tester.sendEventToBinding(PointerScrollEvent(position: middle, scrollDelta: const Offset(0, -200)));
    await tester.pump(const Duration(milliseconds: 100));
    await tap(tester, 'fit');
    for (final id in ['round', 'square', 'tested']) {
      final choosing = slicer.choosePrinter(id);
      await until(tester, () => slicer.printer!.id == id && !slicer.settingUp);
      await choosing;
      expect(tester.takeException(), isNull, reason: id);
    }
    await close(tester);
  });

  for (final (label, size, text) in [
    ('small phone', const Size(320, 568), 1.0),
    ('phone', const Size(360, 640), 1.0),
    ('phone with large text', const Size(360, 640), 1.6),
    ('phone on its side', const Size(740, 340), 1.0),
    ('phone on its side with large text', const Size(740, 340), 1.6),
    ('tablet', const Size(800, 1200), 1.0),
    ('PC', _pc, 1.0),
    ('PC with large text', _pc, 1.6),
  ]) {
    testWidgets('$label: nothing overflows, with every message showing', (tester) async {
      server
        ..supportsNeeded = true
        ..check = 'partly'
        ..seconds = 47 * 3600 + 1800;
      await show(tester, size: size, text: text);
      expect(tester.takeException(), isNull, reason: 'empty');
      await openPart(tester);
      final choosing = slicer.choosePrinter('square');
      await until(tester, () => slicer.printer!.id == 'square');
      await choosing;
      await slice(tester);
      expect(tester.takeException(), isNull, reason: 'sliced');
      expect(tester.getSize(find.byType(PlateView)).height, greaterThan(100));
      expect(key('save').hitTestable(), findsOneWidget);
      expect(key('slicing-by').hitTestable(), findsOneWidget);
      slicer.setSetting(SettingName.infill, 40.0);
      server.instead['POST /jobs'] = [FakeSlicer.refusal('outside_plate')];
      await tester.pump();
      expect(tester.takeException(), isNull, reason: 'out of date');
      expect(key('slice').hitTestable(), findsOneWidget);
      await slice(tester);
      for (final name in ['choose-printer', 'choose-filament', 'setting-walls', 'setting-layer_height_mm', 'setting-supports', 'setting-nozzle_c']) {
        await tap(tester, name);
        expect(tester.takeException(), isNull, reason: name);
        Navigator.of(tester.element(find.byType(PlateView, skipOffstage: false))).pop();
        await tester.pump(const Duration(milliseconds: 500));
      }
      await close(tester);
    });
  }

  group('about and credits', () {
    testWidgets('lists OrcaSlicer with its version, licence and source, and both of ours', (tester) async {
      await tester.binding.setSurfaceSize(_phone);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await useFakeServer();
      final opened = <Uri>[];
      await tester.pumpWidget(MaterialApp(home: AboutCreditsScreen(httpClient: server.client, openLink: (link) async => opened.add(link))));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('OrcaSlicer 9.9.9'), findsOneWidget);
      expect(find.descendant(of: key('credit-orca'), matching: find.textContaining('AGPL-3.0')), findsOneWidget);
      expect(find.descendant(of: key('credit-didsa'), matching: find.textContaining('Apache License 2.0')), findsOneWidget);
      await tester.tap(key('credit-orca'));
      expect(opened.single.toString(), 'https://example.test/orca/9.9.9');
      await tester.tap(key('credit-packages'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(LicensePage), findsOneWidget);
    });

    testWidgets('and stands without a server', (tester) async {
      await useFakeServer(connected: false);
      await tester.pumpWidget(MaterialApp(home: AboutCreditsScreen(httpClient: server.client)));
      await tester.pump();
      expect(find.text('OrcaSlicer'), findsOneWidget);
      expect(find.textContaining(kOrcaSourceUrl), findsOneWidget);
      expect(server.calls, isEmpty);
    });

    testWidgets('the line under the result opens it', (tester) async {
      await show(tester);
      await tester.tap(key('slicing-by'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(AboutCreditsScreen), findsOneWidget);
      await close(tester);
    });
  });

  testWidgets('a printer that cannot be fetched: Try again and Keep the old one', (tester) async {
    server.instead['GET /printers/round'] = [http.Response('', 502)];
    await show(tester);
    final choosing = slicer.choosePrinter('round');
    await until(tester, () => slicer.setupProblem != null);
    await choosing;
    expect(key('setup-problem'), findsOneWidget);
    await tester.ensureVisible(find.text('Try again'));
    await tester.pump();
    await tester.tap(find.text('Try again'));
    await until(tester, () => slicer.printer!.id == 'round');
    expect(key('setup-problem'), findsNothing);
    await close(tester);
  });
}
