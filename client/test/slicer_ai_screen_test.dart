// Asking an AI and taking in its answer, on the screen. The AI and the slicing server are made up: no real AI was asked.
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:didsa_cad_client/ai/ai_provider.dart';
import 'package:didsa_cad_client/layout/layout_mode.dart';
import 'package:didsa_cad_client/slicer/ai_ask_screen.dart';
import 'package:didsa_cad_client/slicer/ai_review_screen.dart';
import 'package:didsa_cad_client/slicer/my_profiles.dart';
import 'package:didsa_cad_client/slicer/slice_runner.dart';
import 'package:didsa_cad_client/slicer/slicer_api.dart';
import 'package:didsa_cad_client/slicer/slicer_controller.dart';
import 'package:didsa_cad_client/slicer/slicer_files.dart';
import 'package:didsa_cad_client/slicer/slicer_screen.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_slicer.dart';
import 'support/own_profiles.dart';

const _phone = Size(400, 860);
const _pc = Size(1280, 800);

class _FakeAi implements AiProvider {
  _FakeAi(this.answer);

  /// What it says, or throws.
  Object answer;
  Future<void>? hold;
  final List<AiChatMessage> got = [];

  @override
  AiProviderCapabilities get capabilities => const AiProviderCapabilities(supportsStructuredOutput: false, supportsVision: true);

  @override
  Future<AiTurnResult> sendScopingTurn(List<AiChatMessage> transcript, {String? systemPrompt}) async {
    got.addAll(transcript);
    await hold;
    return answer is String ? AiTurnResult(assistantText: answer as String) : throw answer;
  }

  @override
  Future<String> extractImageDescription(List<AiImageAttachment> images) => throw UnimplementedError();

  @override
  Future<String> askAboutImages(List<AiImageAttachment> images, String prompt) => throw UnimplementedError();
}

String _answer(String task, List<(String, Object)> changes, {String printer = testedName, String? filament = 'Creality Generic PLA'}) => jsonEncode({
      'didsa_slicer_answer': 1,
      'task': task,
      'for': {'printer': printer, if (filament != null) 'filament': filament},
      'changes': [for (final (name, to) in changes) {'name': name, 'to': to, 'why': 'Because of $name.'}],
    });

