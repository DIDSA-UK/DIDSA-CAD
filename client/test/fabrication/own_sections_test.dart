import 'dart:convert';
import 'dart:io';

import 'package:didsa_cad_client/ai/ai_provider.dart';
import 'package:didsa_cad_client/ai/anthropic_provider.dart';
import 'package:didsa_cad_client/ai/openai_compatible_provider.dart';
import 'package:didsa_cad_client/api/document_api_client.dart' show MaterialAssignmentDto;
import 'package:didsa_cad_client/api/fabrication_api.dart';
import 'package:didsa_cad_client/fabrication/describe_section.dart';
import 'package:didsa_cad_client/fabrication/fabrication_state.dart';
import 'package:didsa_cad_client/fabrication/keep_section.dart';
import 'package:didsa_cad_client/fabrication/own_section_files.dart';
import 'package:didsa_cad_client/fabrication/own_sections.dart';
import 'package:didsa_cad_client/fabrication/section_preferences.dart';
import 'package:didsa_cad_client/fabrication/section_sheet.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../sketch3d/fake_sketch_http.dart' show json;
import 'fake_fabrications.dart';

Finder _key(String key) => find.byKey(ValueKey(key));

const _steel = MaterialAssignmentDto(materialId: 'seed-s235jr-steel', name: 'S235JR Steel', densityGCm3: 7.85);

final Map<String, dynamic> _outline = {'loops': ownSection['from_plan']['loops'], 'origin': ownSection['from_plan']['origin']};
final String _answer = File('test/fabrication/fixtures/section_answer.md').readAsStringSync();

class _Ai implements AiProvider {
  _Ai(this.replies, {this.vision = true, this.pdf = true});

  final List<String> replies;
  final bool vision, pdf;
  final List<List<AiChatMessage>> asked = [];
  String? system;

  @override
  AiProviderCapabilities get capabilities =>
      AiProviderCapabilities(supportsStructuredOutput: true, supportsVision: vision, supportsPdf: pdf);

  @override
  Future<AiTurnResult> sendScopingTurn(List<AiChatMessage> transcript, {String? systemPrompt}) async {
    asked.add([...transcript]);
    system = systemPrompt;
    if (replies.isEmpty) throw AiProviderException('The provider is down.');
    return AiTurnResult(assistantText: replies.removeAt(0));
  }

  @override
  Future<String> extractImageDescription(List<AiImageAttachment> images) => throw UnimplementedError();

  @override
  Future<String> askAboutImages(List<AiImageAttachment> images, String prompt) => throw UnimplementedError();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late FakeFabrications server;
  SectionChoice? chosen;

