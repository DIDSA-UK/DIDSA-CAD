// An AI plan's `sketch_3d` step: what the app reads, sends and tells the model (docs/3d-sketch-worker-briefs.md, brief F).
// The server's half is `backend/tests/test_ai_plan_sketch_3d.py`.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:vector_math/vector_math_64.dart' show Vector3;

import 'package:didsa_cad_client/ai/ai_existing_part_summary.dart';
import 'package:didsa_cad_client/ai/ai_plan.dart';
import 'package:didsa_cad_client/ai/ai_plan_detection.dart';
import 'package:didsa_cad_client/ai/ai_plan_features.dart';
import 'package:didsa_cad_client/ai/ai_plan_summary.dart';
import 'package:didsa_cad_client/ai/ai_plan_translator.dart';
import 'package:didsa_cad_client/ai/ai_scoping_prompt.dart';
import 'package:didsa_cad_client/ai/ai_tool_groups.dart';
import 'package:didsa_cad_client/ai/ai_validation_feedback.dart';
import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/api/sketch_api_client.dart';
import 'package:didsa_cad_client/sketch3d/points_csv.dart';

const Map<String, dynamic> _rail = {
  'local_id': 'rail',
  'kind': 'sketch_3d',
  'points': {
    'foot_a': [0.0, 0.0, 0.0],
    'top_a': [0.0, 900.0, 0.0],
    'top_b': [1500.0, 900.0, 0.0],
  },
  'lines': [
    ['foot_a', 'top_a'],
    ['top_a', 'top_b'],
  ],
  'bends': {'top_a': 100.0},
  'sizes': [
    {'kind': 'along', 'points': ['foot_a', 'top_a'], 'axis': 'y', 'value': 900.0},
  ],
};

const Map<String, dynamic> _box = {
  'local_id': 'frame',
  'kind': 'sketch_3d',
  'box_frame': {'width': 600.0, 'depth': 400.0, 'height': 500.0, 'feet': false},
};

AiGenerationPlan _handrail() => AiGenerationPlan.fromJson({
      'version': 1,
      'steps': [
        _rail,
        {'local_id': 's', 'kind': 'sketch', 'plane': 'XZ'},
        {'local_id': 'c', 'kind': 'sketch_point', 'sketch_feature_id': 's', 'x': 0, 'y': 0},
        {'local_id': 'o', 'kind': 'sketch_circle', 'sketch_feature_id': 's', 'center_point_id': 'c', 'radius': 21.2},
        {
          'local_id': 'tube',
          'kind': 'sweep',
          'sketch_feature_id': 's',
          // Against the order the line's names were written in: the line is the same one.
          'path_refs': ['rail/top_a-foot_a', 'rail/top_a-top_b'],
          'mode': 'boss',
        },
      ],
    });

http.Response _json(Object body, [int status = 200]) =>
    http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

/// A backend that lists [features], passes every step and remembers what it was asked.
MockClient _backend(List<String> calls, Map<String, dynamic> bodies, {List<String> features = const ['ai_plan.sketch_3d']}) =>
    MockClient((request) async {
      final path = request.url.path;
      calls.add('${request.method} $path');
      if (request.body.isNotEmpty) bodies[path] = jsonDecode(request.body);
      if (path == '/health') return _json({'status': 'ok', 'api_features': features});
      if (path.endsWith('/ai-plan/validate')) {
        return _json({
          'results': [
            for (final id in ['rail', 's', 'c', 'o', 'tube']) {'local_id': id, 'ok': true, 'warnings': <String>[]},
          ],
        });
      }
      if (path.endsWith('/ai-sketch-3d-features')) {
        // As the server answers: a whole 3D sketch, whose `warnings` are objects, not words.
        return _json({
          'type': 'sketch_3d',
          'id': 'feat-rail',
          'locked': false,
          'state': <String, Object>{},
          'warnings': [
            {'type': 'bend_too_short', 'point_id': 'top_a'},
          ],
        }, 201);
      }
      if (path.endsWith('/features/sketch')) {
        return _json({'type': 'sketch', 'id': 'feat-s', 'locked': false, 'sketch_id': 'sketch-1'});
      }
      if (path.endsWith('/points')) return _json({'id': 'point-1', 'x': 0, 'y': 0});
      if (path.endsWith('/circles')) {
        return _json({'id': 'circle-1', 'center_point_id': 'point-1', 'radius_point_id': 'point-1', 'radius': 21.2, 'construction': false});
      }
      if (path.endsWith('/sweep-features')) {
        return _json({
          'type': 'sweep',
          'id': 'feat-tube',
          'locked': false,
          'sketch_feature_id': 'feat-s',
          'mode': 'boss',
          'path_refs': <Object>[],
        });
      }
      return http.Response('not found', 404);
    });

