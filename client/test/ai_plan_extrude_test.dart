import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:didsa_cad_client/ai/ai_existing_part_summary.dart';
import 'package:didsa_cad_client/ai/ai_plan.dart';
import 'package:didsa_cad_client/ai/ai_plan_features.dart';
import 'package:didsa_cad_client/ai/ai_plan_summary.dart';
import 'package:didsa_cad_client/ai/ai_plan_translator.dart';
import 'package:didsa_cad_client/ai/ai_scoping_prompt.dart';
import 'package:didsa_cad_client/api/document_api_client.dart';
import 'package:didsa_cad_client/api/sketch_api_client.dart';

/// docs/extrude-worker-briefs.md, Brief D: thin walls, draft, through all and direction in an AI plan.
Map<String, dynamic> _point(String id, double x, double y, {String sketch = 'sk'}) =>
    {'local_id': id, 'kind': 'sketch_point', 'sketch_feature_id': sketch, 'x': x, 'y': y};

Map<String, dynamic> _line(String id, String a, String b, {String sketch = 'sk'}) =>
    {'local_id': id, 'kind': 'sketch_line', 'sketch_feature_id': sketch, 'start_point_id': a, 'end_point_id': b};

/// An open U, three lines, in sketch `sk`.
final List<Map<String, dynamic>> _u = [
  {'local_id': 'sk', 'kind': 'sketch', 'plane': 'XY'},
  _point('p1', 0, 40),
  _point('p2', 0, 0),
  _point('p3', 60, 0),
  _point('p4', 60, 40),
  _line('l1', 'p1', 'p2'),
  _line('l2', 'p2', 'p3'),
  _line('l3', 'p3', 'p4'),
];

Map<String, dynamic> _extrude(Map<String, dynamic> extra, {String sketch = 'sk'}) => {
      'local_id': 'e1',
      'kind': 'extrude',
      'sketch_feature_id': sketch,
      'extrude_type': 'boss',
      'start_distance': 0,
      'end_distance': 10,
      ...extra,
    };

const Map<String, dynamic> _everything = {
  'thickness': 2,
  'thickness_direction': 'symmetric',
  'draft_angle': 3,
  'draft_outward': false,
  'direction': {'fixed_axis': 'z'},
  'end_type': 'through_all',
  'end_side': 'both',
};

final Map<String, dynamic> _revolve = {
  'local_id': 'r1',
  'kind': 'revolve',
  'sketch_feature_id': 'sk',
  'axis': {'fixed_axis': 'x'},
  'angle': 90,
  'mode': 'boss',
  'thickness': 1.5,
  'thickness_direction': 'inward',
};

final Map<String, dynamic> _sweep = {
  'local_id': 's1',
  'kind': 'sweep',
  'sketch_feature_id': 'sk',
  'path_refs': ['l1'],
  'mode': 'boss',
  'thickness': 1,
};

AiGenerationPlan _plan(List<Map<String, dynamic>> steps) => AiGenerationPlan.fromJson({'version': 1, 'steps': steps});

