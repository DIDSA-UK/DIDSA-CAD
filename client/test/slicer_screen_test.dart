// The slicer screen: the way from opening a part to saving its file, what it says on the way, and its phone and PC layouts.
import 'dart:io';

import 'package:didsa_cad_client/home/server_screen.dart';
import 'package:didsa_cad_client/layout/layout_mode.dart';
import 'package:didsa_cad_client/slicer/about_screen.dart';
import 'package:didsa_cad_client/slicer/part_placement.dart';
import 'package:didsa_cad_client/slicer/plate_geometry.dart';
import 'package:didsa_cad_client/slicer/plate_view.dart';
import 'package:didsa_cad_client/slicer/slicer_api.dart';
import 'package:didsa_cad_client/slicer/slicer_controller.dart';
import 'package:didsa_cad_client/slicer/slicer_files.dart';
import 'package:didsa_cad_client/slicer/slicer_pickers.dart';
import 'package:didsa_cad_client/slicer/slicer_screen.dart';
import 'package:didsa_cad_client/slicer/time_ladder.dart';
import 'package:didsa_cad_client/slicer/ways_up_sheet.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';
import 'package:vector_math/vector_math.dart' as vm;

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
      expect(tester.widget<Text>(key('print-time')).data, '2 h 40');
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
    expect(find.descendant(of: key('worst-warning'), matching: find.text('Likely to fail: supports needed')), findsOneWidget);
    await tester.ensureVisible(find.text('Turn on'));
    await tester.pump();
    await tester.tap(find.text('Turn on'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('Needed, on'), findsOneWidget);
    expect(key('warning-supports-needed'), findsNothing);
    expect(key('worst-warning'), findsNothing);
    expect(key('out-of-date'), findsOneWidget);
    expect(key('finish-time'), findsNothing);
    expect(enabled(tester, 'save'), isFalse);
    expect(key('share'), findsNothing);
    await slice(tester);
    expect(key('out-of-date'), findsNothing);
    expect(enabled(tester, 'save'), isTrue);
    await close(tester);
  });

  testWidgets('a red warning: Save asks first, Go back saves nothing, Print anyway saves', (tester) async {
    server.supportsNeeded = true;
    await show(tester);
    await openPart(tester);
    await slice(tester);
    for (final button in ['save', 'share']) {
      saved.clear();
      await tap(tester, button);
      expect(find.descendant(of: key('print-anyway'), matching: find.textContaining('nothing under it')), findsOneWidget);
      await tap(tester, 'print-anyway-no');
      expect(key('print-anyway'), findsNothing);
      expect(server.calls.where((c) => c.endsWith('/gcode')), hasLength(button == 'save' ? 0 : 1));
      await tap(tester, button);
      await tap(tester, 'print-anyway-yes');
      await until(tester, () => saved.isNotEmpty && key('after-save').evaluate().isNotEmpty);
      await tester.tap(find.text('OK'));
      await tester.pump(const Duration(seconds: 1));
    }
    await close(tester);
  });

  testWidgets('orange and yellow: the settings are marked, all are a tap away with their fixes, and Save does not ask', (tester) async {
    await show(tester);
    await openPart(tester);
    slicer.setSettings({SettingName.walls: 1, SettingName.layerHeight: 0.28});
    await slice(tester);
    expect(find.text('Weaker or fussy: only one wall, and 1 more'), findsOneWidget);
    Finder mark(String name, IconData icon) => find.descendant(of: key('setting-$name'), matching: find.byIcon(icon));
    expect(mark(SettingName.walls, Icons.warning_amber), findsOneWidget);
    expect(mark(SettingName.layerHeight, Icons.info_outline), findsOneWidget);
    expect(mark(SettingName.infill, Icons.warning_amber), findsNothing);
    await tap(tester, 'worst-warning');
    expect(key('listed-one-wall'), findsOneWidget);
    expect(key('listed-thick-layers'), findsOneWidget);
    await tap(tester, 'fix-one-wall');
    expect(slicer.setting(SettingName.walls), 3);
    expect(key('listed-one-wall'), findsNothing);
    await tap(tester, 'fix-thick-layers');
    expect(find.text('Nothing to warn about now.'), findsOneWidget);
    await tap(tester, 'warnings-close');
    expect(key('worst-warning'), findsNothing);
    slicer.setSetting(SettingName.walls, 1);
    await tester.pump();
    await slice(tester);
    await tap(tester, 'save');
    await until(tester, () => saved.isNotEmpty && key('after-save').evaluate().isNotEmpty);
    await close(tester);
  });

  /// The box on its front side, and on its left one.
  final ways = [
    {'matrix': [1, 0, 0, 85, 0, 0, 1, 95, 0, -1, 0, 20], 'note': 'On its largest flat face'},
    {'matrix': [0, 0, -1, 105, 0, 1, 0, 90, 1, 0, 0, 0], 'note': 'On another flat face'},
  ];
  double side(Map<String, dynamic> order) => (((order['items'] as List).single as Map)['matrix'] as List)[8].toDouble() as double;

  for (final (label, size) in [('phone', _phone), ('PC', _pc)]) {
    testWidgets('$label: ways up side by side, and picking one', (tester) async {
      server
        ..waysUp = ways
        ..sliced = (order) => side(order) == 1 ? (seconds: 3600, supportsNeeded: false) : (seconds: 7200, supportsNeeded: (order['settings'] as Map)['supports'] == 'off');
      await show(tester, size: size);
      await openPart(tester);
      if (size == _phone) slicer.select(slicer.parts.single);
      await tester.pump();
      await tap(tester, 'best-way-up');
      await until(tester, () => find.byType(PartPicture).evaluate().length == 3);
      final picture = tester.state(find.byType(PartPicture).first);
      await until(tester, () => key('ways-up-verdict').evaluate().isNotEmpty);
      expect(tester.state(find.byType(PartPicture).first), same(picture), reason: 'not drawn again');
      Finder on(int card, String text) => find.descendant(of: key('way-up-$card'), matching: find.text(text));
      expect(on(0, 'How it stands now'), findsOneWidget);
      expect(on(0, 'With supports'), findsOneWidget);
      expect(on(1, '2 h'), findsOneWidget);
      expect(on(2, '1 h'), findsOneWidget);
      expect(on(2, 'No supports'), findsOneWidget);
      expect(find.text('Fastest'), findsOneWidget);
      expect(on(2, 'Fastest'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tap(tester, 'way-up-2');
      await tester.pump(const Duration(milliseconds: 400));
      expect(key('ways-up'), findsNothing);
      expect(slicer.parts.single.topMm, closeTo(30, 1e-4));
      expect(tester.widget<Text>(key('print-time')).data, '1 h', reason: 'its result is the result');
      expect(enabled(tester, 'save'), isTrue);
      await close(tester);
    });
  }

  testWidgets('ways up: closed half way it stops; with the queue full it says so and can go on; none is offered by an older server', (tester) async {
    server
      ..waysUp = ways
      ..runsFor = 1000000;
    await show(tester, size: _pc);
    await openPart(tester);
    await tap(tester, 'best-way-up');
    await until(tester, () => server.orders.isNotEmpty);
    await tap(tester, 'ways-up-close');
    await until(tester, () => server.deleted.isNotEmpty);
    expect(server.orders, hasLength(1));
    expect(slicer.canSlice, isTrue);

    server
      ..runsFor = 0
      ..instead['POST /jobs'] = [FakeSlicer.refusal('queue_full', status: 503)];
    await tap(tester, 'best-way-up');
    await until(tester, () => key('ways-up-problem').evaluate().isNotEmpty);
    expect(find.text('Not sliced'), findsNWidgets(3));
    await tap(tester, 'ways-up-retry');
    await until(tester, () => key('ways-up-verdict').evaluate().isNotEmpty);
    await tap(tester, 'ways-up-close');
    await close(tester);

    server.features = [];
    await show(tester, size: _pc);
    await openPart(tester);
    expect(key('best-way-up'), findsNothing);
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

  /// Where a point in plate millimetres is on the screen, while the view has not been moved.
  Offset spot(WidgetTester tester, double x, double y, double z) {
    final box = tester.getRect(find.byType(PlateView));
    final camera = PlateCamera()..showPlate(PlateBounds.of(slicer.printer!.outline), slicer.printer!.heightMm, box.size);
    return box.topLeft + PlateProjector(camera.orbit, box.size).point(vm.Vector3(x, y, z))!;
  }

  Future<void> tapAt(WidgetTester tester, Offset at, PointerDeviceKind kind) async {
    await tester.tapAt(at, kind: kind);
    await tester.pump(const Duration(milliseconds: 50));
  }

  Future<void> drag(WidgetTester tester, Offset from, Offset to, PointerDeviceKind kind) async {
    final finger = await tester.startGesture(from, kind: kind);
    for (var i = 1; i <= 10; i++) {
      await finger.moveTo(Offset.lerp(from, to, i / 10)!);
      await tester.pump(const Duration(milliseconds: 16));
    }
    await finger.up();
    await tester.pump(const Duration(milliseconds: 50));
  }

  for (final (label, size, kind) in [('phone, touch', _phone, PointerDeviceKind.touch), ('PC, mouse', _pc, PointerDeviceKind.mouse)]) {
    testWidgets('$label: tap the part, slide it, turn it by the ring, lay it flat', (tester) async {
      pick = (x: 60, y: 40, z: 20, name: 'bracket.stl');
      await show(tester, size: size);
      await openPart(tester);
      Placement at() => slicer.parts.single.placement;
      final before = tester.getRect(find.byType(PlateView));
      Future<void> slide(Offset from, Offset to) async {
        final height = tester.getSize(find.byType(PlateView)).height;
        final finger = await tester.startGesture(from, kind: kind);
        await finger.moveTo(to);
        await tester.pump();
        expect(slicer.parts.single.problem, PlateProblem.offPlate);
        expect(slicer.canSlice, isFalse);
        expect(tester.getSize(find.byType(PlateView)).height, height, reason: 'the message waits for the end of the drag');
        await finger.up();
        await tester.pump();
        expect(find.textContaining('hangs over the edge'), findsOneWidget);
        await tap(tester, 'undo');
      }

      // Not selected yet: a drag over the part turns the view.
      expect(slicer.selected, isNull);
      await tapAt(tester, spot(tester, 100, 100, 20), kind);
      expect(slicer.selected, isNotNull);
      if (size == _phone) {
        expect(key('part-panel'), findsOneWidget);
        expect(key('setting-walls'), findsNothing);
      } else {
        expect(key('part-panel'), findsNothing);
        expect(key('setting-walls'), findsOneWidget);
        expect(tester.getRect(find.byType(PlateView)), before, reason: 'the plate does not jump');
      }

      await drag(tester, spot(tester, 100, 100, 20), spot(tester, 130, 120, 20), kind);
      expect([at().x, at().y], [closeTo(130, 0.2), closeTo(120, 0.2)]);
      await slide(spot(tester, 130, 120, 20), spot(tester, 190, 120, 20));
      // Close to the middle it clicks into line, each way on its own.
      await drag(tester, spot(tester, 130, 120, 20), spot(tester, 101, 140, 20), kind);
      expect([at().x, at().y], [100, closeTo(140, 0.2)]);

      await tap(tester, 'tool-turn');
      // The box reaches 36.06 mm from its middle: the ring is 12% and 4 mm outside that.
      const radius = 36.0555 * 1.12 + 4;
      await drag(tester, spot(tester, 100 + radius, 140, 0), spot(tester, 100 + radius * 0.7, 140 + radius * 0.7, 0), kind);
      expect(at().turn, 45);
      expect([at().x, at().y], [100, closeTo(140, 0.2)]);

      await tap(tester, 'undo');
      expect(at().turn, 0);
      await tap(tester, 'tool-layFlat');
      // The front side, seen from the front.
      await tapAt(tester, spot(tester, 100, at().y - 20, 10), kind);
      await tester.pump();
      expect(at().foot.height, closeTo(40, 1e-4));
      expect(slicer.tool, PartTool.move);

      // Off the part: the view turns, the part stays, and it stays selected.
      final still = at();
      await drag(tester, spot(tester, 20, 20, 0), spot(tester, 60, 20, 0), kind);
      expect(at(), same(still));
      expect(slicer.selected, isNotNull);
      await tap(tester, 'fit');
      await tapAt(tester, spot(tester, 15, 15, 0), kind);
      expect(slicer.selected, isNull);
      expect(key('setting-walls'), findsOneWidget);
      await drag(tester, spot(tester, 100, 140, 20), spot(tester, 100, 100, 20), kind);
      expect(at(), same(still), reason: 'not selected');
      expect(tester.takeException(), isNull);
      await close(tester);
    });
  }

  testWidgets('a pinch that starts on the part, and a touch the system takes away, leave it where it was', (tester) async {
    await show(tester);
    await openPart(tester);
    slicer.select(slicer.parts.single);
    await tester.pump();
    final on = spot(tester, 100, 100, 10);
    final one = await tester.startGesture(on);
    await one.moveBy(const Offset(30, 0));
    expect(slicer.dragging, isTrue);
    final two = await tester.startGesture(on + const Offset(-60, 40), pointer: 7);
    expect(slicer.dragging, isFalse);
    await two.moveBy(const Offset(-30, 0));
    await one.moveBy(const Offset(30, 0));
    await two.up();
    await one.up();
    await tester.pump();
    expect(slicer.parts.single.placement.x, 100);
    expect(slicer.selected, isNotNull, reason: 'a pinch is not a tap');
    await tap(tester, 'fit');
    final three = await tester.startGesture(spot(tester, 100, 100, 10), pointer: 8);
    await three.moveBy(const Offset(40, 0));
    expect(slicer.parts.single.placement.x, isNot(100));
    await three.cancel();
    expect(slicer.parts.single.placement.x, 100);
    slicer.undo();
    expect(slicer.hasParts, isFalse, reason: 'the only step was opening it');
    await close(tester);
  });

  testWidgets('a phone with the part selected still says what the slice found', (tester) async {
    server.supportsNeeded = true;
    await show(tester);
    await openPart(tester);
    slicer.select(slicer.parts.single);
    await tester.pump();
    await slice(tester);
    expect(key('warning-supports-needed'), findsOneWidget);
    server.instead['POST /jobs'] = [FakeSlicer.refusal('slicer_failed', message: 'It broke.')];
    slicer.moveTo(x: 60);
    await tester.pump();
    await slice(tester);
    expect(find.text('It broke.'), findsOneWidget);
    await close(tester);
  });

  testWidgets('typed places and angles, the buttons, and Done', (tester) async {
    await show(tester);
    await openPart(tester);
    slicer.select(slicer.parts.single);
    await tester.pump();
    Placement at() => slicer.parts.single.placement;
    Future<void> type(String name, String text) async {
      await tap(tester, name);
      await tester.enterText(key('setting-field'), text);
      await tester.pump();
    }

    await type('place-x', '250');
    expect(enabled(tester, 'setting-ok'), isFalse);
    await tester.enterText(key('setting-field'), '42,5');
    await tester.pump();
    await tester.tap(key('setting-ok'));
    await tester.pump(const Duration(milliseconds: 400));
    expect((at().x, at().y), (42.5, 100));
    expect(find.text('42.5 mm'), findsOneWidget);
    await tap(tester, 'centre');
    expect(at().x, 100);
    await tap(tester, 'tool-turn');
    await type('angle', '37');
    await tester.tap(key('setting-ok'));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('37°'), findsOneWidget);
    await tap(tester, 'turn-right');
    expect(at().turn, 127);
    await tap(tester, 'turn-left');
    expect(at().turn, 37);
    await tap(tester, 'tip-forwards');
    expect(at().foot.height, 20);
    await tap(tester, 'tip-sideways');
    expect(at().foot.height, 30);
    await tap(tester, 'part-done');
    expect(key('part-panel'), findsNothing);
    await close(tester);
  });

  testWidgets('off the plate: said in words, Slice is off, Fix puts it back; undo by keys on a PC', (tester) async {
    await show(tester, size: _pc);
    await openPart(tester);
    await tap(tester, 'part-0');
    slicer.moveTo(x: 199);
    await tester.pump();
    expect(find.textContaining('hangs over the edge'), findsOneWidget);
    expect(key('fix-first'), findsOneWidget);
    expect(enabled(tester, 'slice'), isFalse);
    await tester.tap(find.text('Fix'));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.textContaining('hangs over the edge'), findsNothing);
    expect(enabled(tester, 'slice'), isTrue);
    Future<void> keys(LogicalKeyboardKey letter, {bool shift = false}) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.control);
      if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shift);
      await tester.sendKeyEvent(letter);
      if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shift);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.control);
      await tester.pump();
    }

    await keys(LogicalKeyboardKey.keyZ);
    expect(slicer.parts.single.placement.x, 199);
    await keys(LogicalKeyboardKey.keyZ);
    expect(slicer.parts.single.placement.x, 100);
    await keys(LogicalKeyboardKey.keyZ, shift: true);
    expect(slicer.parts.single.placement.x, 199);
    await close(tester);
  });

  testWidgets('a double tap on Slice slices: the second tap does not land on Cancel', (tester) async {
    server.runsFor = 1000000;
    await show(tester);
    await openPart(tester);
    final at = tester.getCenter(key('slice'));
    await tester.tapAt(at);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tap(key('cancel-slice'));
    await tester.pump(const Duration(milliseconds: 80));
    expect(slicer.slicing, isTrue);
    await until(tester, () => slicer.phase == SlicePhase.slicing);
    await tester.pump(const Duration(milliseconds: 500));
    await tap(tester, 'cancel-slice');
    expect(slicer.slicing, isFalse);
    await until(tester, () => server.deleted.isNotEmpty);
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
      slicer
        ..select(slicer.parts.single)
        ..moveTo(x: 0);
      for (final tool in PartTool.values) {
        slicer.chooseTool(tool);
        await tester.pump();
        expect(tester.takeException(), isNull, reason: '$tool');
        expect(tester.getSize(find.byType(PlateView)).height, greaterThan(100), reason: '$tool');
      }
      slicer
        ..centre()
        ..select(null);
      final choosing = slicer.choosePrinter('square');
      await until(tester, () => slicer.printer!.id == 'square');
      await choosing;
      await slice(tester);
      expect(tester.takeException(), isNull, reason: 'sliced');
      slicer.setSettings({SettingName.walls: 1, SettingName.speed: 300.0, SettingName.layerHeight: 0.47, SettingName.nozzle: 200.0, SettingName.infill: 0.0});
      await tester.pump();
      expect(slicer.warnings.length, greaterThan(4));
      expect(tester.takeException(), isNull, reason: 'warnings');
      expect(tester.getSize(find.byType(PlateView)).height, greaterThan(100));
      await tap(tester, 'worst-warning');
      expect(tester.takeException(), isNull, reason: 'the list of warnings');
      await tap(tester, 'warnings-close');
      for (final name in slicer.settings.keys.toList()) {
        slicer.resetSetting(name);
      }
      await tester.pump();
      await tap(tester, 'save');
      expect(tester.takeException(), isNull, reason: 'print anyway');
      await tap(tester, 'print-anyway-no');
      server.waysUp = [...ways, ...ways];
      slicer.select(slicer.parts.single);
      await tester.pump();
      await tap(tester, 'best-way-up');
      await until(tester, () => key('ways-up-verdict').evaluate().isNotEmpty);
      expect(tester.takeException(), isNull, reason: 'ways up');
      await tap(tester, 'ways-up-close');
      slicer.select(null);
      await tester.pump();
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

  group('the time slider', () {
    /// Quicker with thicker layers and more speed, and long enough for the widest words.
    void slicesAhead({bool supportsNeeded = false}) => server
      ..features = ['slicer', kSendFeature, kBackgroundFeature]
      ..sliced = (order) {
        final s = order['settings'] as Map;
        return (seconds: (30000 / (s['layer_height_mm'] as num) - 300 * (s['speed_mm_s'] as num) + 1000 * (s['infill_percent'] as num)).round(), supportsNeeded: supportsNeeded);
      };

    Future<void> allKnown(WidgetTester tester) => until(tester, () => slicer.timeStops.isNotEmpty && slicer.timeStops.every((s) => s.real));
    String words(WidgetTester tester, String name) => tester.widget<Text>(key(name)).data!;

    for (final (label, size) in [('phone', _phone), ('PC', _pc)]) {
      testWidgets('$label: real times by themselves; dragging it moves the settings, the time and the file', (tester) async {
        slicesAhead();
        await show(tester, size: size);
        expect(words(tester, 'stop-time'), 'Print time');
        await openPart(tester);
        await allKnown(tester);
        final middle = words(tester, 'stop-time');
        expect(middle, isNot(contains('about')));
        expect(words(tester, 'print-time'), middle);
        expect(words(tester, 'fast-end'), startsWith('Faster · '));
        expect(words(tester, 'slow-end'), startsWith('Finer · '));

        await tester.ensureVisible(key('time-track'));
        await tester.pump();
        final track = tester.getRect(key('time-track'));
        await tester.dragFrom(track.centerLeft + Offset(16 + (track.width - 32) * 4 / 7, 0), Offset(-track.width, 0));
        await tester.pump();
        expect(slicer.timeStops[slicer.stopIndex].stop.rung, kFastestRung);
        expect(words(tester, 'stop-time'), isNot(middle));
        expect(words(tester, 'print-time'), words(tester, 'stop-time'));
        expect(find.descendant(of: key('setting-layer_height_mm'), matching: find.text('0.28 mm')), findsOneWidget);
        expect(find.descendant(of: key('setting-layer_height_mm'), matching: find.byIcon(Icons.lock)), findsNothing);
        expect(key('stop-mark-0'), findsOneWidget, reason: 'the fast end is to the left, and marked');
        expect(key('stop-mark-7'), findsNothing);
        await tester.pump(const Duration(seconds: 1));
        final thumb = find.descendant(of: key('time-track'), matching: find.byWidgetPredicate((w) => w.runtimeType.toString() == '_SliderRenderObjectWidget'));
        expect(
          tester.renderObject(thumb),
          paints..something((method, args) => method == #drawCircle && args[1] == 11.0 && ((args[0] as Offset).dx - 16).abs() < 1.5),
          reason: 'the thumb stands on the fastest stop, at the left end',
        );
        await tap(tester, 'save');
        await until(tester, () => saved.isNotEmpty);
        await close(tester);
      });
    }

    testWidgets('a padlock on what was set by hand; tapped, the slider has it back; with all of them locked it says so', (tester) async {
      await show(tester);
      slicer.setSettings({SettingName.layerHeight: 0.16, SettingName.speed: 50.0, SettingName.walls: 4, SettingName.infill: 30.0, SettingName.bed: 50.0});
      await tester.pump();
      expect(find.byIcon(Icons.lock), findsNWidgets(4));
      expect(key('time-track'), findsNothing);
      expect(key('all-locked'), findsOneWidget);
      await tap(tester, 'unlock-Walls');
      expect(slicer.isLocked(SettingName.walls), isFalse);
      expect(slicer.number(SettingName.walls), 3);
      expect(key('time-track'), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);
      await close(tester);
    });

    testWidgets('what matters most, and a typed time that is out of reach until something is handed back', (tester) async {
      slicesAhead();
      await show(tester);
      await openPart(tester);
      await allKnown(tester);
      await tap(tester, 'matters');
      await tester.tap(find.text('Strength'));
      await tester.pump(const Duration(milliseconds: 500));
      expect(slicer.priority.label, 'Strength');
      expect(words(tester, 'slow-end'), startsWith('Stronger'));
      await allKnown(tester);

      await tap(tester, 'target-time');
      await tester.enterText(key('target-hours'), '1');
      await tester.enterText(key('target-minutes'), 'x');
      await tester.pump();
      expect(enabled(tester, 'target-ok'), isFalse);
      await tester.enterText(key('target-minutes'), '');
      await tester.pump();
      await tap(tester, 'target-ok');
      expect(slicer.timeStops[slicer.stopIndex].stop.rung, kFastestRung);
      expect(words(tester, 'out-of-reach'), startsWith('1 h is out of reach for this part. The quickest is '));
      slicer.chooseStop(slicer.timeStops[2].stop);
      await tester.pump();
      expect(key('out-of-reach'), findsNothing);
      await close(tester);
    });

    testWidgets('a result that comes by itself puts Save where Slice was: a tap meant for Slice does not land on it', (tester) async {
      slicesAhead();
      server.busy = true;
      await show(tester);
      await openPart(tester);
      expect(enabled(tester, 'slice'), isTrue);
      final where = tester.getCenter(key('slice'));
      server.busy = false;
      for (var i = 0; i < 300 && key('save').evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1)));
        await tester.pump(const Duration(milliseconds: 5));
      }
      await tester.tapAt(where);
      await tester.pump();
      expect(slicer.saving, isFalse);
      await tester.pump(const Duration(seconds: 1));
      await tap(tester, 'save');
      await until(tester, () => saved.isNotEmpty);
      await close(tester);
    });

    testWidgets('an older server: no time until Slice, then about', (tester) async {
      await show(tester);
      await openPart(tester);
      expect(words(tester, 'stop-time'), 'Slice to see the time');
      await slice(tester);
      expect(words(tester, 'stop-time'), '2 h 40');
      expect(words(tester, 'fast-end'), startsWith('Faster · about '));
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
      testWidgets('$label: nothing overflows, whatever the slider says', (tester) async {
        server
          ..supportsNeeded = true
          ..seconds = 47 * 3600 + 1800;
        await show(tester, size: size, text: text);
        await openPart(tester);
        await slice(tester);
        slicer.choosePriority(PrintPriority.leastPlastic);
        expect(slicer.chooseTime(60), TargetReach.tooFast);
        await tester.pump();
        expect(tester.takeException(), isNull, reason: 'every stop marked');
        // By its top: a small screen with large text shows only a strip of the settings.
        await tester.ensureVisible(key('target-time'));
        await tester.pump();
        await tester.tapAt(tester.getTopLeft(key('target-time')) + const Offset(20, 12));
        await tester.pump(const Duration(milliseconds: 500));
        expect(tester.takeException(), isNull, reason: 'typing a time');
        await tester.enterText(key('target-hours'), '1');
        await tap(tester, 'target-ok');
        expect(key('out-of-reach'), findsOneWidget);
        expect(tester.takeException(), isNull, reason: 'out of reach');
        await tester.ensureVisible(key('matters'));
        await tester.pump();
        await tester.tapAt(tester.getTopLeft(key('matters')) + const Offset(20, 12));
        await tester.pump(const Duration(milliseconds: 500));
        expect(find.text('What matters most'), findsOneWidget);
        expect(tester.takeException(), isNull, reason: 'what matters most');
        Navigator.of(tester.element(find.byType(PlateView, skipOffstage: false))).pop();
        await tester.pump(const Duration(milliseconds: 500));
        slicer.setSettings({SettingName.layerHeight: 0.3, SettingName.speed: 200.0, SettingName.walls: 1});
        await tester.pump();
        expect(tester.takeException(), isNull, reason: 'padlocks');
        slicer.setSetting(SettingName.infill, 0.0);
        await tester.pump();
        expect(tester.takeException(), isNull, reason: 'all locked');
        expect(tester.getSize(find.byType(PlateView)).height, greaterThan(100));
        await close(tester);
      });
    }
  });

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
      // Below the edge of the screen until it is scrolled to.
      await tester.scrollUntilVisible(key('credit-packages'), 200);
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