PlanTranslator _translator(MockClient mock) => PlanTranslator(
      documentApi: DocumentApiClient(httpClient: mock),
      sketchApi: SketchApiClient(httpClient: mock),
    );

void main() {
  test('a sketch_3d step is read from a reply and sent back as it was written', () {
    final plan = detectPlanInAssistantText('```json\n${jsonEncode({'version': 1, 'steps': [_rail, _box]})}\n```')!;

    expect(plan.steps.first, isA<AiSketch3DStep>());
    expect(plan.toJson()['steps'], [_rail, _box]);
    expect(summarizeAiPlan(plan).join('\n'), allOf(contains('2 line(s), 1 bend(s)'), contains('box frame 600×400×500mm on feet')));
  });

  test('the sketch is made by the server from the step, and the sweep names its lines', () async {
    final calls = <String>[];
    final bodies = <String, dynamic>{};

    final result = await _translator(_backend(calls, bodies)).execute(plan: _handrail(), partId: 'part-1');

    expect(result.outcome, PlanTranslationOutcome.success, reason: result.errorMessage);
    expect(bodies['/document/parts/part-1/ai-sketch-3d-features'], _rail);
    expect(bodies['/document/parts/part-1/sweep-features']['path_refs'], [
      {'sketch_3d_feature_id': 'feat-rail', 'sketch_3d_line_id': 'foot_a-top_a'},
      {'sketch_3d_feature_id': 'feat-rail', 'sketch_3d_line_id': 'top_a-top_b'},
    ]);
    // Undo deletes it with the rest.
    expect(result.createdFeatureIds, ['feat-rail', 'feat-s', 'feat-tube']);
  });

  test('on a rolled-back Part the 3D sketch goes in at the bar, so the sweep along it works', () async {
    final sent = <String, String?>{};
    final mock = _backend([], {});
    final documentApi = DocumentApiClient(
      httpClient: MockClient((request) async {
        sent[request.url.path.split('/').last] = request.url.queryParameters['insert_before'];
        return http.Response.fromStream(await mock.send(http.Request(request.method, request.url)..body = request.body));
      }),
    )..insertBeforeProvider = (partId) => partId == 'part-1' ? 'feat-later' : null;
    final translator = PlanTranslator(documentApi: documentApi, sketchApi: SketchApiClient(httpClient: mock));

    final result = await translator.execute(plan: _handrail(), partId: 'part-1');

    expect(result.outcome, PlanTranslationOutcome.success, reason: result.errorMessage);
    expect(sent['ai-sketch-3d-features'], 'feat-later');
    expect(sent['sweep-features'], 'feat-later');
    expect(sent['validate'], 'feat-later');
  });

  test('a backend without it is named before anything is built', () async {
    final calls = <String>[];

    await expectLater(
      _translator(_backend(calls, {}, features: const [])).execute(plan: _handrail(), partId: 'part-1'),
      throwsA(isA<BackendTooOldException>()),
    );
    expect(calls, ['GET /health']);
    expect(missingApiFeatures(_handrail(), const {}), [kFeatureAiSketch3D]);
  });

  test('a refusal from the server stops at that step with its message', () async {
    final mock = MockClient((request) async {
      if (request.url.path == '/health') return _json({'api_features': ['ai_plan.sketch_3d']});
      if (request.url.path.endsWith('/ai-plan/validate')) return _json({'results': <Object>[]});
      return _json({'detail': {'type': 'sketch_3d_bend_corner', 'message': 'bend at foot_a: needs two lines'}}, 422);
    });

    final result = await _translator(mock).execute(
      plan: AiGenerationPlan.fromJson({'version': 1, 'steps': [_rail]}),
      partId: 'part-1',
    );

    expect(result.outcome, PlanTranslationOutcome.stepFailed);
    expect(result.errorMessage, contains('bend at foot_a'));
  });

  test('the prompt tells how to give points as a CSV file, in the words of the sketcher', () {
    final screen = File('lib/sketch3d/sketch_3d_screen.dart').readAsStringSync();
    for (final words in ['Points or lines from a CSV file', 'Join them with lines']) {
      expect(sketch3DDrawingText, contains(words));
      expect(screen, contains(words));
    }
    expect(sketch3DDrawingText, contains('most $mostCsvPoints rows'));
    // The turn it gives for Z up is the one the import makes.
    expect(sketch3DDrawingText, contains('(x, y, z) becomes (x, z, -y)'));
    expect(fromZUp([Vector3(1, 2, 3)]).single, Vector3(1, 3, -2));
    for (final (heading, row, areLines) in [('x,y,z', '0,900,0', false), ('x1,y1,z1,x2,y2,z2', '0,0,0,0,900,0', true)]) {
      expect(sketch3DDrawingText, contains('"$heading"'));
      final got = pointsFromCsv(utf8.encode('$heading\n$row\n'));
      expect(got.areLines, areLines);
      expect(got.points.last, Vector3(0, 900, 0));
    }
    expect(detectPlanInAssistantText('Here:\n```csv\nx,y,z\n0,0,0\n```\n```json\n${jsonEncode({'version': 1, 'steps': [_rail]})}\n```'), isNotNull);
    for (final handoff in [false, true]) {
      expect(buildAiScopingSystemPrompt(sketch3D: true, externalHandoff: handoff), contains('Points or lines from a CSV file'));
      expect(buildAiScopingSystemPrompt(externalHandoff: handoff), isNot(contains('Points or lines from a CSV file')));
    }
  });

  test('the prompt offers a 3D sketch only when the backend has it, and the switch turns it off', () {
    final label = aiToolGroups['sketch_3d']!.label;

    expect(buildAiScopingSystemPrompt(sketch3D: true), contains(sketch3DVocabularyText));
    expect(buildAiScopingSystemPrompt(), isNot(contains('sketch_3d')));
    final off = buildAiScopingSystemPrompt(sketch3D: true, disabledToolGroups: {'sketch_3d'});
    expect(off, isNot(contains(sketch3DVocabularyText)));
    expect(off, contains('turned off'));
    expect(off, contains(label));
    // With Sweep off, the sketch is still offered and no sweep along it.
    final noSweep = buildAiScopingSystemPrompt(sketch3D: true, disabledToolGroups: {'sweep'});
    expect(noSweep, contains(sketch3DDrawingText));
    expect(noSweep, isNot(contains(sketch3DSweepText)));
    // An older backend has no such tool to turn off.
    expect(buildAiScopingSystemPrompt(disabledToolGroups: {'sketch_3d'}), isNot(contains(label)));
  });

  test('the example in the prompt is a plan the app reads', () {
    final example = sketch3DVocabularyText.substring(sketch3DVocabularyText.indexOf('{"local_id":"rail"'));
    final plan = AiGenerationPlan.fromJson({'version': 1, 'steps': jsonDecode('[$example]')});

    expect(plan.steps.map((s) => s.kind), ['sketch_3d', 'sketch', 'sketch_point', 'sketch_circle', 'sweep']);
  });

  test('loose ends go back to the model with what failed', () {
    final plan = _handrail();

    final text = describeAiPlanValidationFailure(plan, [
      AiPlanStepResultDto(localId: 'rail', ok: true, warnings: ['loose ends (only one line there): foot_a, top_b']),
      AiPlanStepResultDto(localId: 'tube', ok: false, warnings: [], error: {'type': 'sweep_failed'}),
    ]);

    expect(text, contains('note on "rail": loose ends'));
  });

  test('a 3D sketch already in the Part is described, and not offered as a 2D one', () async {
    final summary = await summarizeExistingPartForPrompt(SketchApiClient(httpClient: MockClient((_) async => http.Response('', 404))), [
      FeatureDto.fromJson(const {
        'type': 'sketch_3d',
        'id': 'f3',
        'locked': false,
        'produces': 'sketch',
        'state': <String, dynamic>{},
      }),
    ]);

    expect(summary, contains('3D sketch'));
    expect(summary, contains('not directly referenceable'));
  });
}
