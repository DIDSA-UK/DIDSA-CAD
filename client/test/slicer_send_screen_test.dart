// The slicer screen: what other screens send it, newer versions, recent prints, and a plate shown with no server.
import 'dart:io';

import 'package:didsa_cad_client/layout/layout_mode.dart';
import 'package:didsa_cad_client/slicer/design_link.dart';
import 'package:didsa_cad_client/slicer/incoming.dart';
import 'package:didsa_cad_client/slicer/place_as.dart';
import 'package:didsa_cad_client/slicer/saved_prints.dart';
import 'package:didsa_cad_client/slicer/slicer_api.dart';
import 'package:didsa_cad_client/slicer/send_from_design.dart';
import 'package:didsa_cad_client/slicer/slicer_controller.dart';
import 'package:didsa_cad_client/slicer/slicer_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_slicer.dart';

const _phone = Size(400, 860);
const _small = Size(320, 568);
const _pc = Size(1280, 800);

void main() {
  late Directory folder;
  late FakeSlicer server;
  late PrintStore prints;
  late SlicerController slicer;
  late OpenDesign design;

  setUp(() {
    folder = Directory.systemTemp.createTempSync('slicer-send-');
    server = FakeSlicer();
    server.design.addAll({
      '|plate': DesignBody('Plate', 'plate-1', boxStl(60, 40, 5)),
      'a|peg': DesignBody('Peg', 'peg-1', boxStl(10, 10, 30)),
    });
    prints = PrintStore(folder: () async => Directory('${folder.path}/kept'));
    OpenDesign.current = design = OpenDesign('design', sessionId: 'session', name: 'Rack');
  });

  tearDown(() {
    OpenDesign.current = null;
    folder.deleteSync(recursive: true);
  });

  Finder key(String name) => find.byKey(ValueKey(name));

  Future<void> until(WidgetTester tester, bool Function() done) async {
    // By the clock: on a busy machine real file work can take longer than any number of short steps.
    final waited = Stopwatch()..start();
    while (!done() && waited.elapsed < const Duration(seconds: 20)) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(done(), isTrue, reason: 'waited too long');
    await tester.pump(const Duration(milliseconds: 400));
  }

  /// Real file work that nothing on the screen waits for.
  Future<void> rest(WidgetTester tester) async {
    for (var i = 0; i < 30; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1)));
      await tester.pump(const Duration(milliseconds: 20));
    }
  }

  Future<void> tap(WidgetTester tester, Finder what) async {
    await tester.ensureVisible(what);
    await tester.pump();
    await tester.tap(what);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  Widget app(Widget home, {Size size = _phone, double text = 1}) => MaterialApp(
        builder: (context, child) => LayoutModeHost(
          controller: LayoutModeController(preference: size == _pc ? LayoutPreference.desktop : LayoutPreference.phone),
          child: MediaQuery(data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(text)), child: child!),
        ),
        home: home,
      );

  Future<void> show(WidgetTester tester, {SlicerIncoming? incoming, Size size = _phone, double text = 1, bool fresh = true}) async {
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    if (fresh) await useFakeServer();
    slicer = controllerFor(server, folder, pollEvery: const Duration(milliseconds: 50), prints: prints);
    await tester.pumpWidget(app(SlicerScreen(controller: slicer, httpClient: server.client, incoming: incoming), size: size, text: text));
    await until(tester, () => slicer.stage != SlicerStage.loading && (!slicer.opening || find.byType(SimpleDialog).evaluate().isNotEmpty));
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    slicer.dispose();
    var put = false;
    prints.settled().then((_) => put = true);
    await until(tester, () => put);
    await rest(tester);
    await tester.pump(const Duration(seconds: 1));
  }

  IncomingBodies both() => IncomingBodies(design, [BodyRef(const [], 'plate'), BodyRef(const ['a'], 'peg')]);

  testWidgets('sent to an empty plate: there at once, with nothing asked', (tester) async {
    await show(tester, incoming: both());
    await until(tester, () => slicer.parts.length == 2);
    expect(find.text('Where should it go?'), findsNothing);
    expect(find.text('2 parts'), findsOneWidget);
    await close(tester);
  });

  for (final (choice, plates, parts) in [('thisPlate', 1, 3), ('newPlate', 2, 2), ('newPrint', 1, 2)]) {
    testWidgets('sent to a plate with a part: asks, and $choice does as it says', (tester) async {
      await show(tester, incoming: IncomingBodies(design, [BodyRef(const [], 'plate')]));
      await until(tester, () => slicer.parts.length == 1);
      await rest(tester);
      await close(tester);
      await show(tester, incoming: both(), fresh: false);
      expect(find.text('Where should it go?'), findsOneWidget);
      expect(slicer.parts, hasLength(1), reason: 'nothing yet');
      await tap(tester, key('send-$choice'));
      await until(tester, () => !slicer.opening && slicer.parts.length == parts);
      expect(slicer.plates, hasLength(plates));
      if (choice == 'newPrint') {
        SavedPrints? found;
        slicer.recentPrints().then((all) => found = all);
        await until(tester, () => found != null);
        expect(found!.prints, hasLength(2));
      }
      await close(tester);
    });
  }

  testWidgets('a file from the mesh viewer; one of unknown size still asks', (tester) async {
    final file = File('${folder.path}/tiny.stl')..writeAsBytesSync(boxStl(0.03, 0.02, 0.01));
    await show(tester, incoming: IncomingFile(path: file.path, name: 'tiny.stl', extension: 'stl'));
    await until(tester, () => find.text('What size is this part?').evaluate().isNotEmpty);
    await tap(tester, key('unit-metres'));
    await until(tester, () => slicer.parts.isNotEmpty);
    expect(slicer.parts.single.topMm, closeTo(10, 1e-3));
    await close(tester);
  });

  testWidgets('no server at first: what was sent waits for it', (tester) async {
    server.installed = false;
    await show(tester, incoming: both());
    expect(key('slicer-unavailable'), findsOneWidget);
    server.installed = true;
    await tap(tester, key('slicer-retry'));
    await until(tester, () => slicer.parts.length == 2);
    await close(tester);
  });

  testWidgets('sent while the server fails over the printer: another printer brings it to the plate', (tester) async {
    await show(tester, incoming: IncomingBodies(design, [BodyRef(const [], 'plate')]));
    await until(tester, () => slicer.parts.length == 1);
    final printer = slicer.printer!.id, other = slicer.printers.firstWhere((p) => p.id != printer);
    await rest(tester);
    await close(tester);
    server.instead['GET /printers/$printer'] = [for (var i = 0; i < 9; i++) FakeSlicer.json({'detail': 'down'}, 500)];
    server.instead['GET /printers/${other.id}'] = [FakeSlicer.json({'detail': 'down'}, 500)];
    server.instead['GET /defaults'] = [for (var i = 0; i < 2; i++) FakeSlicer.json({'detail': 'down'}, 500)];
    await show(tester, incoming: both(), fresh: false);
    expect(slicer.offline, isNotNull);
    expect(find.text('Where should it go?'), findsNothing);
    server.instead.clear();
    await tester.pump(const Duration(seconds: 6));
    await tap(tester, key('choose-printer'));
    await until(tester, () => find.textContaining('Boxy').evaluate().isNotEmpty);
    await tap(tester, find.textContaining('Boxy').last);
    await until(tester, () => find.text('Where should it go?').evaluate().isNotEmpty);
    await tap(tester, key('send-thisPlate'));
    await until(tester, () => slicer.parts.length == 3);
    await close(tester);
  });

  testWidgets('sent while only the kept plate can be shown: waits for Try again, and asks then', (tester) async {
    await show(tester, incoming: IncomingBodies(design, [BodyRef(const [], 'plate')]));
    await until(tester, () => slicer.parts.length == 1);
    await rest(tester);
    await close(tester);
    server.installed = false;
    await show(tester, incoming: both(), fresh: false);
    expect(find.text('Where should it go?'), findsNothing);
    expect(find.textContaining('once the server can be reached'), findsOneWidget);
    server.installed = true;
    await tester.pump(const Duration(seconds: 5));
    await tester.pump(const Duration(seconds: 1));
    await tap(tester, find.text('Try again'));
    await until(tester, () => find.text('Where should it go?').evaluate().isNotEmpty);
    await tap(tester, key('send-thisPlate'));
    await until(tester, () => slicer.parts.length == 3);
    await close(tester);
  });

  testWidgets('a new print when this one cannot be kept: asks again, says why, and loses neither', (tester) async {
    await show(tester, incoming: IncomingBodies(design, [BodyRef(const [], 'plate')]));
    await until(tester, () => slicer.parts.length == 1);
    await rest(tester);
    final id = slicer.printId!;
    await close(tester);
    await show(tester, incoming: both(), fresh: false);
    await rest(tester);
    final own = Directory('${folder.path}/kept/$id')..deleteSync(recursive: true);
    File(own.path).writeAsStringSync('');
    slicer.rename(slicer.parts.single, 'arranged');
    await tap(tester, key('send-newPrint'));
    await until(tester, () => key('send-where-problem').evaluate().isNotEmpty);
    expect(slicer.parts.single.name, 'arranged');
    await tap(tester, key('send-thisPlate'));
    await until(tester, () => slicer.parts.length == 3);
    await close(tester);
  });

  for (final (label, size) in [('phone', _phone), ('PC', _pc)]) {
    testWidgets('$label: a newer version is offered when the app comes back, and taken', (tester) async {
      await show(tester, incoming: both(), size: size);
      await until(tester, () => slicer.parts.length == 2);
      expect(key('design-news'), findsNothing);
      server.design['a|peg'] = DesignBody('Peg', 'peg-2', boxStl(10, 10, 44));
      server.design.remove('|plate');
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await until(tester, () => key('design-news').evaluate().isNotEmpty);
      expect(find.textContaining('newer version of Peg in Rack'), findsOneWidget);
      expect(find.textContaining('Plate is no longer in Rack'), findsOneWidget);
      if (size == _phone) await tap(tester, key('parts'));
      expect(find.text('Newer version'), findsOneWidget);
      expect(find.text('No longer in the design'), findsOneWidget);
      await tap(tester, key('part-update-${slicer.parts.last.id}'));
      await until(tester, () => !slicer.updating && slicer.parts.last.topMm > 40);
      expect(find.text('Newer version'), findsNothing);
      if (size == _phone) {
        await tester.tapAt(const Offset(200, 20));
        await tester.pump(const Duration(milliseconds: 500));
      }
      await tap(tester, find.descendant(of: key('design-gone'), matching: find.text('OK')));
      expect(key('design-gone'), findsNothing);
      await close(tester);
    });

    testWidgets('$label: recent prints: open, rename, delete, and what they take', (tester) async {
      await show(tester, incoming: both(), size: size);
      await until(tester, () => slicer.parts.length == 2);
      final first = slicer.printId!;
      await tap(tester, key('recent'));
      await until(tester, () => key('print-$first').evaluate().isNotEmpty);
      expect(find.textContaining('Open now · 2 parts · '), findsOneWidget);
      expect(key('prints-space'), findsOneWidget);
      expect(key('prints-delete-all'), findsNothing);
      await tap(tester, key('new-print'));
      await until(tester, () => !slicer.hasParts);
      expect(key('recent-prints'), findsNothing);
      await tap(tester, key('recent'));
      await until(tester, () => key('print-$first').evaluate().isNotEmpty);
      await tap(tester, key('print-menu-$first'));
      await tap(tester, key('print-rename'));
      await tester.enterText(key('part-name'), 'For the shed');
      await tap(tester, key('part-name-ok'));
      await until(tester, () => find.text('For the shed').evaluate().isNotEmpty);
      await tap(tester, key('print-$first'));
      await until(tester, () => slicer.parts.length == 2 && key('recent-prints').evaluate().isEmpty);
      await tap(tester, key('recent'));
      await until(tester, () => key('print-$first').evaluate().isNotEmpty);
      await tap(tester, key('new-print'));
      await until(tester, () => !slicer.hasParts);
      await tap(tester, key('recent'));
      await until(tester, () => key('print-menu-$first').evaluate().isNotEmpty);
      await tap(tester, key('print-menu-$first'));
      await tap(tester, key('print-delete'));
      expect(find.text('Delete For the shed?'), findsOneWidget);
      await tap(tester, key('print-delete-ok'));
      await until(tester, () => key('print-$first').evaluate().isEmpty);
      expect(Directory('${folder.path}/kept').listSync(), isEmpty);
      await close(tester);
    });
  }

  testWidgets('no server later: the plate is shown, says why it cannot be sliced, and Try again brings it back', (tester) async {
    await show(tester, incoming: both());
    await until(tester, () => slicer.parts.length == 2);
    await rest(tester);
    await close(tester);
    server.installed = false;
    await show(tester, fresh: false);
    expect(slicer.parts, hasLength(2));
    expect(find.textContaining("can't be sliced now"), findsOneWidget);
    expect(tester.widget<FilledButton>(key('slice')).onPressed, isNull);
    await tap(tester, key('choose-printer'));
    expect(find.text('Connect the server to choose another.'), findsOneWidget);
    server.installed = true;
    await tap(tester, find.text('Try again'));
    await until(tester, () => slicer.stage == SlicerStage.ready && slicer.offline == null);
    expect(key('offline'), findsNothing);
    expect(slicer.canSlice, isTrue);
    await close(tester);
  });

  for (final (label, size, text) in [('a small phone', _small, 1.0), ('a small phone with large text', _small, 2.0), ('a phone on its side', const Size(860, 400), 1.3), ('a PC with large text', _pc, 2.0)]) {
    testWidgets('everything fits: $label', (tester) async {
      await show(tester, incoming: both(), size: size, text: text);
      await until(tester, () => slicer.parts.length == 2);
      server.design['a|peg'] = DesignBody('Peg', 'peg-2', boxStl(10, 10, 44));
      server.design.remove('|plate');
      slicer.checkDesign();
      await until(tester, () => key('design-news').evaluate().isNotEmpty);
      await tap(tester, key('recent'));
      await until(tester, () => key('print-${slicer.printId}').evaluate().isNotEmpty);
      expect(tester.takeException(), isNull);
      await close(tester);

      final session = SendSession(design, () async => [
            (ref: BodyRef(const [], 'plate'), name: 'A plate with a long name that takes two lines', shown: true, solid: true),
            (ref: BodyRef(const ['a'], 'peg'), name: 'Peg', shown: true, solid: true),
            (ref: BodyRef(const ['b'], 'peg'), name: 'Peg 2', shown: false, solid: true),
            (ref: BodyRef(const [], 'skin'), name: 'Skin', shown: true, solid: false),
          ]);
      await tester.pumpWidget(app(Scaffold(body: Stack(children: [Positioned.fill(child: SendPanel(session: session, onSend: () {}, onOpenSlicer: () {}, onCancel: () {}, rolledBack: 2))])), size: size, text: text));
      await tester.pump();
      expect(find.text('Send 2 parts', skipOffstage: false), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      session.dispose();
    });
  }

  testWidgets('one object: what is gone from the design is named before Update leaves it out', (tester) async {
    server.features = [...server.features, kJoinFeature];
    await show(tester, incoming: IncomingBodies(design, [BodyRef(const [], 'plate'), BodyRef(const ['a'], 'peg')], placeAs: PlaceAs.oneObject));
    await until(tester, () => slicer.parts.length == 1);
    expect(slicer.parts.single.source, isA<JoinedLink>());
    server.design.remove('a|peg');
    slicer.checkDesign();
    await until(tester, () => key('design-news').evaluate().isNotEmpty);
    expect(find.textContaining('Peg is no longer in '), findsOneWidget);
    await tap(tester, find.descendant(of: key('design-news'), matching: find.text('Update')));
    await until(tester, () => !slicer.updating && key('design-news').evaluate().isEmpty);
    expect(key('design-leaving'), findsNothing);
    await close(tester);
  });

  testWidgets('the panel: all that are shown are ticked, a surface cannot be, and they go as separate parts at first', (tester) async {
    final session = SendSession(design, () async => [
          (ref: BodyRef(const [], 'plate'), name: 'Plate', shown: true, solid: true),
          (ref: BodyRef(const ['a'], 'peg'), name: 'Peg', shown: true, solid: true),
          (ref: BodyRef(const ['b'], 'peg'), name: 'Peg 2', shown: false, solid: true),
          (ref: BodyRef(const [], 'skin'), name: 'Skin', shown: true, solid: false),
        ], canJoin: true);
    var sent = 0;
    await tester.pumpWidget(app(Scaffold(body: Stack(children: [Positioned.fill(child: SendPanel(session: session, onSend: () => sent++, onOpenSlicer: () {}, onCancel: () {}))]))));
    await tester.pump();
    bool? ticked(int i) => tester.widget<CheckboxListTile>(key('send-body-$i')).value;
    expect([for (var i = 0; i < 4; i++) ticked(i)], [true, true, false, false]);
    expect(find.text('Hidden'), findsOneWidget);
    expect(find.textContaining('A surface, not a solid'), findsOneWidget);
    expect(tester.widget<CheckboxListTile>(key('send-body-3')).onChanged, isNull);
    expect(session.toSend.placeAs, PlaceAs.apart);
    await tap(tester, key('place-sideBySide'));
    expect(session.toSend.placeAs, PlaceAs.sideBySide);
    await tap(tester, key('send-body-2'));
    expect(find.text('Send 3 parts'), findsOneWidget);
    await tap(tester, key('place-oneObject'));
    expect(session.toSend.placeAs, PlaceAs.oneObject);
    expect(find.text('Send as one object'), findsOneWidget);
    await tap(tester, key('send-none'));
    expect(tester.widget<FilledButton>(key('send-ok')).onPressed, isNull);
    await tap(tester, key('send-body-1'));
    await tap(tester, key('send-ok'));
    expect(sent, 1);
    expect((session.toSend.bodies.single, session.toSend.placeAs), (BodyRef(const ['a'], 'peg'), PlaceAs.apart));
    await tester.pumpWidget(const SizedBox());
    session.dispose();
  });
}