  final pickText = pickSectionsText, save = saveSectionsFile, pickEvidence = pickSectionEvidence;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await OwnSectionStore.load();
    server = FakeFabrications();
    chosen = null;
  });

  tearDown(() {
    pickSectionsText = pickText;
    saveSectionsFile = save;
    pickSectionEvidence = pickEvidence;
    sectionAiProviderForTest = null;
  });

  FabricationApi api() => FabricationApi(httpClient: MockClient((r) async => (await server.handle(r)) ?? http.Response('', 404)));

  Future<OwnSection> keep(String name, {bool ai = false}) =>
      OwnSectionStore.add(name: name, material: _steel, outline: _outline, aiUnchecked: ai);

  group('the library', () {
    test('kept, renamed and deleted; two sections never have one name', () async {
      final one = await keep('Strip');
      final two = await keep('Strip', ai: true);
      expect([one.name, two.name], ['Strip', 'Strip 2']);
      expect(one.id, isNot(two.id));
      await OwnSectionStore.update(two.copyWith(name: 'Other', aiUnchecked: false));
      await OwnSectionStore.delete(one.id);
      final read = await OwnSectionStore.load();
      expect([for (final s in read) (s.name, s.aiUnchecked, s.material!.name)], [('Other', false, 'S235JR Steel')]);
      expect(read.single.outline, _outline);
      final section = read.single.section;
      expect([section.family, section.source, section.shape, section.key], ['My sections', 'own', 'own', two.id]);
      expect(section.outline, _outline);
      expect(section.json['standard'], isNull);
      expect(section.dims, isEmpty);
    });

    test('a file goes out and comes back; what is there already is not added again', () async {
      final one = await keep('Strip', ai: true);
      final text = OwnSectionStore.fileText(OwnSectionStore.all);
      final read = OwnSectionStore.readFile(text);
      expect(await OwnSectionStore.take(read.single), isFalse);
      await OwnSectionStore.delete(one.id);
      expect(await OwnSectionStore.take(read.single), isTrue);
      expect([OwnSectionStore.all.single.id, OwnSectionStore.all.single.aiUnchecked], [one.id, true]);
      // Another section under the same id is kept beside it.
      final other = OwnSection(id: one.id, name: 'Strip', material: null, outline: const {'loops': [], 'origin': [0, 0]});
      expect(await OwnSectionStore.take(other), isTrue);
      expect([for (final s in OwnSectionStore.all) s.name], ['Strip', 'Strip 2']);
      expect({for (final s in OwnSectionStore.all) s.id}, hasLength(2));
    });

    test('a file that is not one says so', () {
      String reason(String text) {
        try {
          OwnSectionStore.readFile(text);
        } on FormatException catch (e) {
          return e.message;
        }
        return '';
      }

      expect(reason('hello'), 'This is not a file of sections.');
      expect(reason('{"steps": []}'), 'This is not a file of sections.');
      expect(reason('{"format":"didsa-sections","version":2,"sections":[]}'), 'This file is from a newer version of the app.');
      expect(reason('{"format":"didsa-sections","version":1,"sections":[{"id":"a"}]}'), 'A section in this file is damaged.');
    });

    test('a library that can not be read is put aside, not written over', () async {
      SharedPreferences.setMockInitialValues({OwnSectionStore.prefKey: 'not json'});
      expect(await OwnSectionStore.load(), isEmpty);
      await keep('New');
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(OwnSectionStore.unreadKey), 'not json');
    });
  });

  test('the sizes of a drawn section in words', () {
    final outline = SectionOutline.fromJson(ownSection['from_plan'] as Map<String, dynamic>);
    expect(outlineSizes(outline), [
      'Overall 30 wide, 20 high',
      'Straight sides: 30, 25, 20, 15',
      'Curves: R 5',
      'Round holes: Ø 6',
    ]);
  });

  Future<void> show(WidgetTester tester, Widget Function(BuildContext) button, {Size size = const Size(390, 844)}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: button))));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  Future<void> openSheet(WidgetTester tester, {bool own = true, SectionChoice? current, Size size = const Size(390, 844)}) {
    final used = api();
    return show(
        tester,
        (context) => TextButton(
              onPressed: () async => chosen = await showSectionSheet(context, api: used, own: own, current: current),
              child: const Text('open'),
            ),
        size: size);
  }

  Future<void> tap(WidgetTester tester, String key) async {
    // A row that a scroll has just taken past the edge of the list is still built.
    await tester.ensureVisible(find.byKey(ValueKey(key), skipOffstage: false));
    await tester.pumpAndSettle();
    await tester.tap(_key(key));
    await tester.pumpAndSettle();
  }

  Future<void> menu(WidgetTester tester, OwnSection section, String entry) async {
    await tap(tester, 'own-menu-${section.id}');
    await tester.tap(find.text(entry));
    await tester.pumpAndSettle();
  }

  String text(WidgetTester tester, String key) => tester.widget<Text>(_key(key)).data!;

  group('the section sheet', () {
    for (final size in const [Size(390, 844), Size(1280, 800)]) {
      testWidgets('an own section is chosen, drawn from its outline and used, at $size', (tester) async {
        final strip = await keep('Strip');
        await openSheet(tester, size: size);
        await tap(tester, 'section-own-${strip.id}');
        expect(tester.takeException(), isNull);
        expect(text(tester, 'section-chosen'), 'Strip');
        expect(_key('section-drawing'), findsOneWidget);
        expect(text(tester, 'section-facts'), contains('kg/m'));
        expect(_key('section-unchecked'), findsNothing);
        expect(server.drawn.last.$2, {'shape': 'own', 'dims': <String, dynamic>{}, 'outline': _outline});
        await tap(tester, 'section-use');
        expect(chosen, strip.choice);
        expect(chosen!.section.outline, _outline);
      });
    }

    testWidgets('search finds it by name, and by "My sections"', (tester) async {
      final strip = await keep('Cover strip');
      await openSheet(tester);
      for (final words in ['cover', 'my sections']) {
        await tester.enterText(_key('section-search'), words);
        await tester.pumpAndSettle();
        expect(_key('section-own-${strip.id}'), findsOneWidget, reason: words);
      }
    });

    testWidgets('a new name follows into the chips; deleted, it is gone from them', (tester) async {
      final strip = await keep('Strip');
      await openSheet(tester);
      await tap(tester, 'section-own-${strip.id}');
      await tap(tester, 'section-favourite');
      await tap(tester, 'section-use');
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await menu(tester, strip, 'Name and material');
      await tester.enterText(_key('keep-name'), 'Lid strip');
      await tester.pump();
      await tap(tester, 'keep-yes');
      expect(OwnSectionStore.all.single.name, 'Lid strip');
      expect(text(tester, 'section-chosen'), 'Lid strip');
      await tester.drag(_key('section-families'), const Offset(0, 1000));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(ChoiceChip, 'Lid strip'), findsNWidgets(2));
      expect(find.widgetWithText(ChoiceChip, 'Strip'), findsNothing);

      await menu(tester, strip, 'Delete');
      await tap(tester, 'own-delete-yes');
      expect(OwnSectionStore.all, isEmpty);
      expect(find.byType(ChoiceChip), findsNothing);
      expect(text(tester, 'section-chosen'), 'SHS 50x50x3');
      final prefs = await SectionPreferences.load();
      expect([...prefs.recent, ...prefs.favourites], isEmpty);
    });

    testWidgets('one a part already has stays chosen when it is deleted', (tester) async {
      final strip = await keep('Strip');
      await openSheet(tester, current: strip.choice);
      await menu(tester, strip, 'Delete');
      await tap(tester, 'own-delete-yes');
      expect(text(tester, 'section-chosen'), 'Strip');
      await tap(tester, 'section-use');
      expect(chosen, strip.choice);
    });

    testWidgets('a material picked in the sheet stays; a new one in the library follows into the chips', (tester) async {
      final strip = await keep('Strip', ai: true);
      await openSheet(tester);
      await tap(tester, 'section-own-${strip.id}');
      await tap(tester, 'section-use');
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      Future<void> pick(String opener, String material) async {
        await tap(tester, opener);
        await tap(tester, 'section-material-$material');
      }

      String chosenMaterial() =>
          tester.widget<Text>(find.descendant(of: _key('section-material'), matching: find.byType(Text))).data!;

      await pick('section-material', 'seed-s355j2h-steel');
      final picked = chosenMaterial();
      await menu(tester, strip, 'I have checked its sizes');
      expect(chosenMaterial(), picked);

      await menu(tester, strip, 'Name and material');
      await pick('keep-material', 'seed-stainless-steel-304');
      await tap(tester, 'keep-yes');
      expect(chosenMaterial(), OwnSectionStore.all.single.material!.name);
      expect((await SectionPreferences.load()).last!.material!.materialId, 'seed-stainless-steel-304');
    });

    testWidgets('drawn by AI until the user says they have checked it', (tester) async {
      final strip = await keep('Strip', ai: true);
      await openSheet(tester);
      expect(find.textContaining('Drawn by AI, not checked'), findsOneWidget);
      await tap(tester, 'section-own-${strip.id}');
      expect(_key('section-unchecked'), findsOneWidget);
      await menu(tester, strip, 'I have checked its sizes');
      expect(find.textContaining('Drawn by AI'), findsNothing);
      expect(OwnSectionStore.all.single.aiUnchecked, isFalse);
    });

    testWidgets('export writes a file; import reads one, the server checking each', (tester) async {
      final strip = await keep('Strip');
      final saved = <String, String>{};
      saveSectionsFile = (name, bytes) async {
        saved[name] = utf8.decode(bytes);
        return true;
      };
      await openSheet(tester);
      await menu(tester, strip, 'Export');
      await tap(tester, 'own-export-all');
      expect(saved.keys, ['Strip.sections.json', 'my-sections.sections.json']);
      final file = saved.values.first;

      await menu(tester, strip, 'Delete');
      await tap(tester, 'own-delete-yes');
      pickSectionsText = () async => file;
      await tap(tester, 'own-import');
      expect(text(tester, 'own-message'), 'Added: 1');
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      expect(_key('section-own-${strip.id}'), findsOneWidget);
      expect(server.drawn.last.$2['outline'], _outline);

      await tap(tester, 'own-import');
      expect(text(tester, 'own-message'), 'Added: 0\nAlready there: 1');
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();

      pickSectionsText = () async => 'nonsense';
      await tap(tester, 'own-import');
      expect(text(tester, 'own-message'), 'This is not a file of sections.');
    });

    testWidgets('a server without sections of the user\'s own: nothing to add them with', (tester) async {
      await openSheet(tester, own: false);
      expect(find.text('My sections'), findsNothing);
      expect(_key('own-describe'), findsNothing);
    });
  });

  group('describe or show a section', () {
    OwnSection? kept;
    setUp(() => kept = null);

    Future<void> openDialog(WidgetTester tester, _Ai? ai) {
      sectionAiProviderForTest = ai;
      final used = api();
      return show(
          tester,
          (context) => TextButton(
                onPressed: () async => kept = await showDescribeSection(context, api: used),
                child: const Text('open'),
              ));
    }

    Future<void> ask(WidgetTester tester, String words) async {
      await tester.enterText(_key('describe-words'), words);
      await tester.pump();
      await tap(tester, 'describe-ask');
    }

    testWidgets('words and a picture: the plan is drawn, shown with its sizes and kept only on yes', (tester) async {
      final ai = _Ai([_answer]);
      pickSectionEvidence = () async =>
          [(name: 'sketch.jpg', file: AiImageAttachment(bytes: Uint8List.fromList([1, 2]), mimeType: 'image/jpeg'))];
      await openDialog(tester, ai);
      await tap(tester, 'describe-attach');
      await ask(tester, 'A 30 x 20 cover strip');
      expect(ai.system, sectionDrawingPrompt);
      expect(ai.asked.single.single.text, 'A 30 x 20 cover strip');
      expect(ai.asked.single.single.images.single.mimeType, 'image/jpeg');
      // What went to the server is the plan of the answer.
      final (path, plan) = server.drawn.single;
      expect(path, 'from-plan');
      expect(plan['version'], 1);
      expect([for (final s in plan['steps'] as List) (s as Map)['kind']].where((k) => k == 'sketch'), hasLength(1));

      expect(find.text('Keep this section?'), findsOneWidget);
      expect(text(tester, 'keep-sizes'), contains('Overall 30 wide, 20 high'));
      expect(text(tester, 'keep-sizes'), contains('Round holes: Ø 6'));
      expect(text(tester, 'keep-notes'), startsWith('I drew a 30 x 20 mm strip'));
      expect(text(tester, 'keep-notes'), isNot(contains('sketch_point')));
      expect(tester.widget<TextField>(_key('keep-name')).controller!.text, 'Cover strip 30x20');
      expect(OwnSectionStore.all, isEmpty, reason: 'not before the user says yes');
      await tap(tester, 'keep-yes');
      expect(find.byType(AlertDialog), findsNothing);
      expect(kept!.name, 'Cover strip 30x20');
      expect(kept!.aiUnchecked, isTrue);
      expect(kept!.outline, _outline);
      expect(OwnSectionStore.all.single.id, kept!.id);
    });

    testWidgets('checked before it is kept: no mark', (tester) async {
      await openDialog(tester, _Ai([_answer]));
      await ask(tester, 'strip');
      await tap(tester, 'keep-checked');
      await tap(tester, 'keep-yes');
      expect(kept!.aiUnchecked, isFalse);
    });

    testWidgets('no: nothing is kept, and a change can be asked for in the same conversation', (tester) async {
      final ai = _Ai([_answer, _answer]);
      await openDialog(tester, ai);
      await ask(tester, 'strip');
      await tap(tester, 'keep-no');
      expect(OwnSectionStore.all, isEmpty);
      await ask(tester, 'make the hole 8');
      expect([for (final m in ai.asked.last) m.role], [AiMessageRole.user, AiMessageRole.assistant, AiMessageRole.user]);
      expect(ai.asked.last.last.text, 'make the hole 8');
    });

    testWidgets('a question is shown and answered', (tester) async {
      final ai = _Ai(['How wide is it?', _answer]);
      await openDialog(tester, ai);
      await ask(tester, 'a strip');
      expect(text(tester, 'describe-answer'), 'How wide is it?');
      expect(server.drawn, isEmpty);
      await ask(tester, '30 mm');
      expect(find.text('Keep this section?'), findsOneWidget);
    });

    testWidgets('what the server refuses is said, and goes back to the AI', (tester) async {
      final ai = _Ai([_answer, _answer]);
      server.noSection = 'Two shapes of the sketch cross or touch each other.';
      await openDialog(tester, ai);
      await ask(tester, 'strip');
      expect(text(tester, 'describe-error'), server.noSection);
      expect(find.text('Keep this section?'), findsNothing);
      final reason = server.noSection!;
      server.noSection = null;
      await tap(tester, 'describe-fix');
      expect(ai.asked.last.last.text, contains(reason));
      expect(find.text('Keep this section?'), findsOneWidget);
    });

    testWidgets('what was typed goes with a refusal that is sent back', (tester) async {
      final ai = _Ai([_answer, _answer]);
      server.noSection = 'Refused.';
      await openDialog(tester, ai);
      await ask(tester, 'strip');
      server.noSection = null;
      await tester.enterText(_key('describe-words'), 'and make the hole 8');
      await tester.pump();
      await tap(tester, 'describe-fix');
      expect(ai.asked.last.last.text, allOf(contains('Refused.'), endsWith('\nand make the hole 8')));
    });

    testWidgets('a plan that can not be read, and a provider that fails', (tester) async {
      await openDialog(tester, _Ai(['{"steps": [{"kind": "nonsense"}]}']));
      await ask(tester, 'strip');
      expect(text(tester, 'describe-error'), 'The plan in the answer could not be read.');
      expect(server.drawn, isEmpty);
      await ask(tester, 'again');
      expect(text(tester, 'describe-error'), 'The provider is down.');
      expect(tester.widget<TextField>(_key('describe-words')).controller!.text, 'again', reason: 'the words are not lost');
    });

    testWidgets('a data sheet or picture the provider can not read is not sent', (tester) async {
      var file = 'application/pdf';
      pickSectionEvidence = () async => [(name: 'sheet', file: AiImageAttachment(bytes: Uint8List(1), mimeType: file))];
      final ai = _Ai([_answer], vision: false, pdf: false);
      await openDialog(tester, ai);
      await tap(tester, 'describe-attach');
      await tap(tester, 'describe-ask');
      expect(text(tester, 'describe-error'), contains('can not read a PDF'));
      await tester.tap(find.descendant(of: _key('describe-file-0'), matching: find.byIcon(Icons.clear)));
      await tester.pumpAndSettle();
      file = 'image/png';
      await tap(tester, 'describe-attach');
      await tap(tester, 'describe-ask');
      expect(text(tester, 'describe-error'), contains('can not read pictures'));
      expect(ai.asked, isEmpty);
    });

    testWidgets('no provider set up: says so, and the hand-off goes out and comes back', (tester) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      await openDialog(tester, null);
      expect(_key('describe-no-provider'), findsOneWidget);
      expect(_key('describe-ask'), findsNothing);
      await tester.enterText(_key('describe-words'), 'A 30 x 20 cover strip');
      await tester.pump();
      await tap(tester, 'describe-copy');
      expect(copied, startsWith(sectionDrawingPrompt));
      expect(copied, contains('A 30 x 20 cover strip'));
      // A refusal goes back without the request again.
      server.noSection = 'Refused.';
      await tester.enterText(_key('describe-pasted'), _answer);
      await tester.pump();
      await tap(tester, 'describe-read');
      await tap(tester, 'describe-fix');
      expect(copied, 'The app could not use that. Refused. Give the whole corrected plan.');
      server.noSection = null;
      await tap(tester, 'describe-read');
      expect(find.text('Keep this section?'), findsOneWidget);
      await tap(tester, 'keep-yes');
      expect(kept!.aiUnchecked, isTrue);
    });

    testWidgets('another AI gets all that was said to the first one', (tester) async {
      String? copied;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') copied = (call.arguments as Map)['text'] as String;
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
      await openDialog(tester, _Ai(['How thick is it?', 'I can not draw that.']));
      await ask(tester, '100 x 50 channel');
      await ask(tester, '4 mm wall');
      await tap(tester, 'describe-handoff');
      await tap(tester, 'describe-copy');
      expect(copied, contains('100 x 50 channel\n4 mm wall'));
      await tester.enterText(_key('describe-words'), 'sharp corners');
      await tester.pump();
      await tap(tester, 'describe-copy');
      expect(copied, contains('100 x 50 channel\n4 mm wall\nsharp corners'));
    });

    testWidgets('from the sheet: the kept section is chosen there', (tester) async {
      sectionAiProviderForTest = _Ai([_answer]);
      await openSheet(tester);
      await tap(tester, 'own-describe');
      await ask(tester, 'strip');
      await tap(tester, 'keep-yes');
      expect(text(tester, 'section-chosen'), 'Cover strip 30x20');
      expect(_key('section-unchecked'), findsOneWidget);
      await tap(tester, 'section-use');
      expect(chosen!.section.source, 'own');
    });
  });

  group('a data sheet on the wire', () {
    final sheet = AiChatMessage(
        role: AiMessageRole.user, text: 'This one', images: [AiImageAttachment(bytes: Uint8List.fromList([1, 2, 3]), mimeType: 'application/pdf')]);

    Future<List<dynamic>> sent(AiProvider Function(http.Client) provider, Map<String, dynamic> reply) async {
      late Map<String, dynamic> body;
      await provider(MockClient((r) async {
        body = jsonDecode(r.body) as Map<String, dynamic>;
        return json(reply);
      })).sendScopingTurn([sheet]);
      return (body['messages'] as List).single['content'] as List;
    }

    test('to Anthropic, a document block before the words', () async {
      final content = await sent((c) => AnthropicProvider(apiKey: 'k', model: 'm', httpClient: c), {
        'content': [
          {'type': 'text', 'text': 'ok'}
        ]
      });
      expect(content, [
        {
          'type': 'document',
          'source': {'type': 'base64', 'media_type': 'application/pdf', 'data': 'AQID'}
        },
        {'type': 'text', 'text': 'This one'},
      ]);
    });

    test('to OpenAI, a file part', () async {
      final content = await sent((c) => OpenAiCompatibleProvider(baseUrl: 'http://x', model: 'm', httpClient: c), {
        'choices': [
          {
            'message': {'content': 'ok'}
          }
        ]
      });
      expect(content.last, {
        'type': 'file',
        'file': {'filename': 'data-sheet.pdf', 'file_data': 'data:application/pdf;base64,AQID'},
      });
    });
  });
}
