// The slicer screen with several parts: the list, the tabs, size, copies, arrange, what it says about overlaps, and that all of it fits.
import 'dart:io';

import 'package:didsa_cad_client/layout/layout_mode.dart';
import 'package:didsa_cad_client/slicer/part_placement.dart';
import 'package:didsa_cad_client/slicer/plate_geometry.dart';
import 'package:didsa_cad_client/slicer/plate_view.dart';
import 'package:didsa_cad_client/slicer/slicer_controller.dart';
import 'package:didsa_cad_client/slicer/slicer_files.dart';
import 'package:didsa_cad_client/slicer/slicer_part.dart';
import 'package:didsa_cad_client/slicer/slicer_screen.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vector_math/vector_math.dart' as vm;

import 'support/fake_slicer.dart';

const _phone = Size(400, 860);
const _pc = Size(1280, 800);

void main() {
  test('many triangles on a plate: the detailed parts are thinned, the simple ones stay whole', () {
    expect(trianglesEach([12, 1000, 1000], 5000), 1000);
    expect(trianglesEach([12, 12, 100000, 100000], 100024), 50000);
    expect(trianglesEach([for (var i = 0; i < 40; i++) 100000, 12], 3000000), 74999);
    expect(trianglesEach([], 10), 1);
    expect(trianglesEach([12, 12], 1), 1);
  });

  late Directory folder;
  late FakeSlicer server;
  late SlicerController slicer;
  late List<String> saved;

  setUp(() {
    folder = Directory.systemTemp.createTempSync('slicer-parts-');
    server = FakeSlicer();
    saved = [];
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

  Future<void> show(WidgetTester tester, {Size size = _phone, double text = 1}) async {
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await useFakeServer();
    slicer = controllerFor(server, folder, pollEvery: const Duration(milliseconds: 50));
    final layout = LayoutModeController(preference: size == _pc ? LayoutPreference.desktop : LayoutPreference.phone);
    await tester.pumpWidget(MaterialApp(
      builder: (context, child) => LayoutModeHost(
        controller: layout,
        child: MediaQuery(data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(text)), child: child!),
      ),
      home: SlicerScreen(
        controller: slicer,
        httpClient: server.client,
        saveFile: (file, name) async {
          saved.add(name);
          return SaveOutcome.saved;
        },
        pickModel: () async {
          final file = File('${folder.path}/picked.stl')..writeAsBytesSync(boxStl(30, 20, 10));
          return (path: file.path, name: 'bracket.stl', extension: 'stl');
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

  Future<void> settle(WidgetTester tester) async {
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> tap(WidgetTester tester, String name) async {
    await tester.ensureVisible(key(name));
    await tester.pump();
    await tester.tap(key(name));
    await settle(tester);
  }

  Future<PlatePart> open(WidgetTester tester, {double x = 30, double y = 20, double z = 10, String name = 'bracket.stl'}) async {
    await tester.runAsync(() async {
      final file = File('${folder.path}/$name')..writeAsBytesSync(boxStl(x, y, z));
      await slicer.openFile(path: file.path, name: name, extension: 'stl', askUnit: (_) async => null);
    });
    await settle(tester);
    return slicer.parts.last;
  }

  Future<void> type(WidgetTester tester, String box, String text) async {
    await tap(tester, box);
    await tester.enterText(find.byType(TextField), text);
    await tester.tap(find.text('OK'));
    await settle(tester);
  }

  Offset spot(WidgetTester tester, double x, double y, double z) {
    final box = tester.getRect(find.byType(PlateView));
    final camera = PlateCamera()..showPlate(PlateBounds.of(slicer.printer!.outline), slicer.printer!.heightMm, box.size);
    return box.topLeft + PlateProjector(camera.orbit, box.size).point(vm.Vector3(x, y, z))!;
  }

  void makeCopies(int count) => slicer
    ..select(slicer.parts.first)
    ..chooseTool(PartTool.copies)
    ..chooseCopies(way: CopyWay.number, count: count)
    ..addCopies()
    ..select(null);

  for (final (label, size) in [('phone', _phone), ('PC', _pc)]) {
    testWidgets('$label: add a second part, find it in the list, rename it, keep it, remove it', (tester) async {
      await show(tester, size: size);
      await tap(tester, 'open-first-part');
      await until(tester, () => !slicer.opening && slicer.parts.isNotEmpty);
      if (size == _pc) expect(find.text('Add part'), findsOneWidget);
      await tap(tester, 'open-part');
      await until(tester, () => !slicer.opening && slicer.parts.length == 2);
      expect(slicer.misplaced, isEmpty);
      final b = slicer.parts.last;

      Future<void> menu(String line) async {
        if (size == _phone && slicer.selected == null) {
          await tap(tester, 'parts');
          expect(find.text('30 × 20 × 10 mm'), findsNWidgets(2));
          await tap(tester, 'part-${b.id}');
          expect(slicer.selected, b);
          expect(key('parts-list'), findsNothing);
        }
        await tap(tester, 'part-menu-${b.id}');
        await tester.tap(key(line));
        await settle(tester);
      }

      await menu('part-rename');
      await tester.enterText(key('part-name'), 'left foot');
      await tester.tap(key('part-name-ok'));
      await settle(tester);
      expect(b.name, 'left foot');
      expect(find.text('left foot'), findsOneWidget);
      await menu('part-keep');
      expect(b.kept, isTrue);
      expect(find.byIcon(Icons.push_pin), findsOneWidget);
      await menu('part-remove');
      expect(slicer.parts, hasLength(1));
      expect(slicer.selected, isNull);
      await tap(tester, 'undo');
      expect(slicer.parts, hasLength(2));
      await close(tester);
    });

    testWidgets('$label: copies by number, grid and fill', (tester) async {
      await show(tester, size: size);
      slicer.select(await open(tester));
      await tester.pump();
      await tap(tester, 'tool-copies');
      expect(find.text('Add 1 copy'), findsOneWidget);
      await tap(tester, 'copies-more');
      expect(find.text('Add 2 copies'), findsOneWidget);
      await type(tester, 'copies-count', '70');
      expect(find.text('Add 70 copies'), findsOneWidget);
      expect(find.textContaining('on more plates'), findsOneWidget);
      expect(find.textContaining('it can spoil the others'), findsOneWidget);
      await tap(tester, 'copies-grid');
      await type(tester, 'copies-across', '9');
      await type(tester, 'copies-back', '1');
      expect(find.textContaining('red ones do not fit'), findsOneWidget);
      final adds = slicer.copiesPlan!.adds;
      expect(adds, lessThan(8));
      expect(find.text('Add $adds copies'), findsOneWidget);
      await tap(tester, 'copies-fill');
      expect(find.text('Add 49 copies'), findsOneWidget);
      await tap(tester, 'copies-add');
      expect(slicer.parts, hasLength(50));
      expect(slicer.misplaced, isEmpty);
      await tap(tester, 'undo');
      expect(slicer.parts, hasLength(1));
      await close(tester);
    });

    testWidgets('$label: size by percent, by a side, mirrored and back', (tester) async {
      await show(tester, size: size);
      final part = await open(tester);
      slicer.select(part);
      await tester.pump();
      await tap(tester, 'tool-size');
      expect(key('size-note'), findsNothing);
      await type(tester, 'size-percent', '105');
      expect(part.placement.scale, 1.05);
      expect(find.textContaining('105% of the original. Holes and fits will change.'), findsOneWidget);
      await type(tester, 'size-y', '40');
      expect(part.placement.scale, closeTo(2, 1e-9));
      expect(part.topMm, closeTo(20, 1e-9));
      // OK without a change is no step, though what is shown is rounded.
      await type(tester, 'size-percent', '33.333');
      final was = part.placement;
      await tap(tester, 'size-x');
      await tester.tap(find.text('OK'));
      await settle(tester);
      expect(part.placement, same(was));
      await tap(tester, 'mirror');
      expect(part.placement.mirrored, isTrue);
      await tap(tester, 'size-reset');
      expect(part.placement.scale, 1);
      await close(tester);
    });

    testWidgets('$label: two that overlap: it names both, Slice is off, and Fix parts them', (tester) async {
      await show(tester, size: size);
      await open(tester);
      final b = await open(tester, name: 'lid.stl');
      slicer
        ..select(b)
        ..moveTo(x: 105, y: 100)
        ..select(null);
      await settle(tester);
      expect(find.textContaining('bracket.stl overlaps lid.stl.'), findsOneWidget);
      expect(find.textContaining('lid.stl overlaps bracket.stl'), findsNothing, reason: 'one problem, said once');
      expect(tester.widget<ButtonStyleButton>(key('slice')).enabled, isFalse);
      await tester.ensureVisible(find.text('Fix'));
      await tester.tap(find.text('Fix'));
      await settle(tester);
      expect(slicer.misplaced, isEmpty);
      await close(tester);
    });

    testWidgets('$label: plates: a tab each, with its own result and Save', (tester) async {
      await show(tester, size: size);
      await open(tester, x: 60, y: 40);
      expect(key('plate-tabs'), findsNothing);
      makeCopies(14);
      await settle(tester);
      expect(slicer.plates, hasLength(2));
      expect(key('plate-1'), findsOneWidget);
      await tap(tester, 'plate-2');
      expect(slicer.plate, slicer.plates[1]);
      await tap(tester, 'slice');
      await until(tester, () => !slicer.slicing);
      await tap(tester, 'save');
      await until(tester, () => saved.isNotEmpty && key('after-save').evaluate().isNotEmpty);
      expect(saved, ['bracket-plate-2.gcode']);
      await tester.tap(find.text('OK'));
      await settle(tester);
      await tap(tester, 'plate-1');
      expect(key('print-time'), findsNothing);
      expect(tester.widget<ButtonStyleButton>(key('slice')).enabled, isTrue);
      server.runsFor = 1 << 30;
      await tap(tester, 'slice');
      expect(key('cancel-slice'), findsOneWidget);
      // The finished one can be saved meanwhile; the other shows what is going on.
      await tap(tester, 'plate-2');
      expect(key('save').hitTestable(), findsOneWidget);
      slicer
        ..select(slicer.parts.first)
        ..moveTo(x: 60)
        ..select(null);
      await settle(tester);
      expect(find.text('Slicing plate 1…'), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
      await tap(tester, 'cancel-slice');
      expect(slicer.slicing, isFalse);
      await close(tester);
    });

    testWidgets('$label: arrange asks which when there are several plates', (tester) async {
      await show(tester, size: size);
      await open(tester, x: 60, y: 40);
      makeCopies(14);
      slicer.showPlate(slicer.plates.last);
      await settle(tester);
      await tap(tester, 'arrange');
      expect(find.text('Only plate 2'), findsOneWidget);
      await tap(tester, 'arrange-all');
      await until(tester, () => !slicer.arranging);
      expect(slicer.toolProblem, isNull);
      expect(server.arranged, hasLength(1));
      expect((server.arranged.single['items'] as List), hasLength(15));
      await close(tester);
    });
  }

  testWidgets('no room: it says so, and offers another plate', (tester) async {
    await show(tester);
    await open(tester, x: 150, y: 190);
    final lid = await open(tester, x: 160, y: 60, name: 'lid.stl');
    expect(find.text('lid.stl is not on the plate. There is no room for it here.'), findsOneWidget);
    await tester.ensureVisible(find.text('Put it on a new plate'));
    await tester.tap(find.text('Put it on a new plate'));
    await settle(tester);
    expect((slicer.plates.length, slicer.parts.single), (2, lid));
    expect(slicer.canSlice, isTrue);
    await close(tester);
  });

  testWidgets('too large for the printer: shrink to fit', (tester) async {
    await show(tester);
    final part = await open(tester, x: 400);
    expect(find.text('Fix'), findsNothing);
    await tester.ensureVisible(find.text('Shrink to fit'));
    await tester.tap(find.text('Shrink to fit'));
    await settle(tester);
    expect(part.problem, isNull);
    expect(part.placement.scale, lessThan(0.72));
    await close(tester);
  });

  testWidgets('51 parts: said before the server is asked', (tester) async {
    await show(tester);
    await open(tester, x: 10, y: 10);
    makeCopies(49);
    await settle(tester);
    expect(key('too-many'), findsNothing);
    await open(tester, x: 5, y: 5, name: 'pin.stl');
    expect(find.textContaining('There are 51 parts on this plate, and one print can have 50 at most.'), findsOneWidget);
    expect(tester.widget<ButtonStyleButton>(key('slice')).enabled, isFalse);
    expect(server.orders, isEmpty);
    await close(tester);
  });

  testWidgets('many parts in one print: what that means is said with the time', (tester) async {
    await show(tester);
    await open(tester);
    makeCopies(5);
    await settle(tester);
    await tap(tester, 'slice');
    await until(tester, () => !slicer.slicing);
    expect(find.text('6 parts in one print of 2 h 40. If one comes loose it can spoil the others.'), findsOneWidget);
    await close(tester);
  });

  testWidgets('an older server: no Arrange and no Keep here, the rest works', (tester) async {
    server.features = ['slicer'];
    await show(tester);
    final part = await open(tester);
    makeCopies(2);
    await settle(tester);
    expect(key('arrange'), findsNothing);
    slicer.select(part);
    await tester.pump();
    await tap(tester, 'part-menu-${part.id}');
    expect(key('part-keep'), findsNothing);
    expect(key('part-remove'), findsOneWidget);
    await tester.tapAt(const Offset(5, 5));
    await settle(tester);
    await close(tester);
  });

  testWidgets('a mouse drags one part up to another: it clicks into line, and both are red when it goes too far', (tester) async {
    await show(tester, size: _pc);
    final a = await open(tester), b = await open(tester, name: 'lid.stl');
    slicer
      ..select(a)
      ..moveTo(x: 60, y: 60)
      ..select(b)
      ..moveTo(x: 140, y: 140);
    await settle(tester);
    final mouse = await tester.startGesture(spot(tester, 140, 140, 10), kind: PointerDeviceKind.mouse);
    await mouse.moveTo(spot(tester, 130, 110, 10));
    await mouse.moveTo(spot(tester, 120, 61, 10));
    expect((b.placement.y, b.problem), (60, null));
    await mouse.moveTo(spot(tester, 70, 61, 10));
    expect((a.problem, b.problem), (PlateProblem.overlap, PlateProblem.overlap));
    await mouse.moveTo(spot(tester, 100, 140, 10));
    expect((a.problem, b.problem), (null, null));
    await mouse.up();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pump();
    expect(slicer.parts, [a]);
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
    testWidgets('$label: nothing overflows with many parts and plates', (tester) async {
      await show(tester, size: size, text: text);
      await open(tester, x: 60, y: 40, name: 'a bracket with quite a long name for its file.stl');
      makeCopies(60);
      for (final part in slicer.parts.take(6).toList()) {
        slicer
          ..keepHere(part, true)
          ..select(part)
          ..moveTo(x: 100, y: 100);
      }
      await settle(tester);
      expect(slicer.plates.length, greaterThan(4));
      expect(tester.takeException(), isNull, reason: 'overlapping');
      for (final tool in PartTool.values) {
        slicer.chooseTool(tool);
        for (final way in CopyWay.values) {
          slicer.chooseCopies(way: way, count: 150, across: 12, back: 12, gap: 1.25);
          await tester.pump();
          expect(tester.takeException(), isNull, reason: '$tool $way');
        }
        expect(tester.getSize(find.byType(PlateView)).height, greaterThan(100), reason: '$tool');
      }
      slicer.select(null);
      await settle(tester);
      expect(tester.takeException(), isNull, reason: 'none selected');
      expect(key('plate-tabs').hitTestable(), findsOneWidget);
      if (size != _pc) {
        await tap(tester, 'parts');
        expect(tester.takeException(), isNull, reason: 'the list');
      }
      await tap(tester, 'part-menu-${slicer.parts.first.id}');
      expect(tester.takeException(), isNull, reason: 'the menu');
      await tester.tap(key('part-rename'));
      await settle(tester);
      expect(tester.takeException(), isNull, reason: 'rename');
      await tester.tap(find.text('Cancel'));
      await settle(tester);
      if (size != _pc) {
        await tester.tapAt(const Offset(4, 4));
        await settle(tester);
      }
      slicer.showPlate(slicer.plates[1]);
      await tester.pump();
      await tap(tester, 'arrange');
      expect(tester.takeException(), isNull, reason: 'which plates');
      await tester.tapAt(const Offset(4, 4));
      await settle(tester);
      await tap(tester, 'slice');
      await until(tester, () => !slicer.slicing);
      expect(tester.takeException(), isNull, reason: 'sliced');
      expect(key('save').hitTestable(), findsOneWidget);
      slicer.showPlate(slicer.plates.first);
      await settle(tester);
      expect(tester.takeException(), isNull, reason: 'another plate');
      expect(key('slice').hitTestable(), findsOneWidget);
      await close(tester);
    });
  }
}
