// The screens for all settings, and for printers and filaments of the user's own.
import 'dart:convert';
import 'dart:io';

import 'package:didsa_cad_client/layout/layout_mode.dart';
import 'package:didsa_cad_client/slicer/my_profiles.dart';
import 'package:didsa_cad_client/slicer/setting_table.dart';
import 'package:didsa_cad_client/slicer/slicer_api.dart';
import 'package:didsa_cad_client/slicer/slicer_controller.dart';
import 'package:didsa_cad_client/slicer/slicer_files.dart';
import 'package:didsa_cad_client/slicer/slicer_pickers.dart';
import 'package:didsa_cad_client/slicer/slicer_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_slicer.dart';
import 'support/own_profiles.dart';
import 'support/waits.dart';

const _phone = Size(400, 860);
const _pc = Size(1280, 800);

void main() {
  late Directory folder;
  late FakeSlicer server;
  late SlicerController slicer;
  late Map<String, String> files;
  String? picked;

  setUp(() {
    folder = Directory.systemTemp.createTempSync('slicer-own-screen-');
    server = FakeSlicer()
      ..more = {...kMadeUpSettings}
      ..features.add(kOwnProfilesFeature);
    files = {};
    picked = null;
  });

  tearDown(() => folder.deleteSync(recursive: true));

  Finder key(String name) => find.byKey(ValueKey(name));

  Future<void> until(WidgetTester tester, bool Function() done) async {
    await pumpUntil(tester, done);
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> show(WidgetTester tester, {Size size = _phone, double text = 1, List<MyProfile> mine = const []}) async {
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await useFakeServer(remembered: {
      'slicer_my_printers': [for (final p in mine.whereType<MyPrinter>()) jsonEncode(p.toJson())],
      'slicer_my_filaments': [for (final f in mine.whereType<MyFilament>()) jsonEncode(f.toJson())],
    });
    slicer = controllerFor(server, folder);
    await tester.pumpWidget(MaterialApp(
      builder: (context, child) => LayoutModeHost(
        controller: LayoutModeController(preference: size == _pc ? LayoutPreference.desktop : LayoutPreference.phone),
        child: MediaQuery(data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(text)), child: child!),
      ),
      home: SlicerScreen(
        controller: slicer,
        httpClient: server.client,
        pickProfile: () async => picked,
        saveFile: (file, name) async {
          files[name] = file.readAsStringSync();
          return SaveOutcome.saved;
        },
      ),
    ));
    await until(tester, () => slicer.stage == SlicerStage.ready);
  }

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
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(key(name));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> type(WidgetTester tester, String name, String text) async {
    await tester.ensureVisible(key(name));
    await tester.enterText(key(name), text);
    await tester.pump(const Duration(milliseconds: 50));
  }

  bool enabled(WidgetTester tester, String name) => tester.widget<ButtonStyleButton>(key(name)).enabled;
  bool? confirmed(WidgetTester tester) => tester.widget<CheckboxListTile>(key('form-confirm')).value;

  Future<void> openMine(WidgetTester tester, {String card = 'choose-printer'}) async {
    await tap(tester, card);
    await tap(tester, 'picker-own');
    await until(tester, () => key('add-mine').evaluate().isNotEmpty);
  }

  testWidgets('gaps: found by what people call it, with all there is to know where it is set', (tester) async {
    await show(tester, size: _phone, text: 2);
    await tap(tester, 'all-settings');
    await type(tester, 'settings-search', 'hinge');
    expect(find.text('0.1 mm'), findsOneWidget);
    expect(find.textContaining('no promise that parts will move'), findsNothing);
    await tap(tester, 'all-closed_gap_mm');
    expect(find.textContaining('no promise that parts will move'), findsOneWidget);
    await type(tester, 'setting-field', '0');
    await tap(tester, 'setting-ok');
    expect(slicer.setting('closed_gap_mm'), 0);
    await close(tester);
  });

  for (final (label, size, text) in [('phone', _phone, 1.0), ('PC', _pc, 1.0), ('phone with large text', _phone, 2.0)]) {
    testWidgets('$label: a setting is found, changed, marked and put back', (tester) async {
      await show(tester, size: size, text: text);
      await tap(tester, 'all-settings');
      expect(find.text('All settings'), findsWidgets);
      expect(key('only-changed'), findsNothing);
      await type(tester, 'settings-search', 'tolerance');
      expect(key('all-hole_size_mm'), findsOneWidget);
      expect(key('all-infill_pattern'), findsNothing);
      await tap(tester, 'all-hole_size_mm');
      await type(tester, 'setting-field', '2');
      expect(find.text('Choose from -1 to 1 mm.'), findsOneWidget);
      expect(enabled(tester, 'setting-ok'), isFalse);
      await type(tester, 'setting-field', '-0.2');
      await tap(tester, 'setting-ok');
      expect(slicer.setting('hole_size_mm'), -0.2);
      expect(find.text('-0.2 mm'), findsOneWidget);
      expect(find.byTooltip('Back to 0 mm'), findsOneWidget);
      await type(tester, 'settings-search', '');
      await tap(tester, 'only-changed');
      expect(find.byType(ListTile), findsOneWidget);
      await tap(tester, 'back-hole_size_mm');
      expect(slicer.isChanged('hole_size_mm'), isFalse);
      expect(find.text('Everything is as the printer has it.'), findsOneWidget);
      await close(tester);
    });
  }

  testWidgets('a word is chosen from those both know, and the panel says how many are changed', (tester) async {
    await show(tester);
    await tap(tester, 'all-settings');
    await type(tester, 'settings-search', 'pattern');
    await tap(tester, 'all-infill_pattern');
    expect(find.text('Grid (usual)'), findsOneWidget);
    expect(find.textContaining('new'), findsNothing);
    await tap(tester, 'word-gyroid');
    expect(slicer.setting('infill_pattern'), 'gyroid');
    await tester.pageBack();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('All settings · 1 more changed'), findsOneWidget);
    await close(tester);
  });

  testWidgets('an older server has no such button', (tester) async {
    server.more = {};
    server.features.remove(kOwnProfilesFeature);
    await show(tester);
    expect(key('all-settings'), findsNothing);
    await tap(tester, 'choose-printer');
    expect(key('picker-own'), findsNothing);
    await close(tester);
  });

  for (final (label, size, text) in [('phone', _phone, 1.0), ('PC', _pc, 1.0), ('phone with large text', _phone, 2.0)]) {
    testWidgets('$label: a printer is made, confirmed, kept and used', (tester) async {
      await show(tester, size: size, text: text);
      await openMine(tester);
      await tap(tester, 'add-mine');
      expect(key('form-name'), findsNothing, reason: 'nothing to fill in before there is a base');
      await tap(tester, 'form-base');
      await tap(tester, 'printer-tested');
      await until(tester, () => key('form-name').evaluate().isNotEmpty);
      expect(tester.widget<TextField>(key('field-width_mm')).controller!.text, '200');
      expect(enabled(tester, 'form-save'), isFalse);
      await type(tester, 'form-name', 'Shed printer');
      await type(tester, 'field-width_mm', '300');
      await type(tester, 'field-depth_mm', '300');
      await type(tester, 'field-max_nozzle_c', '400');
      expect(find.text('Choose from 150 to 300.'), findsOneWidget);
      expect(tester.widget<CheckboxListTile>(key('form-confirm')).onChanged, isNull);
      await type(tester, 'field-max_nozzle_c', '280');
      expect(find.textContaining('harmful fumes'), findsOneWidget);
      expect(enabled(tester, 'form-save'), isFalse, reason: 'not confirmed');
      await tap(tester, 'form-confirm');
      expect(enabled(tester, 'form-save'), isTrue);
      // Any of what was confirmed changes: confirm again.
      await type(tester, 'field-max_nozzle_c', '260');
      expect((confirmed(tester), enabled(tester, 'form-save')), (false, false));
      await tap(tester, 'form-code');
      expect(find.textContaining('made up start of tested'), findsOneWidget);
      expect(find.descendant(of: key('code-Before the print'), matching: find.byType(TextField)), findsNothing);
      await tap(tester, 'form-confirm');
      await tap(tester, 'form-save');
      await until(tester, () => slicer.myPrinters.isNotEmpty && key('add-mine').evaluate().isNotEmpty);
      final made = slicer.myPrinters.single;
      expect((made.name, made.base, made.confirmed, made.numbers['max_nozzle_c'], made.numbers['height_mm']), ('Shed printer', 'tested', true, 260, 180));
      expect(slicer.printer!.id, 'tested', reason: 'kept, not chosen');
      await tap(tester, 'mine-${made.id}');
      await until(tester, () => slicer.printer!.id == made.id);
      expect(find.textContaining('Yours. $kNotTested'), findsOneWidget);
      await close(tester);
    });
  }

  testWidgets('a base that could not be had can be chosen again', (tester) async {
    await show(tester);
    await openMine(tester);
    await tap(tester, 'add-mine');
    server.instead['GET /printers/tested'] = [FakeSlicer.refusal('engine_failed', message: 'Not now.')];
    await tap(tester, 'form-base');
    await tap(tester, 'printer-tested');
    await until(tester, () => key('form-problem').evaluate().isNotEmpty);
    expect(key('form-name'), findsNothing);
    await tap(tester, 'form-base');
    await tap(tester, 'printer-tested');
    await until(tester, () => key('form-name').evaluate().isNotEmpty);
    expect(tester.widget<TextField>(key('field-width_mm')).controller!.text, '200');
    await close(tester);
  });

  testWidgets('what the server has against a printer is said, and nothing is kept', (tester) async {
    await show(tester, mine: [ownPrinter()]);
    await openMine(tester);
    await tap(tester, 'change-my-a');
    await until(tester, () => key('form-confirm').evaluate().isNotEmpty);
    expect(confirmed(tester), isFalse, reason: 'looked at again every time');
    await type(tester, 'field-height_mm', '320');
    await tap(tester, 'form-confirm');
    server.instead['POST /printer'] = [FakeSlicer.refusal('over_temperature', message: 'Hotter than this server allows.')];
    await tap(tester, 'form-save');
    await until(tester, () => key('form-problem').evaluate().isNotEmpty);
    expect(find.text('Hotter than this server allows.'), findsOneWidget);
    expect(slicer.myPrinters.single.numbers['height_mm'], 300);
    await close(tester);
  });

  testWidgets('a printer goes out as a file and comes in again, and has to be confirmed there', (tester) async {
    await show(tester, mine: [ownPrinter()]);
    await openMine(tester);
    await tap(tester, 'more-my-a');
    await tester.tap(find.text('Save to a file'));
    await until(tester, () => files.isNotEmpty);
    expect(files.keys.single, 'Shed-printer.didsa-printer.json');
    picked = files.values.single;
    expect(picked, isNot(anyOf(contains('my-a'), contains('slicer.test'), contains('confirmed'))));
    await tap(tester, 'import-mine');
    await until(tester, () => key('form-confirm').evaluate().isNotEmpty);
    expect((confirmed(tester), enabled(tester, 'form-save')), (false, false));
    expect(slicer.myPrinters, hasLength(1));
    await tap(tester, 'form-confirm');
    await tap(tester, 'form-save');
    await until(tester, () => slicer.myPrinters.length == 2);
    expect(slicer.myPrinters.last.toOrder(), ownPrinter().toOrder());
    await close(tester);
  });

  testWidgets('a file that lies is refused in words, and nothing is asked of the server', (tester) async {
    await show(tester);
    await openMine(tester);
    final good = jsonDecode(ownPrinter().toFile()) as Map<String, dynamic>;
    for (final (text, says) in [
      (jsonEncode({...good, 'max_nozzle_c': 400}), '400'),
      (jsonEncode({...good, 'start_gcode': 'M104 S400'}), 'start_gcode'),
      (jsonEncode({...good, 'base': 'not-there'}), "this server doesn't have"),
      (ownFilament(base: 'pla-x').toFile(), "isn't for the printer you have chosen"),
      ('G28', 'not a printer or filament file'),
    ]) {
      picked = text;
      await tap(tester, 'import-mine');
      await until(tester, () => key('import-refused').evaluate().isNotEmpty);
      expect(find.descendant(of: key('import-refused'), matching: find.textContaining(says)), findsOneWidget);
      await tester.tap(find.text('OK'));
      await tester.pump(const Duration(seconds: 1));
    }
    expect([...slicer.myPrinters, ...slicer.myFilaments, ...server.own], isEmpty);
    await close(tester);
  });

  testWidgets('a filament is made from the one most like it, and what is left empty stays', (tester) async {
    await show(tester);
    await openMine(tester, card: 'choose-filament');
    await tap(tester, 'add-mine');
    await tap(tester, 'form-base');
    await tap(tester, 'filament-pla');
    await until(tester, () => find.textContaining('as the base has it, 210 °C').evaluate().isNotEmpty);
    await type(tester, 'form-name', 'Shed PLA');
    await type(tester, 'field-nozzle_c', '301');
    expect(enabled(tester, 'form-save'), isFalse);
    await type(tester, 'field-nozzle_c', '260');
    expect(find.textContaining('may get (250 °C)'), findsOneWidget);
    await type(tester, 'field-nozzle_c', '205');
    await tap(tester, 'form-save');
    await until(tester, () => slicer.myFilaments.isNotEmpty && key('add-mine').evaluate().isNotEmpty);
    expect(slicer.myFilaments.single.toOrder(), {'base': 'pla', 'nozzle_c': 205.0});
    await tap(tester, 'mine-${slicer.myFilaments.single.id}');
    await until(tester, () => slicer.filament!.name == 'Shed PLA');
    expect(slicer.number(SettingName.nozzle), 205);
    await close(tester);
  });

  testWidgets('the one in use is not deleted, another is after a question', (tester) async {
    await show(tester, mine: [ownPrinter(), ownPrinter(id: 'my-b', name: 'Loft')]);
    await tester.runAsync(() => slicer.choosePrinter('my-a'));
    await tester.pump(const Duration(milliseconds: 100));
    await openMine(tester);
    await tap(tester, 'more-my-a');
    await tester.tap(find.text('Delete'));
    await tester.pump(const Duration(seconds: 1));
    expect(find.textContaining('Choose another first'), findsOneWidget);
    await tap(tester, 'more-my-b');
    await tester.tap(find.text('Delete'));
    await tester.pump(const Duration(seconds: 1));
    await tap(tester, 'delete-mine');
    await until(tester, () => slicer.myPrinters.length == 1);
    expect(slicer.myPrinters.single.id, 'my-a');
    await close(tester);
  });

  test('every setting is there once, says what it does, and leans on one that is there', () {
    expect(kSettingTable.map((s) => s.name).toSet(), hasLength(kSettingTable.length));
    expect(kSettingTable.map((s) => s.name), containsAll(SettingName.all));
    for (final about in kSettingTable) {
      expect(about.help, endsWith('.'), reason: about.name);
      expect(about.label.length, lessThan(32), reason: about.name);
      if (about.follows != null) expect(aboutSetting(about.follows!), isNotNull, reason: about.name);
      // None holds a program, a path or free text.
      expect(about.name, isNot(matches(RegExp('code|path|file|script|note'))));
    }
  });
}