void main() {
  late Directory folder;
  late FakeSlicer server;
  late SlicerController slicer;
  late _FakeAi ai;
  Map<String, List<int>> files = {};
  String? picked;

  setUp(() {
    folder = Directory.systemTemp.createTempSync('slicer-ai-screen-');
    server = FakeSlicer()
      ..more = {...kMadeUpSettings}
      ..features.add(kOwnProfilesFeature);
    ai = _FakeAi('');
    files = {};
    picked = null;
  });

  tearDown(() => folder.deleteSync(recursive: true));

  Finder key(String name) => find.byKey(ValueKey(name));
  bool there(String name) => key(name).evaluate().isNotEmpty;

  Future<void> until(WidgetTester tester, bool Function() done) async {
    for (var i = 0; i < 300 && !done(); i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 1)));
      await tester.pump(const Duration(milliseconds: 20));
    }
    expect(done(), isTrue, reason: 'waited too long');
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> show(WidgetTester tester, {Size size = _phone, double text = 1, bool part = true, bool withAi = true, List<MyPrinter> mine = const []}) async {
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await useFakeServer(remembered: {'slicer_my_printers': [for (final p in mine) jsonEncode(p.toJson())]});
    slicer = controllerFor(server, folder);
    await tester.pumpWidget(MaterialApp(
      builder: (context, child) => LayoutModeHost(
        controller: LayoutModeController(preference: size == _pc ? LayoutPreference.desktop : LayoutPreference.phone),
        child: MediaQuery(data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(text)), child: child!),
      ),
      home: SlicerScreen(
        controller: slicer,
        httpClient: server.client,
        ai: AiDoors(
          provider: withAi ? ai : null,
          pickText: () async => picked,
          pasteText: () async => picked,
          giveFile: (file, name) async {
            files[name] = file.readAsBytesSync();
            return SaveOutcome.saved;
          },
        ),
      ),
    ));
    await until(tester, () => slicer.stage == SlicerStage.ready);
    if (!part) return;
    final stl = File('${folder.path}/secret-project.stl')..writeAsBytesSync(boxStl(20, 20, 10));
    await tester.runAsync(() => slicer.openFile(path: stl.path, name: 'secret-project.stl', extension: 'stl', askUnit: (_) async => null));
    await tester.pump(const Duration(milliseconds: 400));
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

  Future<void> refused(WidgetTester tester, String says) async {
    await until(tester, () => there('ai-refused'));
    expect(find.descendant(of: key('ai-refused'), matching: find.textContaining(says)), findsOneWidget);
    await tester.tap(find.text('OK'));
    await until(tester, () => !there('ai-refused'));
  }

  for (final (label, size, text) in [('phone', _phone, 1.0), ('PC', _pc, 1.0), ('phone with large text', _phone, 2.0)]) {
    testWidgets('$label: an answer is asked for, seen, tried in a slice, and used', (tester) async {
      server.sliced = (order) => (seconds: (order['settings'] as Map)['infill_percent'] == 30 ? 7200 : 3600, supportsNeeded: false);
      await show(tester, size: size, text: text);
      ai.answer = 'Of course!\n```json\n${_answer('tune', [('infill_percent', 30), ('nozzle_c', 215), ('infill_pattern', 'gyroid'), ('fan_percent', 80), ('fan_low_percent', 70)])}\n```';
      await tap(tester, 'ask-ai');
      await type(tester, 'ai-wish', 'Strong');
      await tap(tester, 'ai-send');
      await until(tester, () => there('ai-preview'));
      expect(ai.got, isEmpty, reason: 'nothing goes before the user agrees');
      expect(find.textContaining('"what_matters": "Strong"', findRichText: true), findsWidgets);
      final orders = server.orders.length;
      await tap(tester, 'ai-yes');
      await until(tester, () => there('ai-try'));
      final sent = ai.got.single;
      expect(sent.images, hasLength(2));
      for (final never in ['secret-project', 'slicer.test', folder.path, 'my-']) {
        expect(sent.text, isNot(contains(never)));
      }
      expect(find.textContaining('15% → 30%', findRichText: true), findsOneWidget);
      expect(find.textContaining('Grid → Gyroid', findRichText: true), findsOneWidget);
      expect(find.text('The AI says: Because of nozzle_c.'), findsOneWidget);
      expect((slicer.setting('infill_percent'), server.orders.length, there('ai-use')), (15, orders, false));
      await tap(tester, 'ai-try');
      await until(tester, () => there('ai-use'));
      expect(slicer.setting('infill_percent'), 15, reason: 'only tried');
      final order = server.orders.last;
      expect(order['settings'], containsPair('fan_low_percent', 70));
      expect(find.textContaining('Sliced with them: 2 h'), findsOneWidget);
      final asked = server.orders.length;
      await tap(tester, 'ai-use');
      await until(tester, () => there('ask-ai'));
      expect([for (final name in ['infill_percent', 'nozzle_c', 'infill_pattern', 'fan_percent', 'fan_low_percent']) slicer.setting(name)], [30, 215, 'gyroid', 80, 70]);
      expect((slicer.result?.seconds, slicer.canSave, server.orders.length), (7200, true, asked), reason: 'what was tried is the result');
      await close(tester);
    });
  }

  testWidgets('it can be left at any point, and then nothing has changed', (tester) async {
    await show(tester);
    ai.answer = _answer('tune', [('infill_percent', 30)]);
    await tap(tester, 'ask-ai');
    await tap(tester, 'ai-send');
    await until(tester, () => there('ai-preview'));
    await tap(tester, 'ai-no');
    expect(ai.got, isEmpty);
    picked = ai.answer as String;
    await tap(tester, 'ai-import');
    await until(tester, () => there('ai-try'));
    await tap(tester, 'ai-try');
    await until(tester, () => there('ai-use'));
    final job = 'job-${server.orders.length}';
    await tester.pageBack();
    await tester.pump(const Duration(seconds: 1));
    await until(tester, () => server.deleted.contains(job));
    expect((slicer.setting('infill_percent'), slicer.isChanged('infill_percent')), (15, false));
    await close(tester);
  });

  testWidgets('a bad answer is refused with the reason, and nothing is sliced or changed', (tester) async {
    await show(tester);
    await tap(tester, 'ask-ai');
    final orders = server.orders.length;
    for (final (text, says) in [
      ('I would use 25% infill.', 'no answer for the slicer'),
      (_answer('tune', [('nozzle_c', 400)]), 'Nothing may be that hot'),
      (_answer('tune', [('nozzle_c', 251)]), 'nozzle can go up to 250 °C'),
      (_answer('tune', [('bed_c', 119)]), 'plate can go up to 90'),
      (_answer('tune', [('infill_percent', 101)]), 'Choose from 0 to 100'),
      (_answer('tune', [('infill_pattern', 'something_new')]), 'Choose one of grid, gyroid'),
      (_answer('tune', [('infill_pattern', 'G28')]), 'Choose one of'),
      (_answer('tune', [('walls', 2.5)]), 'whole number'),
      (_answer('tune', [('walls', 'three')]), 'takes a number'),
      (_answer('tune', [('supports', 'M104 S400')]), 'Choose one of off, on'),
      (_answer('tune', [('start_code', 'G28')]), 'no such setting'),
      (_answer('tune', [('post_process', 'rm -rf /')]), 'no such setting'),
      (_answer('tune', [('fan_percent', 40), ('fan_low_percent', 60)]), 'at most'),
      (_answer('tune', [('infill_percent', 15)]), 'change nothing'),
      (_answer('tune', []), 'change nothing'),
      (_answer('tune', [('infill_percent', 30)], printer: 'Acme Disc 0.4 nozzle'), 'another printer'),
      (_answer('tune', [('infill_percent', 30)], filament: 'Acme ABS'), 'another filament'),
      (_answer('printer', [('width_mm', 300)], filament: null), 'under My printers'),
    ]) {
      picked = text;
      await tap(tester, 'ai-paste');
      await refused(tester, says);
    }
    picked = '  ';
    await tap(tester, 'ai-paste');
    await refused(tester, 'Nothing has been copied');
    expect((server.orders.length, slicer.allSettings.any((s) => slicer.isChanged(s.name))), (orders, false));
    await close(tester);
  });

  testWidgets('what the server refuses is said, and cannot be used', (tester) async {
    await show(tester);
    server.fails = (order) => (order['settings'] as Map)['speed_mm_s'] == 450 ? 'unsafe_gcode' : null;
    picked = _answer('tune', [('speed_mm_s', 450)]);
    await tap(tester, 'ask-ai');
    await tap(tester, 'ai-import');
    await until(tester, () => there('ai-try'));
    expect(find.byWidgetPredicate((w) => '${w.key}'.contains('ai-warning-')), findsWidgets, reason: 'far above the usual speed');
    await tap(tester, 'ai-try');
    await until(tester, () => there('ai-try-problem'));
    expect((there('ai-use'), slicer.setting('speed_mm_s')), (false, 60));
    await close(tester);
  });

  testWidgets('one that stays as it is while its leader moves is kept, and others that move along are shown', (tester) async {
    server.supportsNeeded = true;
    await show(tester);
    await tester.runAsync(() => slicer.slice());
    slicer.setSetting('supports', 'on');
    server.supportsNeeded = false;
    await tester.runAsync(() => slicer.slice());
    slicer.setSetting('nozzle_c', 230);
    await tester.pump(const Duration(seconds: 1));
    await tap(tester, 'ask-ai');
    ai.answer = _answer('tune', [('speed_mm_s', 90), ('outer_wall_speed_mm_s', 30), ('infill_percent', 15), ('fan_percent', 80)]);
    await tap(tester, 'ai-send');
    await until(tester, () => there('ai-preview'));
    await tap(tester, 'ai-yes');
    await until(tester, () => there('ai-try'));
    expect(ai.got.single.text, contains('"needs_supports": true'), reason: 'a slice with supports does not say that none are needed');
    expect((there('change-outer_wall_speed_mm_s'), there('change-infill_percent'), there('ai-along')), (true, false, false));
    await tap(tester, 'ai-try');
    await until(tester, () => there('ai-use'));
    expect(server.orders.last['settings'], allOf(containsPair('outer_wall_speed_mm_s', 30), containsPair('nozzle_c', 230)));
    await tap(tester, 'ai-keep-filament');
    await until(tester, () => enabled(tester, 'form-save'));
    await tap(tester, 'form-save');
    await until(tester, () => slicer.myFilaments.isNotEmpty && there('ai-use'));
    expect(slicer.myFilaments.single.toOrder(), {'base': 'pla', 'nozzle_c': 230.0, 'fan_percent': 80.0});
    await tester.pageBack();
    await until(tester, () => there('ai-paste'));
    picked = _answer('tune', [('speed_mm_s', 90), ('layer_height_mm', 0.1)]);
    await tap(tester, 'ai-paste');
    await until(tester, () => there('ai-along'));
    final along = tester.widget<Text>(key('ai-along')).data!;
    expect(along, allOf(contains('Outside wall speed: 30 mm/s → 45 mm/s'), contains('Top layers: 4 → 8')));
    await close(tester);
  });

  testWidgets('an AI that fails, stops half way, or answers too late', (tester) async {
    await show(tester);
    await tap(tester, 'ask-ai');
    Future<void> send() async {
      await tap(tester, 'ai-send');
      await until(tester, () => there('ai-preview'));
      await tap(tester, 'ai-yes');
    }

    ai.answer = AiProviderException('Request failed (529): ${'busy ' * 500}', statusCode: 529);
    await send();
    await until(tester, () => there('ai-problem'));
    expect(find.textContaining('No answer came. Request failed (529)'), findsOneWidget);
    final whole = _answer('tune', [('infill_percent', 30), ('nozzle_c', 215)]);
    ai.answer = whole.substring(0, whole.length - 30);
    await send();
    await refused(tester, 'not complete');
    ai
      ..answer = whole
      ..hold = Future<void>.delayed(const Duration(seconds: 5));
    await send();
    await tap(tester, 'ai-stop');
    await tester.pump(const Duration(seconds: 6));
    expect((there('ai-try'), there('ai-busy'), enabled(tester, 'ai-send')), (false, false, true));
    await close(tester);
  });

  testWidgets('a key, an address or a path is not sent, and neither is anything that knows them', (tester) async {
    await show(tester);
    await tap(tester, 'ask-ai');
    for (final typed in ['Print it on https://slicer.test please', 'as in /home/me/part.stl', 'my printer is 192.168.1.4']) {
      await type(tester, 'ai-wish', typed);
      for (final way in ['ai-send', 'ai-share']) {
        await tap(tester, way);
        await until(tester, () => there('ai-problem'));
        expect(there('ai-preview'), isFalse);
        expect(find.textContaining('Take it out before'), findsOneWidget);
      }
    }
    await type(tester, 'ai-wish', 'Strong');
    await tap(tester, 'ai-with-model');
    await tap(tester, 'ai-share');
    await until(tester, () => there('ai-preview'));
    expect(files, isEmpty);
    await tap(tester, 'ai-yes');
    await until(tester, () => files.isNotEmpty);
    final zip = ZipDecoder().decodeBytes(files['didsa-slicer-for-ai.zip']!);
    expect([for (final f in zip.files) f.name], ['README_FOR_AI.md', 'request.json', 'base_profile.json', 'settings_reference.json', 'part-1.stl', 'picture-1.png', 'picture-2.png']);
    for (final file in zip.files) {
      final text = latin1.decode(file.content as List<int>);
      for (final never in ['secret-project', 'slicer.test', folder.path, 'X-API-Key']) {
        expect(text, isNot(contains(never)), reason: file.name);
      }
    }
    expect(ai.got, isEmpty);
    await close(tester);
  });

  testWidgets('the 3D model goes only when the user says so, each time; the pictures can stay behind too', (tester) async {
    await show(tester);
    await tap(tester, 'ask-ai');
    bool on(String name) => tester.widget<SwitchListTile>(key(name)).value;
    Future<List<String>> shared(String says) async {
      files = {};
      await tap(tester, 'ai-share');
      await until(tester, () => there('ai-preview'));
      expect(find.textContaining(says), findsOneWidget);
      await tap(tester, 'ai-yes');
      // It stays for a while, and must not lie over the next screen's buttons.
      await until(tester, () => files.isNotEmpty && find.textContaining('Saved as').evaluate().isNotEmpty);
      return [for (final f in ZipDecoder().decodeBytes(files['didsa-slicer-for-ai.zip']!).files) f.name];
    }

    const texts = ['README_FOR_AI.md', 'request.json', 'base_profile.json', 'settings_reference.json'];
    expect((on('ai-with-model'), on('ai-with-pictures')), (false, true));
    expect(await shared('The 3D model is not in the zip'), [...texts, 'picture-1.png', 'picture-2.png']);
    await tap(tester, 'ai-with-model');
    expect(await shared('part-1.stl, the part itself'), [...texts, 'part-1.stl', 'picture-1.png', 'picture-2.png']);
    await tap(tester, 'ai-with-model');
    await tap(tester, 'ai-with-pictures');
    expect(await shared('The 3D model is not in the zip'), texts);

    ai.answer = _answer('tune', [('infill_percent', 30)]);
    await tap(tester, 'ai-send');
    await until(tester, () => there('ai-preview'));
    await tap(tester, 'ai-yes');
    await until(tester, () => there('ai-try'));
    expect(ai.got.single.images, isEmpty);
    await close(tester);
  });

  testWidgets('the 3D model is off again the next time', (tester) async {
    await show(tester);
    await tap(tester, 'ask-ai');
    await tap(tester, 'ai-with-model');
    await tester.pageBack();
    await until(tester, () => !there('ai-with-model'));
    await tap(tester, 'ask-ai');
    expect(tester.widget<SwitchListTile>(key('ai-with-model')).value, isFalse);
    await close(tester);
  });

  testWidgets('with no part there is nothing to tune, and with no AI the zip is left', (tester) async {
    await show(tester, part: false, withAi: false);
    await tap(tester, 'ask-ai');
    await until(tester, () => there('ai-set-up'));
    expect((there('ai-send'), enabled(tester, 'ai-share'), enabled(tester, 'ai-import'), there('ai-missing')), (false, false, false, true));
    await close(tester);
  });

  testWidgets('a filament goes into the form, and is kept only from there', (tester) async {
    await show(tester, part: false);
    await tap(tester, 'choose-filament');
    await tap(tester, 'picker-own');
    await until(tester, () => there('ai-mine'));
    await tap(tester, 'ai-mine');
    expect(enabled(tester, 'ai-import'), isFalse, reason: 'it has no name yet');
    await type(tester, 'ai-wanted', 'Shed PLA');
    picked = _answer('filament', [('nozzle_c', 251)]);
    await tap(tester, 'ai-import');
    await refused(tester, 'only get to 250');
    picked = _answer('filament', [('nozzle_c', 205), ('nozzle_low_c', 230), ('nozzle_high_c', 200)]);
    await tap(tester, 'ai-import');
    await refused(tester, 'lowest nozzle temperature is above');
    ai.answer = _answer('filament', [('nozzle_c', 205), ('bed_c', 50)]);
    await tap(tester, 'ai-send');
    await until(tester, () => there('ai-preview'));
    await tap(tester, 'ai-yes');
    await until(tester, () => there('ai-to-form'));
    expect(ai.got.single.text, contains('"wanted": "Shed PLA"'));
    expect(find.textContaining('210 °C → 205 °C', findRichText: true), findsOneWidget);
    await tap(tester, 'ai-to-form');
    expect(slicer.myFilaments, isEmpty);
    await until(tester, () => enabled(tester, 'form-save'));
    await tap(tester, 'form-save');
    await until(tester, () => slicer.myFilaments.isNotEmpty && there('ai-mine'));
    expect(slicer.myFilaments.single.name, 'Shed PLA');
    expect(slicer.myFilaments.single.toOrder(), {'base': 'pla', 'nozzle_c': 205.0, 'bed_c': 50.0});
    await close(tester);
  });

  testWidgets('a printer has to be confirmed by the user, whatever the AI says', (tester) async {
    await show(tester, part: false);
    await tap(tester, 'choose-printer');
    await tap(tester, 'picker-own');
    await until(tester, () => there('ai-mine'));
    await tap(tester, 'ai-mine');
    await type(tester, 'ai-wanted', 'Shed printer');
    for (final (changes, says) in [
      ([('max_nozzle_c', 400)], 'Choose from 150 to 300'),
      ([('confirmed', 'true')], 'no such number'),
      ([('start_code', 'M104 S400')], 'no such number'),
      ([('base', 'round')], 'no such number'),
      ([('shape', 'triangle')], 'Choose one of rectangle, round'),
      ([('shape', 'round'), ('width_mm', 200), ('depth_mm', 300)], 'one size across'),
    ]) {
      picked = _answer('printer', changes, filament: null);
      await tap(tester, 'ai-import');
      await refused(tester, says);
    }
    picked = _answer('printer', [('width_mm', 300), ('depth_mm', 300), ('max_nozzle_c', 280)], filament: null);
    await tap(tester, 'ai-import');
    await until(tester, () => there('ai-to-form'));
    await tap(tester, 'ai-to-form');
    await until(tester, () => there('form-confirm'));
    expect((tester.widget<CheckboxListTile>(key('form-confirm')).value, enabled(tester, 'form-save')), (false, false));
    expect(find.textContaining('harmful fumes'), findsOneWidget);
    expect([...slicer.myPrinters, ...server.own], isEmpty);
    await tap(tester, 'form-confirm');
    await tap(tester, 'form-save');
    await until(tester, () => slicer.myPrinters.isNotEmpty && there('ai-mine'));
    final made = slicer.myPrinters.single;
    expect((made.name, made.base, made.confirmed, made.numbers['width_mm'], made.numbers['height_mm'], made.numbers['max_nozzle_c']), ('Shed printer', 'tested', true, 300, 180, 280));
    await close(tester);
  });

  testWidgets("for a printer of the user's own the server gets all of it, the AI its name, and neither its id", (tester) async {
    await show(tester, mine: [ownPrinter()]);
    await tester.runAsync(() => slicer.choosePrinter('my-a'));
    await tester.pump(const Duration(milliseconds: 100));
    await tap(tester, 'ask-ai');
    ai.answer = _answer('tune', [('infill_percent', 30), ('nozzle_c', 215)], printer: 'Shed printer');
    await tap(tester, 'ai-send');
    await until(tester, () => there('ai-preview'));
    await tap(tester, 'ai-yes');
    await until(tester, () => there('ai-try'));
    expect(ai.got.single.text, allOf(contains('Shed printer'), isNot(contains('my-a'))));
    await tap(tester, 'ai-try');
    await until(tester, () => there('ai-use'));
    expect(server.orders.last['printer'], ownPrinter().toOrder());
    await tap(tester, 'ai-keep-filament');
    await until(tester, () => enabled(tester, 'form-save'));
    await tap(tester, 'form-save');
    await until(tester, () => slicer.myFilaments.isNotEmpty && there('ai-use'));
    expect(slicer.myFilaments.single.toOrder(), {'base': 'pla', 'nozzle_c': 215.0});
    await tap(tester, 'ai-use');
    await until(tester, () => there('ask-ai'));
    expect(slicer.setting('infill_percent'), 30);
    await close(tester);
  });

  test('a filament kept after a slice prints as the slice did', () {
    const usual = {'nozzle_c': 210.0, 'bed_c': 60.0}, hottest = {'nozzle_c': 250.0, 'bed_c': 90.0};
    Map<String, double> tuned(Map<String, double> own, Map<String, double> settings) => tunedNumbers(own, settings, usual: usual, hottest: hottest);
    const own = {'nozzle_c': 210.0, 'first_layer_nozzle_c': 220.0, 'first_layer_bed_c': 65.0, 'fan_low_percent': 60.0};
    expect(tuned(own, {'nozzle_c': 230}), {...own, 'nozzle_c': 230, 'first_layer_nozzle_c': 240});
    expect(tuned(own, {'nozzle_c': 245})['first_layer_nozzle_c'], 250);
    expect(tuned(own, {'bed_c': 70})['first_layer_bed_c'], 75);
    expect(tuned(own, {'bed_c': 0})['first_layer_bed_c'], 0);
    expect(tuned({...own, 'first_layer_bed_c': 0}, {'bed_c': 70})['first_layer_bed_c'], 0, reason: 'cold if it was');
    expect(tuned(own, {'fan_percent': 40})['fan_low_percent'], 40);
    expect(tuned(const {'fan_percent': 50}, {'fan_low_percent': 70})['fan_percent'], 70);
    expect(tuned(const {}, {'nozzle_c': 230}), {'nozzle_c': 230});
  });

  test('what was tried is used only while everything else is as it was, also when the time slider has moved', () async {
    await useFakeServer();
    slicer = controllerFor(server, folder);
    await slicer.start();
    final stl = File('${folder.path}/box.stl')..writeAsBytesSync(boxStl(20, 20, 10));
    await slicer.openFile(path: stl.path, name: 'box.stl', extension: 'stl', askUnit: (_) async => null);
    slicer.select(slicer.parts.single);
    for (final stop in [...slicer.timeStops]) {
      slicer.chooseStop(stop.stop);
      final before = {...slicer.settings};
      final trial = await slicer.trySettings(SliceRun(), const {'infill_percent': 33, 'infill_pattern': 'gyroid'});
      expect(slicer.settings, before);
      expect(server.orders.last['settings'], {...before, 'infill_percent': 33, 'infill_pattern': 'gyroid'}, reason: 'nothing else moves');
      slicer.moveTo(x: 60 + stop.stop.rung.toDouble());
      expect(slicer.useTrial(trial), isFalse);
      expect(slicer.settings, before);
      final again = await slicer.trySettings(SliceRun(), trial.values);
      expect(slicer.useTrial(again), isTrue);
      expect(slicer.settings, {...before, 'infill_percent': 33, 'infill_pattern': 'gyroid'});
      expect(slicer.canSave, isTrue);
      for (final name in [...slicer.settings.keys]) {
        slicer
          ..resetSetting(name)
          ..unlock(name);
      }
      slicer.resetSetting('infill_pattern');
    }
    slicer.dispose();
  });
}
