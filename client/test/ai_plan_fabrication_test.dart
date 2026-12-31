// An AI plan's `fabrication` step: what the app reads, sends and tells the model (docs/fabrications-worker-briefs.md, brief G).
// The server's half is `backend/tests/test_ai_plan_fabrication.py`.
import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import 'package:didsa_cad_client/ai/ai_existing_part_summary.dart';
import 'package:didsa_cad_client/ai/ai_modelling_screen.dart';
import 'package:didsa_cad_client/ai/ai_plan.dart';
import 'package:didsa_cad_client/ai/ai_plan_bundle.dart';
import 'package:didsa_cad_client/ai/ai_plan_detection.dart';
import 'package:didsa_cad_client/ai/ai_plan_features.dart';
import 'package:didsa_cad_client/ai/ai_plan_summary.dart';
import 'package:didsa_cad_client/ai/ai_plan_translator.dart';
import 'package:didsa_cad_client/ai/ai_prompt_addons.dart';
import 'package:didsa_cad_client/ai/ai_provider.dart';
import 'package:didsa_cad_client/ai/ai_scoping_prompt.dart';
import 'package:didsa_cad_client/ai/ai_section_summary.dart';
import 'package:didsa_cad_client/ai/ai_tool_groups.dart';
import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/api/sketch_api_client.dart';

const Map<String, dynamic> _sketch = {
  'local_id': 's',
  'kind': 'sketch_3d',
  'box_frame': {'width': 1160.0, 'depth': 560.0, 'height': 730.0, 'feet': false},
};

const Map<String, dynamic> _frame = {
  'local_id': 'f',
  'kind': 'fabrication',
  'sketch': 's',
  'members': [
    {'lines': 'all', 'section': 'SHS 40x40x3', 'material': 'S275'},
    {
      'lines': ['top_front_left-top_front_right'],
      'section': 'SHS 40x40x2.5',
      'family': 'shs_cold',
      'material': 'S355',
      'turn': 90.0,
    },
  ],
  'joints': [
    {'at': 'top_front_left', 'type': 'through', 'order': ['top_front_left-top_front_right']},
    {'at': 'top_front_right', 'type': 'bend', 'radius': 80.0},
  ],
  'gap': 1.0,
};

/// A table, then a later step that names two members' bodies: one with its points the other way round, one a second piece.
AiGenerationPlan _plan({bool thenDelete = false}) => AiGenerationPlan.fromJson({
      'version': 1,
      'steps': [
        _sketch,
        _frame,
        if (thenDelete)
          {
            'local_id': 'd',
            'kind': 'delete_body',
            'body_ids': ['f/top_front_left-bottom_front_left', 'f/a-b/2'],
          },
      ],
    });

http.Response _json(Object body, [int status = 200]) =>
    http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

final Map<String, dynamic> _catalogue = {
  'materials': [
    {'id': 'seed-s275j2h-steel', 'name': 'S275J2H Steel'},
    {'id': 'seed-s355j2-steel', 'name': 'S355J2 Steel'},
  ],
  'families': [
    {
      'id': 'shs_cold',
      'name': 'Square tube, cold formed',
      'materials': ['seed-s275j2h-steel'],
      'sizes': [
        {'name': 'SHS 40x40x2.5', 'common': true},
        {'name': 'SHS 40x40x3', 'common': true},
        {'name': 'SHS 45x45x3', 'common': false},
        {'name': 'SHS 50x50x3', 'common': true},
      ],
    },
    {
      'id': 'shs_hot',
      'name': 'Square tube, hot finished',
      'materials': ['seed-s275j2h-steel'],
      'sizes': [
        {'name': 'SHS 40x40x3', 'common': true},
      ],
    },
    // None of its sizes is marked common (IPE, HEA, HEB, UPE and UPN are so).
    {
      'id': 'ipe',
      'name': 'IPE beam',
      'materials': ['seed-s355j2-steel'],
      'sizes': [
        for (var depth = 80; depth <= 600; depth += 20) {'name': 'IPE $depth', 'common': false},
      ],
    },
  ],
};