void main() {
  test('the new fields parse and are written back; a plain step writes none of them', () {
    final plan = _plan([..._u, _extrude(_everything), _revolve, _sweep]);
    final steps = plan.toJson()['steps'] as List;
    for (final entry in _everything.entries) {
      expect((steps[8] as Map)[entry.key], entry.value, reason: entry.key);
    }
    expect((steps[9] as Map)['thickness'], 1.5);
    expect((steps[9] as Map)['thickness_direction'], 'inward');
    expect((steps[10] as Map)['thickness'], 1);
    final plain = _plan([..._u, _extrude({})]).toJson()['steps'] as List;
    expect((plain.last as Map).keys, isNot(anyElement(isIn(_everything.keys))));
  });

  test('up_to_face is not a plan\'s end type', () {
    expect(() => _plan([..._u, _extrude({'end_type': 'up_to_face'})]), throwsA(isA<FormatException>()));
  });

  test('the features a plan needs are named, and an older backend lacks them', () {
    expect(requiredApiFeatures(_plan([..._u, _extrude({})])), isEmpty);
    expect(requiredApiFeatures(_plan([..._u, _extrude(_everything)])), kExtrudePlanFeatures);
    expect(requiredApiFeatures(_plan([..._u, _revolve])), {kFeatureThinWall, kFeatureOriginReferences});
    expect(requiredApiFeatures(_plan([..._u, _sweep])), {kFeatureThinWall});
    expect(missingApiFeatures(_plan([..._u, _sweep]), {'sweep.thin'}), [kFeatureThinWall]);
  });

  test('the summary says the wall, its side, through all, the draft and the direction', () {
    final wall = summarizeAiPlan(_plan([..._u, _extrude({'thickness': 2})])).last;
    expect(wall, 'Extrude 0→10mm, 2mm wall, Side 1 (boss)');
    expect(summarizeAiPlan(_plan([..._u, _extrude({'thickness': 2, 'thickness_direction': 'symmetric'})])).last, contains('2mm wall, both sides'));
    expect(summarizeAiPlan(_plan([..._u, _revolve])).last, contains('1.5mm wall, toward axis'));
    expect(summarizeAiPlan(_plan([..._u, _sweep])).last, contains('1mm wall, Side 1'));
    final draft = summarizeAiPlan(_plan([..._u, _extrude({'draft_angle': 5, 'direction': {'fixed_axis': 'z'}})])).last;
    expect(draft, contains('5° draft outward'));
    expect(draft, contains('along Z axis'));

    // A closed outline has no Side 1: out, in, centred. An existing sketch is not known to be open.
    final closed = [..._u, _line('l4', 'p4', 'p1')];
    expect(summarizeAiPlan(_plan([...closed, _extrude({'thickness': 2, 'thickness_direction': 'inward'})])).last, contains('2mm wall, inward'));
    expect(summarizeAiPlan(_plan([_extrude({'thickness': 2, 'thickness_direction': 'symmetric'}, sketch: 'existing:x')])).last,
        contains('wall, centred (open line: both sides)'));

    // A closed outline beside a stray line is still a closed outline; a sketch the plan only adds to is not known.
    final stray = [...closed, _point('p5', 100, 100), _point('p6', 120, 100), _line('l5', 'p5', 'p6')];
    expect(summarizeAiPlan(_plan([...stray, _extrude({'thickness': 2})])).last, contains('2mm wall, outward'));
    final added = [_point('p1', 0, 0, sketch: 'existing:x'), _point('p2', 5, 0, sketch: 'existing:x'), _line('l1', 'p1', 'p2', sketch: 'existing:x')];
    expect(summarizeAiPlan(_plan([...added, _extrude({'thickness': 2}, sketch: 'existing:x')])).last, contains('2mm wall, outward (open line: Side 1)'));

    final cut = summarizeAiPlan(_plan([..._u, _extrude({'extrude_type': 'cut', 'target_body_ids': ['b'], 'end_type': 'through_all'})])).last;
    expect(cut, startsWith('Cut through all'));
    expect(cut, isNot(contains('mm')));
  });

  test('the translator sends the new fields to Extrude, Revolve and Sweep', () async {
    final bodies = <String, Map<String, dynamic>>{};
    final plan = _plan([..._u, _extrude(_everything), _revolve, _sweep]);
    var points = 0;
    var lines = 0;
    final mock = MockClient((request) async {
      http.Response json(Object body) => http.Response(jsonEncode(body), 200, headers: {'content-type': 'application/json'});
      final path = request.url.path;
      if (path == '/health') return json({'api_features': [...kExtrudePlanFeatures, kFeatureOriginReferences]});
      if (path.endsWith('/ai-plan/validate')) {
        return json({
          'results': [
            for (final step in plan.steps) {'local_id': step.localId, 'ok': true, 'warnings': [], 'error': null},
          ],
        });
      }
      if (path.endsWith('/features/sketch')) return json({'type': 'sketch', 'id': 'f-sk', 'locked': false, 'sketch_id': 'sketch-1'});
      final body = request.body.isEmpty ? <String, dynamic>{} : jsonDecode(request.body) as Map<String, dynamic>;
      if (path.endsWith('/points')) return json({'id': 'point-${++points}', 'x': body['x'], 'y': body['y']});
      if (path.endsWith('/lines')) {
        return json({'id': 'line-${++lines}', 'start_point_id': body['start_point_id'], 'end_point_id': body['end_point_id'], 'length': 1, 'construction': false});
      }
      if (path.contains('/constraints')) {
        return json({
          'id': 'c',
          'type': 'distance',
          'point_a_id': body['point_a_id'],
          'point_b_id': body['point_b_id'],
          'distance': body['distance'],
          'provisional': false,
        });
      }
      for (final kind in ['extrude', 'revolve', 'sweep']) {
        if (path.endsWith('/$kind-features')) {
          bodies[kind] = body;
          return json({'type': kind, 'id': 'f-$kind', 'locked': false});
        }
      }
      return http.Response('{"detail": "unexpected $path"}', 404);
    });
    final result = await PlanTranslator(
      documentApi: DocumentApiClient(httpClient: mock),
      sketchApi: SketchApiClient(httpClient: mock),
    ).execute(plan: plan, partId: 'part-1');
    expect(result.outcome, PlanTranslationOutcome.success, reason: result.errorMessage);

    final extrude = bodies['extrude']!;
    expect(extrude['thickness'], 2);
    expect(extrude['thickness_direction'], 'symmetric');
    expect(extrude['draft_angle'], 3);
    expect(extrude['draft_outward'], false);
    expect(extrude['direction_ref'], {'fixed_axis': 'z'});
    expect(extrude['end_type'], 'through_all');
    expect(extrude['end_side'], 'both');
    expect(bodies['revolve']!['thickness'], 1.5);
    expect(bodies['revolve']!['thickness_direction'], 'inward');
    expect(bodies['sweep']!['thickness'], 1);
  });

  test('an older backend is named before anything is validated or built', () async {
    final paths = <String>[];
    final mock = MockClient((request) async {
      paths.add(request.url.path);
      return http.Response('{"api_features": ["sweep.thin"]}', 200, headers: {'content-type': 'application/json'});
    });
    final translator = PlanTranslator(documentApi: DocumentApiClient(httpClient: mock), sketchApi: SketchApiClient(httpClient: mock));
    await expectLater(
      translator.execute(plan: _plan([..._u, _sweep]), partId: 'part-1'),
      throwsA(isA<ApiException>().having((e) => e.message, 'message', contains(kFeatureThinWall))),
    );
    expect(paths, ['/health']);
  });

  test('... and nothing is built when the backend did not say what it can do', () async {
    final paths = <String>[];
    final mock = MockClient((request) async {
      paths.add(request.url.path);
      return http.Response('bad gateway', 502);
    });
    final translator = PlanTranslator(documentApi: DocumentApiClient(httpClient: mock), sketchApi: SketchApiClient(httpClient: mock));
    await expectLater(
      translator.execute(plan: _plan([..._u, _sweep]), partId: 'part-1'),
      throwsA(isA<BackendTooOldException>().having((e) => e.message, 'message', kBackendNotAskedMessage)),
    );
    expect(paths.toSet(), {'/health'});
  });

  test('a follow-up turn is told where an existing Extrude goes, not its unused distance', () async {
    FeatureDto made(Map<String, dynamic> extra) => FeatureDto.fromJson({
          'type': 'extrude',
          'id': 'f1',
          'locked': false,
          'extrude_type': 'cut',
          'start_distance': 0,
          'end_distance': 1,
          ...extra,
        });
    Future<String> described(Map<String, dynamic> extra) =>
        summarizeExistingPartForPrompt(SketchApiClient(httpClient: MockClient((_) async => http.Response('[]', 200))), [made(extra)]);
    expect(await described({'end_type': 'through_all', 'end_side': 'both'}), contains('extrude through all from 0mm and both ways (cut)'));
    expect(await described({'end_type': 'up_to_face'}), contains('up to a face'));
    expect(await described({'end_type': 'distance', 'thickness': 2}), contains('extrude 0->1mm, 2mm wall (cut)'));
    expect(await described({'draft_angle': 10, 'draft_outward': false}), contains('10° draft inward (cut)'));
  });

  test('the prompt teaches the new fields, the centred wall included, and not up to face', () {
    for (final prompt in [buildAiScopingSystemPrompt(), buildAiScopingSystemPrompt(assemblyMode: true, externalHandoff: true)]) {
      for (final words in [
        'thickness?, thickness_direction?',
        'draft_angle?, draft_outward?, direction?, end_type?, end_side?',
        'Side 1, left of the line as',
        '"symmetric" = the wall centred on the sketch line',
        '"end_type": "through_all" (cut only)',
      ]) {
        expect(prompt, contains(words));
      }
      expect(prompt, isNot(contains('up_to_face')));
    }
  });
}
