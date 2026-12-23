// The layer preview on the slicer screen: getting there and back, the slider, and the one fetch of the file it shares with Save.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:didsa_cad_client/layout/layout_mode.dart';
import 'package:didsa_cad_client/slicer/gcode_layers.dart';
import 'package:didsa_cad_client/slicer/layer_view.dart';
import 'package:didsa_cad_client/slicer/plate_view.dart';
import 'package:didsa_cad_client/slicer/slicer_api.dart';
import 'package:didsa_cad_client/slicer/slicer_controller.dart';
import 'package:didsa_cad_client/slicer/slicer_files.dart';
import 'package:didsa_cad_client/slicer/slicer_screen.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_slicer.dart';
import 'support/made_up_gcode.dart';

const _phone = Size(400, 860);
const _pc = Size(1280, 800);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory folder;
  late FakeSlicer server;
  late SlicerController slicer;
  late List<String> saved;

  setUp(() {
    folder = Directory.systemTemp.createTempSync('slicer-layers-');
    server = FakeSlicer()..gcode = utf8.encode(madeUpBracket(layers: 40));
    saved = [];
  });

  tearDown(() => folder.deleteSync(recursive: true));

  Finder key(String name) => find.byKey(ValueKey(name));

  int fetches() => server.calls.where((call) => call.endsWith('/gcode')).length;

  Future<void> until(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 300 && !done(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(done(), isTrue, reason: 'waited too long');
    await tester.pump(const Duration(milliseconds: 700));
  }

  Future<void> tap(WidgetTester tester, String name) async {
    await tester.ensureVisible(key(name));
    await tester.pump();
    await tester.tap(key(name));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  /// The screen with the box sliced.
  Future<void> sliced(WidgetTester tester, {Size size = _phone, double text = 1, Future<GcodeLayers> Function(String)? reader}) async {
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await useFakeServer();
    slicer = SlicerController(
      api: SlicerApi(httpClient: server.client),
      pollEvery: const Duration(milliseconds: 50),
      patience: Duration.zero,
      pause: Duration.zero,
      loader: loadHere,
      reopener: reopenHere,
      saveAfter: Duration.zero,
      designPause: Duration.zero,
      temporaryFolder: () async => folder,
      layerReader: reader ?? (path) async => readGcodeSync(path),
    );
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
          saved.add(file.readAsStringSync());
          return SaveOutcome.saved;
        },
        pickModel: () async {
          final file = File('${folder.path}/bracket.stl')..writeAsBytesSync(boxStl(30, 20, 10));
          return (path: file.path, name: 'bracket.stl', extension: 'stl');
        },
      ),
    ));
    await until(tester, () => slicer.stage == SlicerStage.ready);
    await tap(tester, 'open-first-part');
    await until(tester, () => slicer.parts.isNotEmpty && !slicer.opening);
    await tester.runAsync(() => slicer.slice());
    await until(tester, () => slicer.result != null && !slicer.slicing);
  }

  Future<void> open(WidgetTester tester) async {
    await tap(tester, 'see-layers');
    await until(tester, () => slicer.layers?.data != null || slicer.layers?.problem != null);
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() async {
      slicer.dispose();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
    await tester.pump(const Duration(seconds: 1));
  }

  String number(WidgetTester tester) => tester.widget<Text>(find.descendant(of: key('layer-number'), matching: find.byType(Text))).data!;

  test('layers asked for while a file is on its way to be shared are read before it is moved', () async {
    await useFakeServer();
    slicer = controllerFor(server, folder);
    await slicer.start();
    final model = File('${folder.path}/bracket.stl')..writeAsBytesSync(boxStl(30, 20, 10));
    await slicer.openFile(path: model.path, name: 'bracket.stl', extension: 'stl', askUnit: (_) async => null);
    await slicer.slice();
    final wait = Completer<void>();
    server.hold['GET /jobs/*/gcode'] = wait.future;
    // Share: as the screen does, the file is taken away as soon as it arrives.
    final sharing = slicer.fetchFile().then((file) => file!.rename('${folder.path}/shared.gcode'));
    final looking = slicer.showLayers();
    wait.complete();
    final moved = await sharing;
    await looking;
    expect(slicer.layers!.problem, isNull);
    expect(slicer.layers!.data!.layers, 40);
    expect(moved.existsSync(), isTrue);
    expect(fetches(), 1);
    slicer.dispose();
    await Future<void>.delayed(const Duration(milliseconds: 100));
  });

  testWidgets('the layers, their legend and the slider, and back to the plate', (tester) async {
    await sliced(tester);
    expect(key('see-layers'), findsOneWidget);
    await open(tester);
    expect(find.text('Back to plate'), findsOneWidget);
    expect(number(tester), '40 of 40\n8 mm');
    for (final kind in ['outerWall', 'innerWall', 'infill', 'support', 'other']) {
      expect(key('legend-$kind'), findsOneWidget, reason: kind);
    }
    expect(key('legend-overhang'), findsNothing, reason: 'the file has none');
    expect(key('layer-note-0'), findsNothing);
    // Nothing of the settings, and no part to drag, but the result and Save.
    expect(key('choose-printer'), findsNothing);
    expect(key('open-part'), findsNothing);
    expect(key('save'), findsOneWidget);

    // Up is off at the top; down goes down one.
    expect(tester.widget<IconButton>(key('layer-up')).onPressed, isNull);
    await tap(tester, 'layer-down');
    expect(number(tester), '39 of 40\n7.8 mm');
    await tap(tester, 'layer-up');
    expect(slicer.layers!.layer, 39);
    await tester.drag(key('layer-slider'), const Offset(0, 2000));
    await tester.pump();
    expect(number(tester), '1 of 40\n0.2 mm');
    expect(tester.widget<IconButton>(key('layer-down')).onPressed, isNull);

    expect(slicer.layers!.travel, isFalse, reason: 'travel moves are off at first');
    await tap(tester, 'travel');
    expect(slicer.layers!.travel, isTrue);

    await tap(tester, 'back-to-plate');
    expect(slicer.layers, isNull);
    expect(key('layer-preview'), findsNothing);
    expect(key('choose-printer'), findsOneWidget);
    await close(tester);
  });

  testWidgets('the lines are drawn in the colours of their kinds, and travel only when asked for', (tester) async {
    await sliced(tester);
    await open(tester);
    slicer.layers!.show(10);
    await tester.pump();
    List<Color> colours() {
      final seen = <Color>[];
      expect(
        find.descendant(of: find.byType(PlateView), matching: find.byType(CustomPaint)),
        paints
          ..everything((method, args) {
            if (method == #drawRawPoints) seen.add((args[2] as Paint).color);
            return true;
          }),
      );
      return seen;
    }

    // To the 8 bits a paint keeps.
    int argb(Color c) => c.toARGB32();
    var now = colours().map(argb).toSet();
    expect(now, containsAll([LineKind.outerWall, LineKind.innerWall, LineKind.support, LineKind.infill].map((k) => argb(kLineColors[k]!))));
    expect(now, isNot(contains(argb(kLineColors[LineKind.travel]!))));
    slicer.layers!.showTravel(true);
    await tester.pump();
    now = colours().map(argb).toSet();
    expect(now, contains(argb(kLineColors[LineKind.travel]!)));
    await close(tester);
  });

  testWidgets('the file comes from the server once, for the layers and for Save', (tester) async {
    await sliced(tester);
    await open(tester);
    expect(fetches(), 1);
    await tap(tester, 'save');
    await until(tester, () => saved.isNotEmpty);
    expect(saved.single, utf8.decode(server.gcode));
    expect(fetches(), 1);
    await tester.tap(find.text('OK'));
    await tester.pump(const Duration(milliseconds: 400));
    await tap(tester, 'back-to-plate');
    await open(tester);
    expect(fetches(), 1, reason: 'looking again needs nothing more');
    await close(tester);
  });

  testWidgets('a file that was saved first is the one looked at', (tester) async {
    await sliced(tester);
    await tap(tester, 'save');
    await until(tester, () => saved.isNotEmpty);
    await tester.tap(find.text('OK'));
    await tester.pump(const Duration(milliseconds: 400));
    await open(tester);
    expect(slicer.layers!.data!.layers, 40);
    expect(fetches(), 1);
    await close(tester);
  });

  testWidgets('Save while the file is still on its way waits for it, and it comes once', (tester) async {
    final wait = Completer<void>();
    await sliced(tester);
    server.hold['GET /jobs/*/gcode'] = wait.future;
    await tap(tester, 'see-layers');
    await until(tester, () => fetches() == 1);
    expect(key('reading-layers'), findsOneWidget);
    await tap(tester, 'save');
    wait.complete();
    await until(tester, () => saved.isNotEmpty && slicer.layers?.data != null);
    expect(fetches(), 1);
    await close(tester);
  });

  testWidgets('a file moved away before it could be opened is fetched again', (tester) async {
    var reads = 0;
    await sliced(tester, reader: (path) async {
      if (reads++ == 0) File(path).deleteSync();
      return readGcodeSync(path);
    });
    await open(tester);
    expect(slicer.layers!.data, isNotNull);
    expect((reads, fetches()), (2, 2));
    await close(tester);
  });

  testWidgets('gone back while a file is read, and there again: it is read once', (tester) async {
    final wait = Completer<void>();
    var reads = 0;
    await sliced(tester, reader: (path) async {
      reads++;
      await wait.future;
      return readGcodeSync(path);
    });
    await tap(tester, 'see-layers');
    await until(tester, () => reads == 1);
    await tap(tester, 'back-to-plate');
    await tap(tester, 'see-layers');
    wait.complete();
    await until(tester, () => slicer.layers?.data != null);
    expect(reads, 1);
    await close(tester);
  });

  testWidgets('a change to what would be printed takes the layers off the screen', (tester) async {
    await sliced(tester);
    await open(tester);
    slicer.setSetting(SettingName.infill, 99.0);
    await tester.pump(const Duration(milliseconds: 700));
    expect(slicer.layers, isNull);
    expect(key('layer-preview'), findsNothing);
    expect(key('see-layers'), findsNothing, reason: 'the result is out of date');
    await close(tester);
  });

  testWidgets('a change while the file is on its way: nothing comes up afterwards', (tester) async {
    final wait = Completer<void>();
    await sliced(tester);
    server.hold['GET /jobs/*/gcode'] = wait.future;
    await tap(tester, 'see-layers');
    await until(tester, () => fetches() == 1);
    slicer.setSetting(SettingName.infill, 99.0);
    wait.complete();
    // Until the file has been written, with real waits for the disk.
    await until(tester, () => folder.listSync(recursive: true).any((f) => f is File && f.path.endsWith('.gcode') && f.lengthSync() == server.gcode.length));
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 2)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(slicer.layers, isNull);
    expect(tester.takeException(), isNull);
    await close(tester);
  });

  testWidgets("a file the server no longer has: back on the plate, with the reason", (tester) async {
    await sliced(tester);
    server.instead['GET /jobs/*/gcode'] = [FakeSlicer.refusal('unknown_job', status: 404)];
    await tap(tester, 'see-layers');
    await until(tester, () => slicer.layers == null && slicer.sliceProblem != null);
    expect(key('slice-problem'), findsOneWidget);
    expect(key('slice'), findsOneWidget);
    await close(tester);
  });

  testWidgets('a file that does not arrive whole says so in place of the layers, and can be asked for again', (tester) async {
    await sliced(tester);
    server.instead['GET /jobs/*/gcode'] = [FakeSlicer.refusal('gone_wrong', message: 'The server dropped it.', status: 500)];
    await open(tester);
    expect(tester.widget<Text>(key('layers-problem')).data, 'The server dropped it.');
    expect(key('layer-slider'), findsNothing);
    await tap(tester, 'back-to-plate');
    await open(tester);
    expect(slicer.layers!.data, isNotNull);
    await close(tester);
  });

  testWidgets("a file this device can't read says so", (tester) async {
    await sliced(tester, reader: (path) async => throw const FileSystemException('no room'));
    await open(tester);
    expect(key('layers-problem'), findsOneWidget);
    await close(tester);
  });

  testWidgets("the system's back goes to the plate first, not out of the slicer", (tester) async {
    await sliced(tester);
    await open(tester);
    await tester.binding.handlePopRoute();
    await tester.pump(const Duration(milliseconds: 400));
    expect(slicer.layers, isNull);
    expect(find.byType(SlicerScreen), findsOneWidget);
    expect(key('choose-printer'), findsOneWidget);
    await close(tester);
  });

  testWidgets('a PC: arrows go through the layers and Escape goes back', (tester) async {
    await sliced(tester, size: _pc);
    await open(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    expect(slicer.layers!.layer, 37);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(slicer.layers!.layer, 38);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump(const Duration(milliseconds: 400));
    expect(slicer.layers, isNull);
    await close(tester);
  });

  testWidgets('turning the view does not move a part', (tester) async {
    await sliced(tester);
    final before = slicer.parts.single.placement;
    slicer.select(slicer.parts.single);
    await tester.pump();
    await open(tester);
    await tester.drag(find.byType(PlateView), const Offset(60, 30));
    await tester.tap(find.byType(PlateView));
    await tester.pump(const Duration(milliseconds: 400));
    expect(slicer.parts.single.placement.sameAs(before), isTrue);
    expect(slicer.selected, isNotNull);
    expect(slicer.layers, isNotNull);
    await close(tester);
  });

  for (final (name, size, text) in [
    ('small phone', const Size(320, 560), 1.0),
    ('phone with large text', _phone, 2.0),
    ('phone on its side', const Size(780, 360), 1.3),
    ('PC with large text', _pc, 2.0),
  ]) {
    testWidgets('$name: nothing overflows', (tester) async {
      await sliced(tester, size: size, text: text);
      await open(tester);
      expect(key('layer-slider'), findsOneWidget);
      expect(key('save'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await close(tester);
    });
  }
}