/// A backend that lists [features], passes every step and remembers what it was asked.
MockClient _backend(
  List<String> calls,
  Map<String, dynamic> bodies, {
  List<String> features = const ['ai_plan.sketch_3d', 'ai_plan.fabrication'],
}) =>
    MockClient((request) async {
      final path = request.url.path;
      calls.add('${request.method} $path');
      if (request.body.isNotEmpty) bodies[path] = jsonDecode(request.body);
      if (path == '/health') return _json({'status': 'ok', 'api_features': features});
      if (path == '/document/sections') return _json(_catalogue);
      if (path.endsWith('/ai-plan/validate')) {
        return _json({
          'results': [
            {'local_id': 's', 'ok': true, 'warnings': <String>[]},
            {'local_id': 'f', 'ok': true, 'warnings': <String>[], 'report': ['8 members']},
          ],
        });
      }
      if (path.endsWith('/ai-sketch-3d-features')) {
        return _json({'type': 'sketch_3d', 'id': 'feat-sketch', 'locked': false, 'state': <String, Object>{}}, 201);
      }
      if (path.endsWith('/ai-fabrication-features')) {
        return _json({
          'type': 'fabrication',
          'id': 'feat-frame',
          'member_bodies': {
            'bottom_front_left-top_front_left': ['feat-frame#m1'],
            'a-b': ['feat-frame#m2', 'feat-frame#m2_2'],
          },
        }, 201);
      }
      if (path.endsWith('/delete-body-features')) {
        return _json({'type': 'delete_body', 'id': 'feat-delete', 'locked': false, 'body_ids': <String>[]}, 201);
      }
      return http.Response('not found', 404);
    });

PlanTranslator _translator(MockClient mock) => PlanTranslator(
      documentApi: DocumentApiClient(httpClient: mock),
      sketchApi: SketchApiClient(httpClient: mock),
    );

class _Provider implements AiProvider {
  final List<String> prompts = [];

  @override
  AiProviderCapabilities get capabilities => const AiProviderCapabilities(supportsStructuredOutput: true, supportsVision: false);

  @override
  Future<AiTurnResult> sendScopingTurn(List<AiChatMessage> transcript, {String? systemPrompt}) async {
    prompts.add(systemPrompt!);
    return const AiTurnResult(assistantText: 'How high?');
  }

  @override
  Object? noSuchMethod(Invocation invocation) => throw UnimplementedError('${invocation.memberName}');
}

