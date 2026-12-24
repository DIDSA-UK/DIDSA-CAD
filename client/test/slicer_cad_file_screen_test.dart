// Add part with a STEP, IGES or .didsa file on the slicer screen: the questions it asks, and leaving it.
import 'dart:io';

import 'package:didsa_cad_client/layout/layout_mode.dart';
import 'package:didsa_cad_client/slicer/place_as.dart';
import 'package:didsa_cad_client/slicer/slicer_api.dart';
import 'package:didsa_cad_client/slicer/slicer_controller.dart';
import 'package:didsa_cad_client/slicer/slicer_files.dart';
import 'package:didsa_cad_client/slicer/slicer_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_slicer.dart';
import 'support/waits.dart';

const _phone = Size(400, 860);
const _small = Size(320, 568);
const _pc = Size(1280, 800);

void main() {
  late Directory folder;
  late FakeSlicer server;
  late SlicerController slicer;
  late String file;
  List<PickedModel>? more;

  Finder key(String name) => find.byKey(ValueKey(name));

  setUp(() {
    folder = Directory.systemTemp.createTempSync('slicer-cad-screen-');
    file = '${folder.path}/set.step';
    File(file).writeAsStringSync('the file');
    server = FakeSlicer()..features = ['slicer', kSendFeature, kModelFilesFeature, kFilesFeature];
    more = null;
    server.fileResult = {
      'solids': [
        server.solid('Base', [40, 40, 5]),
        server.solid('Lid', [40, 40, 2], at: [50, 0, 0]),
        server.solid('A spare with a name that is far too long for one line of a small phone', [5, 5, 5], hidden: true),
      ],
      'missing': <String>[],
      'left_out': 0,
    };
  });

  tearDown(() => folder.deleteSync(recursive: true));

  Future<void> tap(WidgetTester tester, Finder what) async {
    await tester.ensureVisible(what);
    await tester.pump();
    await tester.tap(what);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> show(WidgetTester tester, {Size size = _phone, double text = 1}) async {
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await useFakeServer();
    slicer = controllerFor(server, folder, pollEvery: const Duration(milliseconds: 50));
    await tester.pumpWidget(MaterialApp(
      builder: (context, child) => LayoutModeHost(
        controller: LayoutModeController(preference: size == _pc ? LayoutPreference.desktop : LayoutPreference.phone),
        child: MediaQuery(data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(text)), child: child!),
      ),
      home: SlicerScreen(
        controller: slicer,
        httpClient: server.client,
        pickModel: () async => (path: file, name: file.split('/').last, extension: file.split('.').last),
        pickMore: () async => more,
      ),
    ));
    await pumpUntil(tester, () => slicer.stage == SlicerStage.ready);
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    slicer.dispose();
    await pumpUntil(tester, () => server.closed);
    await tester.pump(const Duration(seconds: 1));
  }

  /// As a person would, from the empty plate.
  Future<void> add(WidgetTester tester, String until) async {
    await tap(tester, key('open-part').first);
    await pumpUntil(tester, () => key(until).evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 400));
  }

  bool ticked(WidgetTester tester, int i) => tester.widget<CheckboxListTile>(key('solid-$i')).value!;

  testWidgets('which solids: names and sizes, the hidden one not ticked, and only those chosen come', (tester) async {
    await show(tester);
    await add(tester, 'solids-dialog');
    expect([for (var i = 0; i < 3; i++) ticked(tester, i)], [true, true, false]);
    expect(find.text('Base'), findsOneWidget);
    expect(find.textContaining('hidden in the design'), findsOneWidget);
    expect(find.text('Add 2 parts'), findsOneWidget);
    expect(key('solids-missing'), findsNothing);

    await tap(tester, key('solids-none'));
    expect(tester.widget<FilledButton>(key('solids-ok')).onPressed, isNull);
    expect(key('place-apart'), findsNothing);
    await tap(tester, key('solids-all'));
    expect(find.text('Add 3 parts'), findsOneWidget);
    await tap(tester, key('solid-0'));
    await tap(tester, key('solid-2'));
    await tap(tester, key('solids-ok'));
    await pumpUntil(tester, () => slicer.parts.isNotEmpty);
    expect([for (final p in slicer.parts) p.name], ['Lid']);
    await close(tester);
  });

  testWidgets('side by side, and left', (tester) async {
    await show(tester);
    await add(tester, 'solids-dialog');
    await tap(tester, key('solids-cancel'));
    await pumpUntil(tester, () => !slicer.opening);
    expect((slicer.parts.length, slicer.openProblem), (0, null));

    await add(tester, 'solids-dialog');
    await tap(tester, key('place-sideBySide'));
    await tap(tester, key('solids-ok'));
    await pumpUntil(tester, () => slicer.parts.length == 2);
    expect(slicer.parts[1].placement.x - slicer.parts[0].placement.x, closeTo(50, 1e-3));
    await close(tester);
  });

  testWidgets('one object: says that nothing in it will move, and is one part', (tester) async {
    server.features = [...server.features, kJoinFeature];
    await show(tester);
    await add(tester, 'solids-dialog');
    expect(find.textContaining('moving parts will not move'), findsOneWidget);
    await tap(tester, key('place-oneObject'));
    expect(find.text('Add as one object'), findsOneWidget);
    // With one left there is nothing to join.
    await tap(tester, key('solid-0'));
    expect(key('place-oneObject'), findsNothing);
    expect(find.text('Add'), findsOneWidget);
    await tap(tester, key('solid-0'));
    await tap(tester, key('solids-ok'));
    await pumpUntil(tester, () => slicer.parts.isNotEmpty);
    expect([for (final p in slicer.parts) p.name], ['set']);
    await close(tester);
  });

  testWidgets('one object needs a newer server: said, and cannot be chosen', (tester) async {
    await show(tester);
    await add(tester, 'solids-dialog');
    expect(find.text(kJoinNeedsUpdate), findsOneWidget);
    await tester.tap(key('place-oneObject'), warnIfMissed: false);
    await tester.pump();
    expect(find.text('Add 2 parts'), findsOneWidget);
    await tap(tester, key('solids-cancel'));
    await close(tester);
  });

  testWidgets('cancel while the server reads it', (tester) async {
    server.readsFor = 1 << 30;
    await show(tester);
    await add(tester, 'cancel-opening');
    await pumpUntil(tester, () => server.calls.contains('GET /files/file-1'));
    await tester.pump(const Duration(milliseconds: 20));
    expect(find.textContaining('Reading set.step on the server'), findsOneWidget);
    await tap(tester, key('cancel-opening'));
    await pumpUntil(tester, () => server.deleted.isNotEmpty);
    expect(key('cancel-opening'), findsNothing);
    expect(slicer.opening, isFalse);
    await close(tester);
  });

  testWidgets('a design with a file missing: says which, takes it, and says so when it goes on without', (tester) async {
    file = '${folder.path}/rack.didsa';
    File(file).writeAsStringSync('{"schema_version": 2, "document": {"id": "d", "root_part_id": "rack", "parts": [{"id": "rack", "name": "Rack", "features": [], "mates": [], '
        '"occurrences": [{"id": "o", "external_ref": "parts/peg.didsa", "name_override": null, "suppressed": false, "hidden": false, '
        '"transform": {"translation": [0.0, 0.0, 0.0], "rotation_axis": [0.0, 0.0, 1.0], "rotation_angle_degrees": 0.0}}]}]}, "sketches": []}');
    await show(tester);
    await add(tester, 'missing-dialog');
    expect(find.text('parts/peg.didsa'), findsOneWidget);
    // Nothing chosen: still asking.
    await tap(tester, key('missing-choose'));
    expect(key('missing-dialog'), findsOneWidget);
    await tap(tester, key('missing-cancel'));
    await pumpUntil(tester, () => !slicer.opening);
    expect(server.files, isEmpty);

    server.fileResult = {
      'solids': [server.solid('Rack', [40, 40, 5])],
      'missing': ['peg.didsa'],
      'left_out': 0,
    };
    await add(tester, 'missing-dialog');
    await tap(tester, key('missing-without'));
    await pumpUntil(tester, () => key('solids-dialog').evaluate().isNotEmpty);
    expect(find.textContaining('their files were not found: peg.didsa'), findsOneWidget);
    await tap(tester, key('solids-ok'));
    await pumpUntil(tester, () => slicer.parts.isNotEmpty);
    await close(tester);
  });

  for (final (what, size, text) in [('a small phone', _small, 1.0), ('a small phone with large text', _small, 2.0), ('a phone on its side', const Size(640, 320), 1.0), ('a PC', _pc, 1.0)]) {
    testWidgets('the list fits: $what', (tester) async {
      server.fileResult = {
        ...server.fileResult,
        'missing': ['one.didsa', 'another with a long name.didsa'],
      };
      await show(tester, size: size, text: text);
      await add(tester, 'solids-dialog');
      expect(tester.takeException(), isNull);
      await tester.scrollUntilVisible(key('place-oneObject'), 60, scrollable: find.descendant(of: key('solids-dialog'), matching: find.byType(Scrollable)).first);
      expect(tester.takeException(), isNull);
      await tap(tester, key('solids-cancel'));
      await pumpUntil(tester, () => !slicer.opening);
      await close(tester);
    });
  }
}