void main() {
  test('a fabrication step is read from a reply and sent back as it was written', () {
    final plan = detectPlanInAssistantText('```json\n${jsonEncode({'version': 1, 'steps': [_sketch, _frame]})}\n```')!;

    expect(plan.steps.last, isA<AiFabricationStep>());
    expect(plan.toJson()['steps'], [_sketch, _frame]);
    expect(
      summarizeAiPlan(plan).join('\n'),
      contains('Fabrication along s: SHS 40x40x3 (S275), SHS 40x40x2.5 (S355), 2 joint(s) chosen'),
    );
  });

  test('one line may be written without the list', () {
    final member = AiFabricationMember.fromJson(const {'lines': 'a-b', 'section': 'SHS 40x40x3'});

    expect(member.lines, ['a-b']);
  });

  test('the frame is made by the server from the step, with the sketch that was made', () async {
    final calls = <String>[];
    final bodies = <String, dynamic>{};

    final result = await _translator(_backend(calls, bodies)).execute(plan: _plan(thenDelete: true), partId: 'part-1');

    expect(result.outcome, PlanTranslationOutcome.success, reason: result.errorMessage);
    expect(bodies['/document/parts/part-1/ai-fabrication-features'], {..._frame, 'sketch': 'feat-sketch'});
    // A member's body, named either way round, and the second piece of a line that is cut in two.
    expect(bodies['/document/parts/part-1/delete-body-features']['body_ids'], ['feat-frame#m1', 'feat-frame#m2_2']);
    expect(result.createdFeatureIds, ['feat-sketch', 'feat-frame', 'feat-delete']);
  });

  test('on a rolled-back Part the frame goes in at the bar', () async {
    final sent = <String, String?>{};
    final mock = _backend([], {});
    final documentApi = DocumentApiClient(
      httpClient: MockClient((request) async {
        sent[request.url.path.split('/').last] = request.url.queryParameters['insert_before'];
        return http.Response.fromStream(await mock.send(http.Request(request.method, request.url)..body = request.body));
      }),
    )..insertBeforeProvider = (partId) => 'feat-later';
    final translator = PlanTranslator(documentApi: documentApi, sketchApi: SketchApiClient(httpClient: mock));

    final result = await translator.execute(plan: _plan(), partId: 'part-1');

    expect(result.outcome, PlanTranslationOutcome.success, reason: result.errorMessage);
    expect(sent['ai-fabrication-features'], 'feat-later');
  });

  test('an older backend is named before anything is built', () async {
    final calls = <String>[];

    await expectLater(
      _translator(_backend(calls, {}, features: const ['ai_plan.sketch_3d'])).execute(plan: _plan(), partId: 'part-1'),
      throwsA(isA<BackendTooOldException>()),
    );
    expect(calls, ['GET /health']);
    expect(missingApiFeatures(_plan(), const {'ai_plan.sketch_3d'}), [kFeatureAiFabrication]);
  });

  test('the dry run\'s report is read', () {
    final result = AiPlanStepResultDto.fromJson(const {
      'local_id': 'f',
      'ok': true,
      'report': ['8 members, 6.28 m of section, 20.7 kg'],
    });

    expect(result.report, ['8 members, 6.28 m of section, 20.7 kg']);
  });

  test('a zip from an outside assistant with a frame in it is read', () {
    final archive = Archive();
    for (final MapEntry(key: name, value: json) in {
      '00_part_manifest.json': {
        'kind': 'part_manifest',
        'parts': [
          {'name': 'Table', 'type_prefix': 'TABLE', 'summary': 'a welded table'},
        ],
      },
      '01_table.json': _plan().toJson(),
      '99_assembly.json': {
        'version': 1,
        'steps': [
          {'local_id': 'c1', 'kind': 'add_component', 'relative_path': 'TABLE_001.DIDSAprt'},
        ],
      },
    }.entries) {
      final bytes = utf8.encode(jsonEncode(json));
      archive.addFile(ArchiveFile(name, bytes.length, bytes));
    }

    final bundle = AiPlanBundle.fromZipBytes(ZipEncoder().encodeBytes(archive));

    expect(bundle.partPlans.single.steps.map((s) => s.kind), ['sketch_3d', 'fabrication']);
    expect(bundle.partPlans.single.toJson()['steps'], [_sketch, _frame]);
  });

  test('the catalogue is given short: common sizes, the last numbers of like ones together', () {
    final text = summarizeSectionCatalogue(_catalogue);

    expect(text, contains('Square tube, cold formed (S275J2H Steel; hot finished: family "shs_hot"): SHS 40x40x2.5/3, SHS 50x50x3'));
    expect(text, isNot(contains('45x45'))); // not a common one
    expect(text, isNot(contains('Square tube, hot finished (')));
    // A sample of a family that marks none, from the smallest to the largest.
    final ipe = text.split('\n').singleWhere((line) => line.contains('IPE beam'));
    expect(ipe, allOf(contains('IPE 80'), contains('IPE 600')));
    expect(RegExp(r'IPE \d').allMatches(ipe).length, 8);
    expect(summarizeSectionCatalogue(const {}), isEmpty);
  });

  test('the prompt has the step and the sizes only when the backend has it and it is not turned off', () {
    final sizes = summarizeSectionCatalogue(_catalogue);
    final on = buildAiScopingSystemPrompt(sketch3D: true, sectionCatalogue: sizes);
    expect(on, contains(fabricationVocabularyText));
    expect(on, contains('SHS 40x40x2.5/3'));
    expect(on, contains('does NOT check strength'));

    // An older backend: no step, and no tool to turn off.
    final old = buildAiScopingSystemPrompt(sketch3D: true, disabledToolGroups: {'fabrication'});
    expect(old, isNot(contains('- fabrication:')));
    expect(old, isNot(contains(aiToolGroups['fabrication']!.label)));

    for (final off in ['fabrication', 'sketch_3d']) {
      final prompt = buildAiScopingSystemPrompt(sketch3D: true, sectionCatalogue: sizes, disabledToolGroups: {off});
      expect(prompt, isNot(contains('- fabrication:')), reason: off);
      expect(prompt, isNot(contains('SHS 40x40x2.5/3')), reason: off);
      expect(prompt, contains('turned off'));
    }
  });

  test('the Weldments context is Fabrications, and says there is no such feature only to an older backend', () {
    expect(aiPromptAddOns['weldments']!.label, 'Fabrications');
    String prompt({String? sizes, Set<String> off = const {}}) => buildAiScopingSystemPrompt(
          enabledAddOns: {'weldments'},
          sketch3D: true,
          sectionCatalogue: sizes,
          disabledToolGroups: off,
        );

    expect(prompt(), contains('this tool has no dedicated Weldment feature'));
    expect(prompt(sizes: ''), allOf(contains('context: Fabrications'), contains('a "fabrication"')));
    expect(prompt(sizes: ''), isNot(contains('no dedicated Weldment feature')));
    final off = prompt(sizes: '', off: {'fabrication'});
    expect(off, contains('turned off in AI Settings'));
    expect(off, isNot(contains('no dedicated Weldment feature')));
  });

  test('the example in the prompt is a plan the app reads', () {
    final example = fabricationVocabularyText.substring(fabricationVocabularyText.indexOf('{"local_id":"s"'));
    final plan = AiGenerationPlan.fromJson({'version': 1, 'steps': jsonDecode('[$example]')});

    expect(plan.steps.map((s) => s.kind), ['sketch_3d', 'fabrication']);
  });

  testWidgets('the screen asks the backend for its sizes and tells the assistant', (tester) async {
    final calls = <String>[];
    final provider = _Provider();
    final mock = _backend(calls, {});
    await tester.pumpWidget(MaterialApp(
      home: AiModellingScreen(
        provider: provider,
        documentApi: DocumentApiClient(httpClient: mock),
        sketchApi: SketchApiClient(httpClient: mock),
      ),
    ));

    for (final text in ['A welded table', '750 high']) {
      await tester.enterText(find.byKey(const Key('aiModellingInput')), text);
      await tester.tap(find.byKey(const Key('aiModellingSend')));
      await tester.pumpAndSettle();
    }

    expect(provider.prompts, hasLength(2));
    expect(provider.prompts.last, contains('SHS 40x40x2.5/3'));
    expect(calls.where((c) => c == 'GET /document/sections'), hasLength(1));
  });

  test('a fabrication already in the Part is described, and none of its bodies offered', () async {
    Map<String, dynamic> member(String section, double? mass) => {'section': section, 'mass_kg': mass};
    final summary = await summarizeExistingPartForPrompt(SketchApiClient(httpClient: MockClient((_) async => http.Response('', 404))), [
      FeatureDto.fromJson({
        'type': 'fabrication',
        'id': 'f4',
        'locked': false,
        'produces': 'body',
        'state': {
          'sections': [
            {'key': 's1', 'section': {'name': 'SHS 40x40x3'}, 'material': {'name': 'S275J2H Steel'}},
            {'key': 's2', 'section': {'name': 'Flat 50x5'}, 'material': null},
          ],
        },
        'members': [member('s1', 2.5), member('s1', 2.5), member('s2', 1.0)],
      }),
    ]);

    expect(summary, contains('fabrication (a frame of stock sections) - 3 members: 2 x SHS 40x40x3 (S275J2H Steel), 1 x Flat 50x5; 6.0 kg'));
    expect(summary, contains('not directly referenceable'));
  });
}
